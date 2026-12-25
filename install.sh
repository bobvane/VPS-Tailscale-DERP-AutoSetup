#!/usr/bin/env bash
# ============================================================
# derp V2 — Tailscale DERP 一键安装 & 管理脚本
# 版本: 3.8.1
#
# 运行方式:
#   bash <(curl -sL https://raw.githubusercontent.com/bobvane/VPS-Tailscale-DERP-AutoSetup/main/install.sh)
#   或直接运行 ./install.sh
#
# 功能（设计文档需求 01-13 + G1-G9 全部实现）:
#   - 一键安装 Docker 版 DERP（自建 ghcr.io 镜像供应链）
#   - 中英文切换，中文模式联动镜像源三选一
#   - 证书模式：Let's Encrypt(域名) / Cloudflare Origin CA / 自签名(域名或纯IP SAN)
#   - 11 步安装流程，输入验证 + DNS 检测 + 端口占用检测
#   - 完整管理菜单（状态/日志/重启/停止/更新/ACL/卸载）
#   - 状态行实时检测：容器状态 + 域名可达性 + 证书剩余天数
#   - verify-clients 防白嫖可选
#   - 安装失败自动回滚
# ============================================================

set -euo pipefail

# ------------------------------------------------------------
# 配置区
# ------------------------------------------------------------
VERSION="3.8.1"
INSTALL_DIR="/opt/tderp"
ENV_FILE="${INSTALL_DIR}/tderp.env"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
BIN_LINK="/usr/local/bin/derp"
LEGACY_BIN_LINK="/usr/local/bin/tderp"
DATA_DIR="${INSTALL_DIR}/data"
CERTS_DIR="${DATA_DIR}/certs"
DNS_BACKUP="/etc/resolv.conf.tderp.bak"
DNS_STATE="/etc/resolv.conf.tderp.state"
AUTOUPDATE_TIMER_NAME="derp-autoupdate.timer"
AUTOUPDATE_SERVICE_FILE="/etc/systemd/system/derp-autoupdate.service"
AUTOUPDATE_TIMER_FILE="/etc/systemd/system/derp-autoupdate.timer"
AUTOUPDATE_CRON_FILE="/etc/cron.d/derp-autoupdate"
AUTOUPDATE_LOG="${INSTALL_DIR}/autoupdate.log"

# 项目仓库（用于 fork 说明）
# fork 用户改这一处即可：镜像路径、脚本/compose 下载地址全部由它派生（红线 #2）
GITHUB_REPO="bobvane/VPS-Tailscale-DERP-AutoSetup"
# 国内加速中转（ghproxy）+ CDN 镜像
GH_PROXY="https://ghproxy.bobvane.top"

# 资源多源下载地址（install.sh / docker-compose.yml 等）。
# 全部由 GITHUB_REPO 派生——禁止在此写死上游仓库，否则 fork 用户会拉到上游的文件。
# 顺序：官方 raw.githubusercontent.com 优先（信任根），失败再回退第三方加速/CDN。
# 注意：URL 内无空格，调用方用 `for u in $(asset_urls <file>)` 分词是安全的。
asset_urls() {
  local file="$1" raw="https://raw.githubusercontent.com/${GITHUB_REPO}/main"
  echo "${raw}/${file}"
  echo "${GH_PROXY}/${raw}/${file}"
  echo "https://cdn.jsdelivr.net/gh/${GITHUB_REPO}@main/${file}"
}

# 通过 jsDelivr 的 GitHub 元数据 API 查本仓库最新发布 tag（避免 @main 分支 12 小时缓存陈旧）。
# 失败时返回空串，调用方回退到 asset_urls。
jsdelivr_latest_script_version() {
  curl -fsSL --connect-timeout 5 --max-time 10 \
    "https://data.jsdelivr.com/v1/package/gh/${GITHUB_REPO}" 2>/dev/null \
    | grep -oE '"[0-9]+\.[0-9]+\.[0-9]+"' | tr -d '"' | sort -V | tail -n1
}

# 管理脚本专用下载源：优先进 jsDelivr 精确 tag URL（静态缓存、内容即该版本），
# 再回退 asset_urls（官方 raw → 加速 → @main）。解决 @main 分支缓存 12 小时导致
# 自更新拿不到刚发布版本的问题。
script_urls() {
  local file="$1" v="${2:-}"
  if [ -z "${v}" ]; then
    v="$(jsdelivr_latest_script_version 2>/dev/null || true)"
  fi
  if [ -n "${v}" ]; then
    echo "https://cdn.jsdelivr.net/gh/${GITHUB_REPO}@${v}/${file}"
  fi
  asset_urls "${file}"
}

# 从 ghcr 包 tag 列表（stdin）挑出最高版本号 tag，忽略 latest / sha256- 摘要 tag。
# menu_update 必须用版本号比较：镜像 OCI label 是 v1.102.3 这类版本号，
# 拿字面量 'latest' 去比永远不相等，"已是最新"会变成死代码。
ghcr_latest_version_tag() {
  grep -vE '^(latest|sha256-)' | sort -V | tail -n1
}

# 默认镜像（脚本运行时检测 fork 情况）
# 镜像包路径由 GITHUB_REPO 派生（fork 后自动指向你自己的 ghcr 包），
# 而非写死上游仓库——fork 必须自己生成包，不能拉上游的。
ghcr_derp_repo() {
  echo "ghcr.io/$(echo "${GITHUB_REPO}" | tr '[:upper:]' '[:lower:]')/derper"
}
# 去掉 ghcr.io/ 前缀，供 MIRROR_PREFIX 拼接国内加速地址
ghcr_derp_repo_path() {
  echo "$(echo "${GITHUB_REPO}" | tr '[:upper:]' '[:lower:]')/derper"
}
# 查询本 fork 的 ghcr derper 包所有 tag；包不存在或无 tag 时返回空
ghcr_pkg_tags() {
  local repo
  repo="$(ghcr_derp_repo_path)"
  local token
  token=$(curl -s --max-time 10 "https://ghcr.io/token?scope=repository:${repo}:pull" | python3 -c "import sys,json; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || echo "")
  if [ -z "${token}" ]; then
    echo ""
    return 0
  fi
  curl -s --max-time 10 -H "Authorization: Bearer ${token}" \
    "https://ghcr.io/v2/${repo}/tags/list" \
    | python3 -c "import sys,json; d=json.load(sys.stdin); print('\n'.join(d.get('tags',[])))" 2>/dev/null || echo ""
}
DERP_IMAGE_DEFAULT="$(ghcr_derp_repo):latest"

# 国内 ghcr.io 镜像加速地址（需求 10）

# 中英文文案
LANG_ZH="zh"
LANG_EN="en"
LANG="${LANG:-zh}"   # 默认中文

# ------------------------------------------------------------
# 颜色定义
# ------------------------------------------------------------
C_RESET="\033[0m"
C_RED="\033[31m"
C_GREEN="\033[32m"
C_YELLOW="\033[33m"
C_CYAN="\033[36m"
C_BLUE="\033[34m"
C_BOLD="\033[1m"
C_DIM="\033[2m"

# 非交互环境禁用颜色
if [ ! -t 1 ]; then
  C_RESET=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""; C_BLUE=""; C_BOLD=""; C_DIM=""
fi

# ------------------------------------------------------------
# 多语言文案
# ------------------------------------------------------------
t() {
  local key="$1"
  if [ "${LANG}" = "${LANG_EN}" ]; then
    case "$key" in
      menu_title) echo "Tailscale DERP Manager" ;;
      menu_version) echo "derp v${VERSION}" ;;
      status_running) echo "RUNNING" ;;
      status_stopped) echo "STOPPED" ;;
      status_unknown) echo "UNKNOWN" ;;
      cert_days) echo "Cert: ${2} days" ;;
      cert_cf) echo "Cert: Cloudflare Origin CA" ;;
      cert_le) echo "Certificate: Let's Encrypt" ;;
      cert_self_name) echo "Self-signed" ;;
       cert_menu_title) echo "Certificate mode (choose one)" ;;
      opt_lang) echo "1. Switch language (中文/English)" ;;
      opt_install) echo "2. Docker install" ;;
      opt_logs) echo "3. View live logs" ;;
      opt_restart) echo "4. Start / restart service" ;;
      opt_stop) echo "5. Stop service" ;;
      opt_update) echo "6. Update derper" ;;
      opt_acl) echo "7. Show ACL config" ;;
      opt_uninstall) echo "8. Uninstall (clean)" ;;
      opt_bbr) echo "9. Enable BBR acceleration" ;;
      opt_dns) echo "d. Fix DNS (Alibaba Cloud)" ;;
      opt_updatescript) echo "u. Update derp script" ;;
      opt_autoupdate) echo "a. Auto-update derper image" ;;
      opt_exit) echo "0. Exit" ;;
      prompt_choice) echo -n "Enter option [0-9duqa]: " ;;
      step_install_1) echo "DNS resolution check: ${2:-}" ;;
      step_install_2) echo "Port check: TCP ${2:-} / UDP ${3:-}" ;;
      step_install_3) echo "Check Docker" ;;
      step_install_4) echo "Port availability check" ;;
      step_install_5) echo "Select certificate mode" ;;
      step_install_6) echo "Create config directory" ;;
      step_install_7) echo "Download docker-compose template" ;;
      step_install_8) echo "Pull derper image (${2:-})" ;;
      step_install_9) echo "Start DERP container" ;;
      step_install_10) echo "Wait for container ready" ;;
      step_install_11) echo "Register derp command" ;;
      bye) echo "Bye!" ;;
      invalid_option) echo "Invalid option; enter 0-9 or d/u/q/a" ;;
      status_label) echo "Status" ;;
      status_domain_ip) echo "Domain/IP" ;;
      status_not_installed) echo "Not installed" ;;
      *) echo "$key" ;;
    esac
  else
    case "$key" in
      menu_title) echo "Tailscale DERP 管理器" ;;
      menu_version) echo "derp v${VERSION}" ;;
      status_running) echo "运行中" ;;
      status_stopped) echo "已停止" ;;
      status_unknown) echo "未知" ;;
      cert_days) echo "证书: ${2}天" ;;
      cert_cf) echo "证书: Cloudflare Origin CA" ;;
      cert_le) echo "证书: Let's Encrypt" ;;
      cert_self_name) echo "自签名" ;;
       cert_menu_title) echo "证书方式选择（二选一）" ;;
      opt_lang) echo "1. 中英文切换" ;;
      opt_install) echo "2. Docker 安装" ;;
      opt_logs) echo "3. 查看实时日志" ;;
      opt_restart) echo "4. 启动/重启服务" ;;
      opt_stop) echo "5. 停止服务" ;;
      opt_update) echo "6. 更新 derper" ;;
      opt_acl) echo "7. 显示 ACL 配置" ;;
      opt_uninstall) echo "8. 完全卸载" ;;
      opt_bbr) echo "9. 开启 BBR 加速" ;;
      opt_dns) echo "d. DNS 修复（阿里云VPS）" ;;
      opt_updatescript) echo "u. 更新 derp 脚本" ;;
      opt_autoupdate) echo "a. 自动更新 derper 镜像" ;;
      opt_exit) echo "0. 退出" ;;
      prompt_choice) echo -n "请输入选项 [0-9duqa]: " ;;
      step_install_1) echo "DNS 解析检测：${2:-}" ;;
      step_install_2) echo "端口检测：TCP ${2:-} / UDP ${3:-}" ;;
      step_install_3) echo "检测 Docker" ;;
      step_install_4) echo "端口占用检测" ;;
      step_install_5) echo "选择证书方案" ;;
      step_install_6) echo "创建配置目录" ;;
      step_install_7) echo "获取 docker-compose 模板" ;;
      step_install_8) echo "拉取 derper 镜像（${2:-}）" ;;
      step_install_9) echo "启动 DERP 容器" ;;
      step_install_10) echo "等待容器就绪" ;;
      step_install_11) echo "注册 derp 命令" ;;
      bye) echo "再见！" ;;
      invalid_option) echo "无效选项，请输入 0-9 或 d/u/q/a" ;;
      status_label) echo "状态" ;;
      status_domain_ip) echo "域名/IP" ;;
      status_not_installed) echo "未安装" ;;
      *) echo "$key" ;;
    esac
  fi
}

_msg_prefix() {
  case "${LANG}" in
    "${LANG_EN}")
      case "$1" in
        info) echo "[INFO] " ;;
        warn) echo "[WARN] " ;;
        error) echo "[ERROR]" ;;
        ok) echo "[OK]" ;;
        *) echo "[INFO] " ;;
      esac ;;
    *)
      case "$1" in
        info) echo "[信息] " ;;
        warn) echo "[警告] " ;;
        error) echo "[错误]" ;;
        ok) echo "[OK]" ;;
        *) echo "[信息] " ;;
      esac ;;
  esac
}

_info()  { echo -e "${C_GREEN}$(_msg_prefix info)${C_RESET} $*"; }
_warn()  { echo -e "${C_YELLOW}$(_msg_prefix warn)${C_RESET} $*"; }
_error() { echo -e "${C_RED}$(_msg_prefix error)${C_RESET} $*"; }
_ok()    { echo -e "${C_GREEN}$(_msg_prefix ok)${C_RESET} $*"; }
_step()  { echo -e "  ${C_BOLD}${C_CYAN}[${1}/${2}]${C_RESET} $3"; }

# 流程文案翻译。菜单 key 保留在 t()，安装/管理流程使用 msg()，避免 key 相互覆盖。
msg() {
  local key="${1:-}"
  shift || true
  if [ "${LANG}" = "${LANG_EN}" ]; then
    case "$key" in
      docker_missing) echo "Docker not found, will auto-install..." ;;
      docker_menu) echo " Docker engine install method (choose by server location)" ;;
      docker_cn) echo "  1. China server (Aliyun mirror, fast)" ;;
      docker_intl) echo "  2. International server (Docker official script)" ;;
      docker_manual) echo "  3. Manual (skip, I will install myself)" ;;
      docker_choice) echo -n "Select [1-3] (default 2): " ;;
      invalid_123) echo "Invalid input, enter 1, 2 or 3" ;;
      aliyun_install) echo "Installing Docker via Aliyun mirror..." ;;
      aliyun_failed) echo "Aliyun mirror install failed, trying official script..." ;;
      docker_failed) echo "Docker install failed" ;;
      official_install) echo "Installing Docker via official script..." ;;
      docker_skipped) echo "Skipped Docker install. Install manually and re-run this script." ;;
      docker_verify) echo "Verifying Docker..." ;;
      docker_installed) echo "Docker installed: $(docker --version)" ;;
      compose_missing) echo "docker compose not detected, installing compose plugin..." ;;
      compose_failed) echo "compose plugin install failed, install docker-compose manually" ;;
      docker_unusable) echo "Docker still unusable, troubleshoot manually" ;;
      docker_daemon_down) echo "Docker is installed but the daemon is not running; trying to start it..." ;;
      dep_missing) echo "Missing required command: ${1:-}" ;;
      mirror_menu) echo " Select image pull source (ghcr.io China acceleration)" ;;
      mirror_direct) echo "  1. Direct ghcr.io              (international VPS recommended)" ;;
      mirror_recommended) echo "  2. Recommended ghcr.chenby.cn   (China VPS recommended)" ;;
      mirror_backup) echo "  3. Backup ghcr.milu.moe        (China VPS alternative)" ;;
      mirror_nju) echo "  4. NJU mirror ghcr.nju.edu.cn    (education network, fast)" ;;
      mirror_proxy) echo "  5. DockerProxy ghcr.dockerproxy.com (CF acceleration)" ;;
      mirror_custom) echo "  c. Custom address (enter your accelerator)" ;;
      mirror_choice) echo -n "Select [1-5/c] (default 2): " ;;
      mirror_custom_prompt) echo -n "Enter custom mirror address (e.g. my.mirror.com): " ;;
      input_empty) echo "Input cannot be empty" ;;
      input_invalid) echo "Invalid input" ;;
      mirror_prefix) echo "Mirror prefix: ${1:-}" ;;
      mirror_unresolved) echo "Cannot resolve ${1:-}, check network or pull may fail" ;;
      dns_ok) echo "DNS resolution OK" ;;
      dns_failed) echo "Cannot resolve ${1:-}, possibly locked DNS or network issue" ;;
      solution) echo "  Troubleshooting:" ;;
      dns_solution1) echo "  1. Check whether DNS in /etc/resolv.conf works" ;;
      dns_solution2) echo "  2. Try a public DNS server:" ;;
      dns_solution3) echo "  3. Re-run this script after changing DNS" ;;
      port_tcp_busy) echo "TCP port ${1:-} is occupied; choose another DERP port or release it" ;;
      port_udp_busy) echo "UDP port ${1:-} is occupied; choose another STUN port or release it" ;;
      port_solution1) echo "  1. Check the process: ss -tulnp | grep -E '${1:-}|${2:-}'" ;;
      port_solution2) echo "  2. Reinstall after changing the ports" ;;
      ports_free) echo "All ports are available" ;;
      verify_title) echo " Verify-clients (anti-abuse)" ;;
      verify_desc1) echo " When enabled, only devices in your tailnet can use this DERP relay" ;;
      verify_desc2) echo " Tailscale client must be installed and logged in on this VPS" ;;
      verify_desc3) echo " Disabled by default; leave disabled if you are the only user" ;;
      verify_prompt) echo "Enable verify-clients?" ;;
      verify_enabled) echo "Verify-clients enabled. Checking tailscale client..." ;;
      tailscale_missing) echo "tailscale client not found, installing automatically..." ;;
      tailscale_install_failed) echo "tailscale installation failed, install it manually and retry" ;;
      tailscale_ready) echo "tailscale client installed; the DERP container will log in after startup" ;;
      tailscale_installing) echo "Installing tailscale client..." ;;
      tailscale_installed) echo "tailscale installation complete" ;;
      tailscale_login_command) echo "  Run the following command to log in to your tailnet:" ;;
      tailscale_login_hint) echo "  Follow the browser prompt to authorize" ;;
      dns_checking) echo "Checking DNS status..." ;;
      dns_healthy) echo "DNS is healthy, no fix needed" ;;
      current_dns) echo "  Current DNS configuration:" ;;
      dns_title) echo " Aliyun VPS DNS Fix Tool" ;;
      aliyun_dns_issue) echo " Aliyun internal DNS (100.100.2.136/138) often times out" ;;
      fix_method) echo " Fix method: use public DNS instead" ;;
      aliyun_dns) echo "   - Aliyun public DNS: 223.5.5.5 / 223.6.6.6" ;;
      google_dns) echo "   - Google DNS: 8.8.8.8 / 8.8.4.4" ;;
      fix_auto) echo "  1. Auto fix (recommended)" ;;
      fix_manual) echo "  2. Manual fix (configure yourself)" ;;
      fix_skip) echo "  3. Skip" ;;
      fix_choice) echo -n "Select [1-4] (default 1): " ;;
      fixing_dns) echo "Fixing DNS..." ;;
      dns_fixed) echo "DNS fixed! github.com now resolves" ;;
      dns_unfixed) echo "DNS still broken after fix; check network config" ;;
      fix_manual_steps) echo "Manual fix steps:" ;;
      fix_skip_msg) echo "Skipped" ;;
      fix_restore) echo "  4. Restore previous DNS backup" ;;
      fix_restored) echo "DNS configuration restored from backup" ;;
      fix_no_backup) echo "No DNS backup found" ;;
      fix_restore_failed) echo "Failed to restore DNS backup" ;;
      press_return) echo -n "Press Enter to return..." ;;
      cancelled) echo "Cancelled" ;;
      checking_own_package) echo "Checking your fork's ghcr package: ${1:-}" ;;
      pkg_not_found) echo "Package NOT FOUND: ${1:-}" ;;
      pkg_howto_generate) echo "This fork has no image package yet. Go to GitHub → Actions → 'Build DERP image' → Run workflow to generate it (build-derper-image.yml pushes to your own ghcr.io)." ;;
      pkg_no_version_tag) echo "Package ${1:-} has no version tag (only latest/sha256). Run the build workflow to publish a versioned tag." ;;
      pkg_latest) echo "Latest package tag: ${1:-}" ;;
      pkg_current) echo "Currently running: ${1:-}" ;;
      pkg_version_unknown) echo "unknown (container not running or image has no version label)" ;;
      pkg_up_to_date) echo "Already up to date (${1:-}). No upgrade needed." ;;
      pkg_confirm_upgrade) echo "Upgrade to ${1:-}?" ;;
      pkg_pulling) echo "Pulling image: ${1:-}" ;;
      pkg_pull_failed) echo "Failed to pull image. Version unchanged." ;;
      pkg_upgraded) echo "DERP upgraded" ;;
      pkg_upgrade_failed) echo "Container not running after upgrade. Check logs." ;;
      bbr_checking) echo "Checking system BBR support..." ;;
      kernel_version) echo "Kernel version: ${1:-}" ;;
      current_algorithm) echo "  Current algorithm: ${1:-}" ;;
      bbr_already) echo "BBR already enabled (congestion control: bbr)" ;;
      disable_bbr_hint) echo "To disable BBR:" ;;
      disable_bbr_step1) echo "  sed -i '/net.core.default_qdisc/d; /net.ipv4.tcp_congestion_control/d' /etc/sysctl.d/99-bbr.conf" ;;
      disable_bbr_step2) echo "  sysctl -p /etc/sysctl.d/99-bbr.conf" ;;
      disable_bbr_step3) echo "  sysctl -w net.ipv4.tcp_congestion_control=cubic" ;;
      module_load) echo "  Module load: ${1:-}" ;;
      module_unavailable) echo "  Module unavailable: ${1:-}" ;;
      available_algorithms) echo "  Available algorithms: ${1:-}" ;;
      kernel_ok) echo "  Kernel version: ${1:-} (≥ 4.9, BBR supported)" ;;
      bbr_supported) echo "System supports BBR, acceleration available" ;;
      enable_bbr_prompt) echo "Enable BBR acceleration (TCP optimization, good for China VPS)?" ;;
      enabling_bbr) echo "Enabling BBR..." ;;
      bbr_enabled) echo "BBR enabled! Congestion control: ${1:-}" ;;
      bbr_failed) echo "BBR config may not be active; current: ${1:-}" ;;
      bbr_skipped) echo "Skipped" ;;
      bbr_not_supported) echo "Current environment does not support BBR (all checks failed)" ;;
      kernel_unsupported) echo "Current kernel does not support BBR; try installing a new kernel" ;;
      install_kernel) echo "  1. Try installing new kernel (some old systems need this)" ;;
      skip_kernel) echo "  2. Skip, I will handle it" ;;
      kernel_source) echo " Kernel source selection" ;;
      kernel_source_cn) echo "  1. China server (mirror, fast)" ;;
      kernel_source_intl) echo "  2. International server (official source)" ;;
      kernel_source_manual) echo "  3. Manual (skip, I'll do it)" ;;
      kernel_source_choice) echo -n "Select [1-3] (default 1): " ;;
      kernel_skipped_msg) echo "Skipped; install kernel manually later" ;;
      debian_installing) echo "Debian/Ubuntu: installing mainline kernel..." ;;
      debian_mirror) echo "Using China mirror..." ;;
      debian_failed) echo "Auto kernel install failed; install manually and retry" ;;
      rhel_installing) echo "RHEL family: installing mainline kernel..." ;;
      rhel_mirror) echo "Using China mirror (Aliyun elrepo)..." ;;
      rhel_failed) echo "Auto kernel install failed; install manually and retry" ;;
      kernel_done) echo "Kernel install complete! Reboot to activate:" ;;
      reboot_hint) echo "  Reboot then re-run this menu to enable BBR" ;;
      unknown_system) echo "Unsupported system (${1:-}); install kernel manually" ;;
      derp_domain_title) echo " Configure DERP domain/IP" ;;
      ip_mode) echo "Pure IP mode: detecting public IP..." ;;
      detected_ip) echo "Detected public IP: ${1:-}" ;;
      use_detected_ip) echo "Use this IP as DERP address?" ;;
      manual_ip) echo -n "Enter public IP: " ;;
      invalid_ip) echo "Invalid IP format" ;;
      auto_ip_failed) echo "Auto IP detection failed, please enter manually" ;;
      domain_prompt) echo "Enter domain (or public IP)" ;;
      domain_example) echo "Domain example: derp.example.com (must resolve here, CF proxy off/gray cloud)" ;;
      ip_example) echo "IP example:   1.2.3.4" ;;
      domain_ip_prompt) echo -n "Domain/IP: " ;;
      invalid_domain_ip) echo "Invalid format, enter a valid domain or IP" ;;
      derp_address) echo "DERP address: ${1:-}" ;;
      ports_title) echo " Configure ports" ;;
      derp_port) echo -n "DERP port (TCP, default 12345, high port recommended): " ;;
      derp_port_retry) echo -n "DERP port (TCP, default 12345): " ;;
      stun_port) echo -n "STUN port (UDP, default 3478): " ;;
      stun_port_retry) echo -n "STUN port (UDP, default 3478): " ;;
      invalid_port) echo "Invalid port (1-65535)" ;;
      firewall_title) echo " Firewall/security group reminder" ;;
      firewall_intro) echo " Allow the following in your VPS provider security group:" ;;
      firewall_derp) echo "   - TCP  ${1:-}  (DERP relay)" ;;
      firewall_stun) echo "   - UDP  ${1:-}  (STUN)" ;;
      firewall_http) echo "   - TCP  80  (Let's Encrypt certificate verification)" ;;
      firewall_confirm) echo -n "Confirmed allowed? Press Enter to continue..." ;;
      firewall_local_title) echo " Local firewall detected: ${1:-} (separate from the cloud security group)" ;;
      firewall_local_warn) echo " STUN/UDP must also be open on this host, otherwise this DERP is never selected." ;;
      firewall_local_cmd) echo "   Manual command: ${1:-}" ;;
      firewall_local_ask) echo -n "Open DERP/STUN ports in ${1:-} automatically?" ;;
      firewall_local_opened) echo "Local firewall ports opened" ;;
      firewall_local_open_failed) echo "Failed to open local firewall ports, add them manually" ;;
      dirs_created) echo "Directories created: ${1:-}" ;;
      config_written) echo "Config written to ${1:-}" ;;
      install_start) echo "Starting Tailscale DERP (Docker) installation" ;;
      already_installed) echo "Existing derp detected (${INSTALL_DIR} exists)" ;;
      reinstall_prompt) echo "Reinstall and overwrite existing config?" ;;
      install_cancelled) echo "Installation cancelled" ;;
      cleanup_old) echo "Cleaning old config..." ;;
      dns_retry) echo "Check network or fix DNS and retry" ;;
      no_docker) echo "Docker is not installed" ;;
      install_docker_prompt) echo "Install Docker automatically?" ;;
      docker_retry) echo "Cancelled. Install Docker manually and retry." ;;
      compose_download_failed) echo "Failed to download compose template (all sources unreachable)" ;;
      rollback_cleanup) echo "Rollback: cleaning config directory" ;;
      compose_downloaded) echo "Compose template downloaded" ;;
      compose_no_http_port) echo "HTTP port 80 not required; host port 80 mapping removed" ;;
      verify_socket) echo "Verify-clients enabled: tailscale socket mounted" ;;
      image_pull_failed) echo "Failed to pull image" ;;
      image_tip) echo "  Troubleshooting:" ;;
      image_tip1) echo "  1. Check image address: ${1:-}" ;;
      image_tip2) echo "  2. On China networks, try an accelerator (choose 2 or 3 in the mirror step)" ;;
      image_tip3) echo "  3. Check whether Docker has a registry mirror configured" ;;
      image_pulled) echo "Image pulled successfully" ;;
      compose_missing_error) echo "docker compose not found; install it first" ;;
      compose_config_failed) echo "docker-compose.yml config validation failed!" ;;
      compose_config_tip1) echo "  1. Config retained at ${1:-}; inspect docker-compose.yml" ;;
      compose_config_tip2) echo "  2. Run ${1:-} config to see the exact error" ;;
      compose_config_tip3) echo "  3. Select 8 to uninstall before reinstalling" ;;
      config_retained) echo "Config retained at ${1:-} for diagnosis; nothing was deleted" ;;
      compose_start_failed) echo "Docker Compose startup failed" ;;
      compose_rollback) echo "Rollback: stopped containers; config retained at ${1:-}" ;;
      compose_start_tip1) echo "  1. Check logs: docker logs derper" ;;
      compose_start_tip2) echo "  2. Check config: ${1:-}/docker-compose.yml and ${1:-}/.env" ;;
      container_running) echo "DERP container is running" ;;
      container_status) echo "Container status: ${1:-}; check logs" ;;
      auth_title) echo " Verify-clients enabled; tailscale login required" ;;
      auth_run) echo "Running tailscale up..." ;;
      auth_link) echo "  Copy the link below into a browser to authorize:" ;;
      tailscale_not_found) echo "tailscale not detected; install and log in manually" ;;
      logged_in_prompt) echo -n "  Is tailscale logged in? Press Enter to continue..." ;;
      register_script) echo "Downloading the management script from GitHub..." ;;
      register_failed) echo "Script download failed; manually download to ${1:-}/install.sh" ;;
      registered) echo "derp command registered (${1:-})" ;;
      install_complete) echo "  Installation complete!" ;;
      summary_derp) echo "  DERP address:   ${1:-}:${2:-}" ;;
      summary_stun) echo "  STUN port:      ${1:-} (UDP)" ;;
      summary_cert) echo "  Certificate:    ${1:-}" ;;
      summary_command) echo "  Management cmd:  derp" ;;
      next_steps) echo "  Next steps:" ;;
      next_acl) echo "  1. Open Tailscale admin console → Access Controls (ACL)" ;;
      next_derpmap) echo "  2. Add the node under derpMap.Regions (see menu 7)" ;;
      next_restart) echo "  3. Restart your tailscale client to apply the config" ;;
      cert_le_title) echo "  Let's Encrypt certificate — configuration" ;;
      cert_le_1) echo "  1. Make sure the domain resolves to this server (Cloudflare: add an A record)" ;;
      cert_le_2) echo "     Proxy status must be DNS-only/gray cloud; DERP requires direct access" ;;
      cert_le_3) echo "  2. Open TCP port 80 for the HTTP-01 challenge" ;;
      cert_le_4) echo "  3. The certificate renews automatically; verify-clients is supported" ;;
      cert_ip_title) echo "  Self-signed certificate (public IP) — configuration" ;;
      cert_ip_1) echo "  1. No domain is required; an IP-SAN certificate is generated automatically" ;;
      cert_ip_2) echo "  2. Port 80 is not required; certificate validity is 10 years" ;;
      cert_ip_3) echo "  3. The ACL config (menu 7) includes the CertName fingerprint for client trust" ;;
      cert_cf_title) echo "  Cloudflare Origin CA — configuration" ;;
      cert_cf_1) echo "  1. The certificate was issued automatically through the Cloudflare API" ;;
      cert_cf_2) echo "     15-year validity; no port 80 or ICP filing is required" ;;
      cert_cf_3) echo "  2. The ACL config (menu 7) includes the CertName fingerprint for client trust" ;;
      cert_self_title) echo "  Self-signed certificate — configuration" ;;
      cert_self_1) echo "  1. No domain or port 80 is required" ;;
      cert_self_2) echo "  2. A 10-year certificate is generated on first startup" ;;
      cert_self_3) echo "  3. The ACL config (menu 7) includes the CertName fingerprint for client trust" ;;
      press_return_continue) echo -n "Press Enter to continue..." ;;
      uninstall_title) echo " Full uninstall will remove:" ;;
      uninstall_item1) echo "  - DERP container and image" ;;
      uninstall_item2) echo "  - All config under ${1:-} (including certificates)" ;;
      uninstall_item3) echo "  - derp command link (legacy tderp alias too)" ;;
      uninstall_item4) echo "  - Tailscale login state (force re-login on next install)" ;;
      prompt_confirm_uninstall) echo -n "Confirm full uninstall? [y/N] " ;;
      info_cancelled) echo "Uninstall cancelled" ;;
      info_stop_container) echo "Stopping DERP container..." ;;
      info_remove_image) echo "Removing DERP image..." ;;
      info_remove_dirs) echo "Removing config directory and command link..." ;;
      info_cleanup_tailscale) echo "Cleaning Tailscale login state..." ;;
      ok_tailscale_logged_out) echo "Tailscale logged out" ;;
      ok_uninstall_done) echo "Uninstall complete" ;;
      prompt_return) echo -n "Press Enter to return..." ;;
      log_not_running) echo "DERP container is not running; cannot view logs" ;;
      log_live_hint) echo "  Live logs (Ctrl+C returns to menu)..." ;;
      restart_not_running) echo "DERP container is not running; cannot restart" ;;
      restart_doing) echo "Restarting derper container..." ;;
      restart_ok) echo "DERP restarted" ;;
      restart_fail) echo "DERP restart failed; check logs" ;;
      start_doing) echo "Starting derper container..." ;;
      start_ok) echo "DERP started" ;;
      start_fail) echo "DERP failed to start; check logs" ;;
      stop_not_running) echo "DERP container is not running" ;;
      stop_confirm) echo "Stop the DERP service?" ;;
      stop_ok) echo "DERP stopped" ;;
      acl_title) echo "Tailscale full ACL config" ;;
      acl_copy_1) echo "Copy everything below and replace the entire config in" ;;
      acl_copy_2) echo "Tailscale admin console -> Access Controls:" ;;
      acl_note_omit) echo "Note: OmitDefaultRegions=false keeps Tailscale official nodes as fallback; yours is preferred" ;;
      acl_secure_self) echo "Server uses a self-signed certificate; clients trust it via the CertName fingerprint (sha256-raw)" ;;
      acl_secure_pending) echo "Server uses a self-signed certificate; it is not generated yet - finish installation first, then view the ACL config" ;;
      acl_secure_cf) echo "Server uses a Cloudflare Origin CA certificate (private CA); clients trust it via the CertName fingerprint (sha256-raw)" ;;
      acl_secure_nofp) echo "Certificate exists but the SHA256 fingerprint could not be computed (check that openssl is installed)" ;;
      acl_secure_le) echo "Server uses a Let's Encrypt certificate (clients trust it natively; no extra field needed)" ;;
      acl_not_installed) echo "Not installed or config missing" ;;
      acl_return) echo "Press Enter to return to menu..." ;;
      first_run_download) echo "-> First run: downloading the management script..." ;;
      first_run_trying) echo "  Trying: ${1:-}" ;;
      first_run_registered) echo "derp command registered; type derp to manage" ;;
      first_run_failed) echo "Download failed; check your network and retry" ;;
      help_usage) echo "Usage: derp [command]" ;;
      help_none) echo "  (none)        open the interactive menu" ;;
      help_status) echo "  status        show service status" ;;
      help_logs) echo "  logs          view live logs" ;;
      help_restart) echo "  restart       restart the DERP container" ;;
      help_stop) echo "  stop          stop the DERP service" ;;
      help_update) echo "  update        update derper to the latest build" ;;
      help_acl) echo "  acl           show the ACL config" ;;
      help_bbr) echo "  bbr           configure BBR acceleration" ;;
      help_dns) echo "  dns           fix DNS (Aliyun VPS)" ;;
      help_updatescript) echo "  updatescript  update the derp script" ;;
      help_autoupdate) echo "  autoupdate    configure/run automatic derper image updates" ;;
      uninstall_item_autoupdate) echo "  - Auto-update timer/cron job" ;;
      autoupdate_title) echo " Auto-update derper image" ;;
      autoupdate_desc) echo " Daily check at 05:00 (server local time); upgrades in background with health check and automatic rollback on failure." ;;
      autoupdate_status_on) echo "Status: enabled (daily 05:00 server local time)" ;;
      autoupdate_status_off) echo "Status: disabled" ;;
      autoupdate_last_runs) echo " Recent log:" ;;
      autoupdate_opt_enable) echo "  1. Enable / refresh scheduled task" ;;
      autoupdate_opt_disable) echo "  2. Disable scheduled task" ;;
      autoupdate_opt_run) echo "  3. Check and upgrade now" ;;
      autoupdate_opt_back) echo "  0. Back" ;;
      autoupdate_choice) echo -n "Select [0-3]: " ;;
      autoupdate_enabled) echo "Auto-update enabled (systemd timer derp-autoupdate.timer)" ;;
      autoupdate_enabled_cron) echo "Auto-update enabled (cron job /etc/cron.d/derp-autoupdate)" ;;
      autoupdate_disabled) echo "Auto-update disabled" ;;
      autoupdate_enable_failed) echo "Failed to enable auto-update (check systemd / cron)" ;;
      autoupdate_install_prompt) echo "Enable daily automatic derper image upgrade (background, auto-rollback)?" ;;
      autoupdate_running) echo "Checking for derper image updates..." ;;
      autoupdate_log_header) echo "--- auto-update log ---" ;;
      au_start) echo "run at ${1:-}" ;;
      au_not_installed) echo "not installed; skip" ;;
      au_not_running) echo "container is not running; skip" ;;
      au_missing_dep) echo "missing dependency: ${1:-}; skip" ;;
      au_pkg_empty) echo "cannot get ghcr package tags (${1:-}); skip" ;;
      au_no_version_tag) echo "package has no version tag; skip" ;;
      au_current_unknown) echo "cannot read running image version label; skip" ;;
      au_up_to_date) echo "already latest: ${1:-}" ;;
      au_new_version) echo "new version available: ${1:-} -> ${2:-}; pulling ${3:-}" ;;
      au_pull_failed) echo "docker pull failed; version unchanged" ;;
      au_compose_missing) echo "docker compose not found; skip" ;;
      au_upgraded) echo "upgraded to ${1:-}" ;;
      au_upgrade_failed) echo "upgrade failed; rolling back" ;;
      au_rolled_back) echo "rolled back to previous image" ;;
      au_rollback_failed) echo "rollback failed" ;;
      help_uninstall) echo "  uninstall     full uninstall" ;;
      cf_title) echo " Cloudflare Origin CA certificate setup" ;;
      cf_desc1) echo " This mode issues an Origin CA certificate via the Cloudflare API" ;;
      cf_desc2) echo " No port 80 and no ICP filing needed (clients trust it via the CertName fingerprint)" ;;
      cf_token_title) echo " [Prepare a CF API Token]" ;;
      cf_token_step1) echo "  1. Open https://dash.cloudflare.com/profile/api-tokens" ;;
      cf_token_step2) echo "  2. Create Token -> Permissions: SSL and Certificates -> Edit" ;;
      cf_token_step3) echo "     Zone Resources: the zone that owns your domain (e.g. bobvane.top)" ;;
      cf_token_step4) echo "  3. Copy the token (used once; this script never saves it)" ;;
      cf_domain_prompt) echo "Enter your domain (e.g. derp.bobvane.top): " ;;
      cf_domain_empty) echo "Domain cannot be empty" ;;
      cf_domain_invalid) echo "Invalid domain (domain only, no IP)" ;;
      cf_token_prompt) echo "Enter CF API Token: " ;;
      cf_token_empty) echo "Token cannot be empty" ;;
      cf_zone_failed) echo "Cannot get the zone via the CF API (invalid token or insufficient permissions)" ;;
      cf_zone_check) echo "Check: 1) token validity 2) SSL:Certificates:Edit permission 3) zone resources include ${1:-}" ;;
      cf_token_ok) echo "CF token verified (zone: ${1:-})" ;;
      cf_issuing) echo "Requesting an Origin CA certificate from Cloudflare..." ;;
      cf_no_openssl) echo "openssl not found; cannot generate a local CSR (please install openssl)" ;;
      cf_key_failed) echo "Private key generation failed" ;;
      cf_csr_failed) echo "CSR generation failed" ;;
      cf_csr_read_failed) echo "Failed to read the CSR" ;;
      cf_issue_failed) echo "CF certificate issuance failed" ;;
      cf_saved) echo "CF Origin CA certificate saved to ${1:-}" ;;
      cf_write_failed) echo "Failed to write the certificate file" ;;
      us_checking) echo "Current derp is v${1:-}; checking for a newer version..." ;;
      us_downloading) echo "Downloading: ${1:-}" ;;
      us_valid) echo "  -> version ${1:-}, valid" ;;
      us_no_version) echo "  -> downloaded but no version found, skipping" ;;
      us_syntax_bad) echo "  -> downloaded but syntax check failed, skipping" ;;
      us_dl_failed) echo "  -> download failed" ;;
      us_all_failed) echo "All sources failed or contained no valid file; check your network and retry" ;;
      us_newer_download_failed) echo "Newer version v${1:-} exists but could not be downloaded (best got: v${2:-}); check network and retry" ;;
      us_found) echo "New version v${1:-} found; updating..." ;;
      us_updated) echo "derp updated: v${1:-} -> v${2:-}" ;;
      us_reload) echo "Press Enter to reload the menu..." ;;
      us_reenter) echo "Please exit and run derp again to enter the menu (the new version will show)" ;;
      us_uptodate) echo "Already on the latest version v${1:-}; nothing to update" ;;
      need_root) echo "Please run as root (sudo or root user)" ;;
      env_synced) echo "Synced ${1:-}/.env (with variable mapping)" ;;
      *) echo "$key" ;;
    esac
  else
    case "$key" in
      docker_missing) echo "检测到未安装 Docker，准备自动安装..." ;;
      docker_menu) echo " Docker 引擎安装方式（按你的服务器所在地选择）" ;;
      docker_cn) echo "  1. 国内服务器（使用阿里云镜像源，速度快）" ;;
      docker_intl) echo "  2. 国外服务器（使用 Docker 官方脚本）" ;;
      docker_manual) echo "  3. 手动安装（跳过，我自行安装）" ;;
      docker_choice) echo -n "请选择 [1-3] (默认 2): " ;;
      invalid_123) echo "输入无效，请输入 1、2 或 3" ;;
      aliyun_install) echo "使用阿里云镜像源安装 Docker..." ;;
      aliyun_failed) echo "清华镜像源安装失败，尝试官方脚本..." ;;
      docker_failed) echo "Docker 安装失败" ;;
      official_install) echo "使用 Docker 官方脚本安装..." ;;
      docker_skipped) echo "跳过 Docker 安装。请手动安装后重新运行此脚本。" ;;
      docker_verify) echo "验证 Docker..." ;;
      docker_installed) echo "Docker 安装成功: $(docker --version)" ;;
      compose_missing) echo "未检测到 docker compose，尝试安装 compose 插件..." ;;
      compose_failed) echo "compose 插件安装失败，请手动安装 docker-compose" ;;
      docker_unusable) echo "Docker 安装后仍无法使用，请手动排查" ;;
      docker_daemon_down) echo "Docker 已安装但守护进程未运行，尝试启动..." ;;
      dep_missing) echo "缺少依赖命令：${1:-}" ;;
      mirror_menu) echo " 选择镜像拉取地址（ghcr.io 国内加速）" ;;
      mirror_direct) echo "  1. 默认直连  ghcr.io              （国外 VPS 推荐）" ;;
      mirror_recommended) echo "  2. 推荐加速  ghcr.chenby.cn       （国内 VPS 推荐）" ;;
      mirror_backup) echo "  3. 备用加速  ghcr.milu.moe        （国内 VPS 备选）" ;;
      mirror_nju) echo "  4. 南大镜像  ghcr.nju.edu.cn      （国内教育网，速度快）" ;;
      mirror_proxy) echo "  5. DockerProxy ghcr.dockerproxy.com （CF 加速）" ;;
      mirror_custom) echo "  c. 自定义地址（输入你的加速站）" ;;
      mirror_choice) echo -n "请选择 [1-5/c] (默认 2): " ;;
      mirror_custom_prompt) echo -n "请输入自定义镜像地址（如 my.mirror.com）: " ;;
      input_empty) echo "输入不能为空" ;;
      input_invalid) echo "输入无效" ;;
      mirror_prefix) echo "镜像前缀: ${1:-}" ;;
      mirror_unresolved) echo "无法解析 ${1:-}，请检查网络或后续拉取可能失败" ;;
      dns_ok) echo "DNS 解析正常" ;;
      dns_failed) echo "无法解析 ${1:-}，可能是 DNS 被锁定或网络问题" ;;
      solution) echo "  【解决方案】" ;;
      dns_solution1) echo "  1. 检查 /etc/resolv.conf 中的 DNS 是否正常" ;;
      dns_solution2) echo "  2. 可尝试修改为公共 DNS：" ;;
      dns_solution3) echo "  3. 修改后重新运行脚本" ;;
      port_tcp_busy) echo "端口 ${1:-}(TCP) 已被占用，请更换 DERP 端口或先释放该端口" ;;
      port_udp_busy) echo "端口 ${1:-}(UDP) 已被占用，请更换 STUN 端口或先释放该端口" ;;
      port_solution1) echo "  1. 查看占用进程: ss -tulnp | grep -E '${1:-}|${2:-}'" ;;
      port_solution2) echo "  2. 更换端口后重新安装" ;;
      ports_free) echo "端口均空闲" ;;
      verify_title) echo " 防白嫖（verify-clients）" ;;
      verify_desc1) echo " 开启后，只有你 tailnet 内的设备才能使用此 DERP 中继" ;;
      verify_desc2) echo " 需要 VPS 上安装 tailscale 客户端并登录到你的 tailnet" ;;
      verify_desc3) echo " 默认不开启；如果你只自己用，可不开启" ;;
      verify_prompt) echo "是否开启防白嫖（verify-clients）？" ;;
      verify_enabled) echo "已开启防白嫖。检测 tailscale 客户端..." ;;
      tailscale_missing) echo "未检测到 tailscale 客户端，将自动安装..." ;;
      tailscale_install_failed) echo "tailscale 自动安装失败，请手动安装后重试" ;;
      tailscale_ready) echo "tailscale 客户端已安装，DERP 容器启动后将自动登录" ;;
      tailscale_installing) echo "安装 tailscale 客户端..." ;;
      tailscale_installed) echo "tailscale 安装完成" ;;
      tailscale_login_command) echo "  请执行以下命令登录到你的 tailnet：" ;;
      tailscale_login_hint) echo "  根据提示在浏览器中登录授权" ;;
      dns_checking) echo "检测 DNS 状态..." ;;
      dns_healthy) echo "DNS 正常，无需修复" ;;
      current_dns) echo "  当前 DNS 配置：" ;;
      dns_title) echo " 阿里云 VPS DNS 修复工具" ;;
      aliyun_dns_issue) echo " 阿里云内网 DNS（100.100.2.136/138）经常超时导致域名无法解析" ;;
      fix_method) echo " 修复方案：使用公共 DNS 替代" ;;
      aliyun_dns) echo "   - 阿里云公共 DNS: 223.5.5.5 / 223.6.6.6" ;;
      google_dns) echo "   - Google DNS: 8.8.8.8 / 8.8.4.4" ;;
      fix_auto) echo "  1. 一键修复（推荐）" ;;
      fix_manual) echo "  2. 手动修复（自行配置）" ;;
      fix_skip) echo "  3. 跳过" ;;
      fix_choice) echo -n "请选择 [1-4] (默认 1): " ;;
      fixing_dns) echo "修复 DNS..." ;;
      dns_fixed) echo "DNS 修复成功！github.com 已可解析" ;;
      dns_unfixed) echo "DNS 修复后仍无法解析，请检查网络配置" ;;
      fix_manual_steps) echo "手动修复步骤：" ;;
      fix_skip_msg) echo "已跳过" ;;
      fix_restore) echo "  4. 恢复上次备份的 DNS 配置" ;;
      fix_restored) echo "已从备份恢复 DNS 配置" ;;
      fix_no_backup) echo "未找到 DNS 备份文件" ;;
      fix_restore_failed) echo "恢复 DNS 备份失败" ;;
      press_return) echo "按回车返回..." ;;
      cancelled) echo "已取消" ;;
      checking_own_package) echo "正在检查你 fork 的 ghcr 镜像包：${1:-}" ;;
      pkg_not_found) echo "未找到镜像包：${1:-}" ;;
      pkg_howto_generate) echo "当前 fork 还没有生成镜像包。请到 GitHub → Actions → 'Build DERP image' → Run workflow 生成（build-derper-image.yml 会推送到你自己的 ghcr.io）。" ;;
      pkg_no_version_tag) echo "镜像包 ${1:-} 没有版本标签（只有 latest/sha256）。请运行构建工作流发布带版本号的标签。" ;;
      pkg_latest) echo "最新包标签：${1:-}" ;;
      pkg_current) echo "当前运行：${1:-}" ;;
      pkg_version_unknown) echo "未知（容器未运行或镜像无版本标签）" ;;
      pkg_up_to_date) echo "已是最新版本（${1:-}），无需升级。" ;;
      pkg_confirm_upgrade) echo "确认升级到 ${1:-}？" ;;
      pkg_pulling) echo "正在拉取镜像：${1:-}" ;;
      pkg_pull_failed) echo "拉取镜像失败，版本未变。" ;;
      pkg_upgraded) echo "DERP 升级完成" ;;
      pkg_upgrade_failed) echo "升级后容器未运行，请查看日志。" ;;
      bbr_checking) echo "检查系统 BBR 支持情况..." ;;
      kernel_version) echo "内核版本: ${1:-}" ;;
      current_algorithm) echo "  当前算法: ${1:-}" ;;
      bbr_already) echo "BBR 已启用（拥塞控制算法: bbr）" ;;
      disable_bbr_hint) echo "如需关闭 BBR：" ;;
      disable_bbr_step1) echo "  sed -i '/net.core.default_qdisc/d; /net.ipv4.tcp_congestion_control/d' /etc/sysctl.d/99-bbr.conf" ;;
      disable_bbr_step2) echo "  sysctl -p /etc/sysctl.d/99-bbr.conf" ;;
      disable_bbr_step3) echo "  sysctl -w net.ipv4.tcp_congestion_control=cubic" ;;
      module_load) echo "  模块加载: ${1:-}" ;;
      module_unavailable) echo "  模块加载: ${1:-} 模块不可用" ;;
      available_algorithms) echo "  可用算法: ${1:-}" ;;
      kernel_ok) echo "  内核版本: ${1:-} (≥ 4.9，支持 BBR)" ;;
      bbr_supported) echo "系统支持 BBR，可开启加速" ;;
      enable_bbr_prompt) echo "是否开启 BBR 加速（TCP 性能优化，适合国内 VPS）？" ;;
      enabling_bbr) echo "开启 BBR..." ;;
      bbr_enabled) echo "BBR 已启用！拥塞控制算法: ${1:-}" ;;
      bbr_failed) echo "BBR 配置可能未生效，当前算法: ${1:-}" ;;
      bbr_skipped) echo "已跳过" ;;
      bbr_not_supported) echo "当前环境不支持 BBR（所有检测均未通过）" ;;
      kernel_unsupported) echo "当前内核不支持 BBR，可尝试安装新内核" ;;
      install_kernel) echo "  1. 尝试安装新内核（部分老系统需要）" ;;
      skip_kernel) echo "  2. 跳过，我自行处理" ;;
      kernel_source) echo " 内核安装源选择" ;;
      kernel_source_cn) echo "  1. 国内服务器（使用镜像源，速度快）" ;;
      kernel_source_intl) echo "  2. 国外服务器（使用官方源）" ;;
      kernel_source_manual) echo "  3. 手动安装（跳过，我自行安装）" ;;
      kernel_source_choice) echo -n "请选择 [1-3] (默认 1): " ;;
      kernel_skipped_msg) echo "已跳过，请自行安装内核" ;;
      debian_installing) echo "Debian/Ubuntu 系统：安装主线内核..." ;;
      debian_mirror) echo "使用国内镜像源..." ;;
      debian_failed) echo "自动安装内核失败，请手动安装后重试" ;;
      rhel_installing) echo "RHEL 系列系统：安装主线内核..." ;;
      rhel_mirror) echo "使用国内镜像源 (阿里云镜像)..." ;;
      rhel_failed) echo "自动安装内核失败，请手动安装后重试" ;;
      kernel_done) echo "内核安装完成！请重启系统使新内核生效：" ;;
      reboot_hint) echo "  重启后重新运行此菜单开启 BBR" ;;
      unknown_system) echo "未能识别的系统 (${1:-})，请手动安装内核" ;;
      derp_domain_title) echo " 配置 DERP 域名/IP" ;;
      ip_mode) echo "纯 IP 模式：自动获取公网 IP..." ;;
      detected_ip) echo "检测到公网 IP: ${1:-}" ;;
      use_detected_ip) echo "使用此 IP 作为 DERP 地址？" ;;
      manual_ip) echo "请输入公网 IP: " ;;
      invalid_ip) echo "IP 格式不正确" ;;
      auto_ip_failed) echo "自动获取公网 IP 失败，请手动输入" ;;
      domain_prompt) echo "请输入域名（或公网 IP）" ;;
      domain_example) echo "域名示例: derp.example.com（需已解析到本机，CF 关闭代理/灰色云朵）" ;;
      ip_example) echo "IP 示例:   1.2.3.4" ;;
      domain_ip_prompt) echo -n "域名/IP: " ;;
      invalid_domain_ip) echo "格式不正确，请输入有效域名或 IP" ;;
      derp_address) echo "DERP 地址: ${1:-}" ;;
      ports_title) echo " 配置端口" ;;
      derp_port) echo "DERP 端口 (TCP, 默认 12345, 建议高位端口): " ;;
      derp_port_retry) echo "DERP 端口 (TCP, 默认 12345): " ;;
      stun_port) echo "STUN 端口 (UDP, 默认 3478): " ;;
      stun_port_retry) echo "STUN 端口 (UDP, 默认 3478): " ;;
      invalid_port) echo "端口格式不正确（1-65535）" ;;
      firewall_title) echo " 防火墙/安全组放行提醒" ;;
      firewall_intro) echo " 请在 VPS 服务商（阿里云/腾讯云等）安全组中放行：" ;;
      firewall_derp) echo "   - TCP  ${1:-}  (DERP 中继)" ;;
      firewall_stun) echo "   - UDP  ${1:-}  (STUN)" ;;
      firewall_http) echo "   - TCP  80  (Let's Encrypt 证书验证)" ;;
      firewall_confirm) echo "已确认放行？按回车继续..." ;;
      firewall_local_title) echo " 检测到本机防火墙：${1:-}（与云厂商安全组是两处独立关口）" ;;
      firewall_local_warn) echo " STUN/UDP 必须在本机也放行，否则该 DERP 永远不会被客户端选中。" ;;
      firewall_local_cmd) echo "   手动放行：${1:-}" ;;
      firewall_local_ask) echo -n "是否自动在 ${1:-} 中放行 DERP/STUN 端口？" ;;
      firewall_local_opened) echo "本机防火墙端口已放行" ;;
      firewall_local_open_failed) echo "本机防火墙放行失败，请手动处理" ;;
      dirs_created) echo "目录已创建: ${1:-}" ;;
      config_written) echo "配置已写入 ${1:-}" ;;
      install_start) echo "开始安装 Tailscale DERP（Docker 版）" ;;
      already_installed) echo "检测到已安装 derp（${INSTALL_DIR} 已存在）" ;;
      reinstall_prompt) echo "是否重新安装（覆盖现有配置）？" ;;
      install_cancelled) echo "已取消安装" ;;
      cleanup_old) echo "清理旧配置..." ;;
      dns_retry) echo "请检查网络或修改 DNS 后重试" ;;
      no_docker) echo "未安装 Docker" ;;
      install_docker_prompt) echo "是否自动安装 Docker？" ;;
      docker_retry) echo "已取消，请手动安装 Docker 后重试" ;;
      compose_download_failed) echo "下载 compose 模板失败（多源均不可达）" ;;
      rollback_cleanup) echo "回滚：清理配置目录" ;;
      compose_downloaded) echo "compose 模板已获取" ;;
      compose_no_http_port) echo "无需 80 端口，已移除宿主机 80 端口映射" ;;
      verify_socket) echo "防白嫖模式：已挂载 tailscale socket" ;;
      image_pull_failed) echo "拉取镜像失败" ;;
      image_tip) echo "  【排查建议】" ;;
      image_tip1) echo "  1. 检查镜像源地址是否正确: ${1:-}" ;;
      image_tip2) echo "  2. 若是国内网络，尝试用加速地址（镜像源步骤选择 2 或 3）" ;;
      image_tip3) echo "  3. 检查 Docker 是否配置了 registry 镜像加速" ;;
      image_pulled) echo "镜像拉取成功" ;;
      compose_missing_error) echo "未找到 docker compose，请先安装" ;;
      compose_config_failed) echo "docker-compose.yml 配置校验失败！" ;;
      compose_config_tip1) echo "  1. 配置已保留在 ${1:-}，可手动查看 docker-compose.yml" ;;
      compose_config_tip2) echo "  2. 运行 ${1:-} config 查看具体报错" ;;
      compose_config_tip3) echo "  3. 可先选择 8 完全卸载后重装" ;;
      config_retained) echo "⚠️ 已保留配置 ${1:-} 供诊断，未删除" ;;
      compose_start_failed) echo "Docker Compose 启动失败" ;;
      compose_rollback) echo "回滚：停止容器（保留配置 ${1:-} 供诊断）" ;;
      compose_start_tip1) echo "  1. 查看容器日志: docker logs derper" ;;
      compose_start_tip2) echo "  2. 查看配置: ${1:-}/docker-compose.yml 与 ${1:-}/.env" ;;
      container_running) echo "DERP 容器运行中" ;;
      container_status) echo "容器状态: ${1:-}，请查看日志" ;;
      auth_title) echo " 防白嫖已开启，需要登录 tailscale" ;;
      auth_run) echo "执行 tailscale up..." ;;
      auth_link) echo "  请复制下方链接到浏览器完成授权：" ;;
      tailscale_not_found) echo "未检测到 tailscale，请手动安装并登录" ;;
      logged_in_prompt) echo "  tailscale 已登录？（回车继续）..." ;;
      register_script) echo "通过 GitHub 下载安装脚本..." ;;
      register_failed) echo "下载安装脚本失败，可手动下载到 ${1:-}/install.sh" ;;
      registered) echo "derp 命令已注册（${1:-}）" ;;
      install_complete) echo "  ✅ 安装完成！" ;;
      summary_derp) echo "  DERP 地址:   ${1:-}:${2:-}" ;;
      summary_stun) echo "  STUN 端口:   ${1:-} (UDP)" ;;
      summary_cert) echo "  证书方式:    ${1:-}" ;;
      summary_command) echo "  管理命令:    derp" ;;
      next_steps) echo "  接下来：" ;;
      next_acl) echo "  1. 打开 Tailscale 管理后台 → Access Controls (ACL)" ;;
      next_derpmap) echo "  2. 在 derpMap.Regions 中添加节点（见菜单 7）" ;;
      next_restart) echo "  3. 重启你的 tailscale 客户端使配置生效" ;;
      cert_le_title) echo "  【Let's Encrypt 自动证书 — 配置说明】" ;;
      cert_le_1) echo "  1. 请确保域名已解析到本机 IP（以 Cloudflare 为例，添加 A 记录）" ;;
      cert_le_2) echo "     代理状态必须关闭（灰色云朵），DERP 需要直连" ;;
      cert_le_3) echo "  2. 请开放 TCP 80 端口用于 HTTP-01 验证" ;;
      cert_le_4) echo "  3. 证书自动申请和续期，此模式支持 verify-clients" ;;
      cert_ip_title) echo "  【自签名证书（纯 IP）— 配置说明】" ;;
      cert_ip_1) echo "  1. 无需域名，脚本会自动生成带 IP SAN 的证书" ;;
      cert_ip_2) echo "  2. 无需开放 80 端口，证书有效期 10 年" ;;
      cert_ip_3) echo "  3. ACL 配置（菜单7）已含 CertName 指纹，客户端据此信任自签证书" ;;
      cert_cf_title) echo "  【Cloudflare Origin CA — 配置说明】" ;;
      cert_cf_1) echo "  1. 已通过 CF API 自动签发证书" ;;
      cert_cf_2) echo "     有效期 15 年，无需开放 80 端口，无需备案" ;;
      cert_cf_3) echo "  2. ACL 配置（菜单 7）已含 CertName 指纹，客户端据此信任证书" ;;
      cert_self_title) echo "  【自签名证书 — 配置说明】" ;;
      cert_self_1) echo "  1. 无需域名、无需开放 80 端口" ;;
      cert_self_2) echo "  2. 首次启动时自动生成有效期 10 年的证书" ;;
      cert_self_3) echo "  3. ACL 配置（菜单7）已含 CertName 指纹，客户端据此信任自签证书" ;;
      press_return_continue) echo -n "按回车继续..." ;;
      uninstall_title) echo " 完全卸载将删除：" ;;
      uninstall_item1) echo "  - DERP 容器与镜像" ;;
      uninstall_item2) echo "  - ${1:-} 下的全部配置（含证书）" ;;
      uninstall_item3) echo "  - derp 命令链接（含旧 tderp 别名）" ;;
      uninstall_item4) echo "  - Tailscale 登录状态（下次安装强制重新登录）" ;;
      prompt_confirm_uninstall) echo -n "确认完全卸载？[y/N] " ;;
      info_cancelled) echo "已取消卸载" ;;
      info_stop_container) echo "正在停止 DERP 容器..." ;;
      info_remove_image) echo "正在删除 DERP 镜像..." ;;
      info_remove_dirs) echo "正在删除配置目录与命令链接..." ;;
      info_cleanup_tailscale) echo "正在清理 Tailscale 登录状态..." ;;
      ok_tailscale_logged_out) echo "Tailscale 已退出登录" ;;
      ok_uninstall_done) echo "卸载完成" ;;
      prompt_return) echo -n "按回车返回..." ;;
      log_not_running) echo "DERP 容器未运行，无法查看日志" ;;
      log_live_hint) echo "  实时日志（Ctrl+C 返回菜单）..." ;;
      restart_not_running) echo "DERP 容器未运行，无法重启" ;;
      restart_doing) echo "重启 derper 容器..." ;;
      restart_ok) echo "DERP 重启成功" ;;
      restart_fail) echo "DERP 重启失败，请查看日志" ;;
      start_doing) echo "正在启动 derper 容器..." ;;
      start_ok) echo "DERP 已启动" ;;
      start_fail) echo "DERP 启动失败，请查看日志" ;;
      stop_not_running) echo "DERP 容器未运行" ;;
      stop_confirm) echo "确认停止 DERP 服务？" ;;
      stop_ok) echo "DERP 已停止" ;;
      acl_title) echo "Tailscale 完整 ACL 配置" ;;
      acl_copy_1) echo "复制以下全部内容，整体替换 Tailscale 管理后台 →" ;;
      acl_copy_2) echo "Access Controls 里的整个配置：" ;;
      acl_note_omit) echo "提示：OmitDefaultRegions=false 保留 Tailscale 官方节点作兜底，你的节点优先使用" ;;
      acl_secure_self) echo "服务器使用自签名证书，客户端通过 CertName 指纹(sha256-raw)信任该证书" ;;
      acl_secure_pending) echo "服务器使用自签名证书；证书尚未生成，请先完成安装后再查看 ACL 配置" ;;
      acl_secure_cf) echo "服务器使用 Cloudflare Origin CA 证书（私有 CA），客户端通过 CertName 指纹(sha256-raw)信任该证书" ;;
      acl_secure_nofp) echo "证书存在但无法计算 SHA256 指纹（请检查是否已安装 openssl）" ;;
      acl_secure_le) echo "服务器使用 Let's Encrypt 证书，客户端原生信任，无需额外字段" ;;
      acl_not_installed) echo "未安装或配置缺失" ;;
      acl_return) echo "按回车返回菜单..." ;;
      first_run_download) echo "→ 首次运行，下载安装脚本到本地..." ;;
      first_run_trying) echo "  尝试: ${1:-}" ;;
      first_run_registered) echo "derp 命令已注册，输入 derp 即可管理" ;;
      first_run_failed) echo "下载失败，请检查网络后重试" ;;
      help_usage) echo "用法: derp [command]" ;;
      help_none) echo "  无参数        打开交互式管理菜单" ;;
      help_status) echo "  status        查看服务状态" ;;
      help_logs) echo "  logs          查看实时日志" ;;
      help_restart) echo "  restart       重启 DERP 容器" ;;
      help_stop) echo "  stop          停止 DERP 服务" ;;
      help_update) echo "  update        更新 derper 到最新版" ;;
      help_acl) echo "  acl           显示 ACL 配置" ;;
      help_bbr) echo "  bbr           配置 BBR 加速" ;;
      help_dns) echo "  dns           修复 DNS（阿里云VPS）" ;;
      help_updatescript) echo "  updatescript  更新 derp 管理脚本" ;;
      help_autoupdate) echo "  autoupdate    配置/立即运行 derper 镜像自动更新" ;;
      uninstall_item_autoupdate) echo "  - 自动更新定时任务（systemd timer / cron）" ;;
      autoupdate_title) echo " 自动更新 derper 镜像" ;;
      autoupdate_desc) echo " 每天 05:00（服务器本地时间）检查 ghcr 镜像包，有新版本时后台升级并健康检查，失败自动回滚。" ;;
      autoupdate_status_on) echo "状态: 已开启（每天 05:00 服务器本地时间检查）" ;;
      autoupdate_status_off) echo "状态: 未开启" ;;
      autoupdate_last_runs) echo " 最近运行日志:" ;;
      autoupdate_opt_enable) echo "  1. 开启/更新定时任务" ;;
      autoupdate_opt_disable) echo "  2. 关闭定时任务" ;;
      autoupdate_opt_run) echo "  3. 立即检查并升级" ;;
      autoupdate_opt_back) echo "  0. 返回" ;;
      autoupdate_choice) echo -n "请选择 [0-3]: " ;;
      autoupdate_enabled) echo "已开启自动更新（systemd timer derp-autoupdate.timer）" ;;
      autoupdate_enabled_cron) echo "已开启自动更新（cron 任务 /etc/cron.d/derp-autoupdate）" ;;
      autoupdate_disabled) echo "已关闭自动更新" ;;
      autoupdate_enable_failed) echo "开启自动更新失败，请检查 systemd / cron" ;;
      autoupdate_install_prompt) echo "是否开启每天自动检查并升级 derper 镜像（后台执行，失败自动回滚）？" ;;
      autoupdate_running) echo "正在检查 derper 镜像更新..." ;;
      autoupdate_log_header) echo "--- 自动更新日志 ---" ;;
      au_start) echo "运行时间 ${1:-}" ;;
      au_not_installed) echo "未安装，跳过" ;;
      au_not_running) echo "容器未运行，跳过" ;;
      au_missing_dep) echo "缺少依赖：${1:-}，跳过" ;;
      au_pkg_empty) echo "无法获取 ghcr 镜像包标签（${1:-}），跳过" ;;
      au_no_version_tag) echo "镜像包没有版本标签，跳过" ;;
      au_current_unknown) echo "无法读取当前运行镜像的版本标签，跳过" ;;
      au_up_to_date) echo "已是最新版本：${1:-}" ;;
      au_new_version) echo "发现新版本：${1:-} -> ${2:-}，拉取 ${3:-}" ;;
      au_pull_failed) echo "docker pull 失败，版本未变" ;;
      au_compose_missing) echo "未找到 docker compose，跳过" ;;
      au_upgraded) echo "已升级到 ${1:-}" ;;
      au_upgrade_failed) echo "升级失败，开始回滚" ;;
      au_rolled_back) echo "已回滚到旧镜像" ;;
      au_rollback_failed) echo "回滚失败" ;;
      help_uninstall) echo "  uninstall     完全卸载" ;;
      cf_title) echo " Cloudflare Origin CA 证书配置" ;;
      cf_desc1) echo " 本模式通过 Cloudflare API 签发 Origin CA 证书" ;;
      cf_desc2) echo " 优点：无需开放 80 端口、无需备案（客户端通过 CertName 指纹信任该证书）" ;;
      cf_token_title) echo " 【准备 CF API Token】" ;;
      cf_token_step1) echo "  1. 打开 https://dash.cloudflare.com/profile/api-tokens" ;;
      cf_token_step2) echo "  2. 创建 Token → 权限: SSL and Certificates → Edit" ;;
      cf_token_step3) echo "     区域资源: 你域名所在的 zone（如 bobvane.top）" ;;
      cf_token_step4) echo "  3. 复制生成的 Token（用完即弃，脚本不保存）" ;;
      cf_domain_prompt) echo "请输入你的域名（如 derp.bobvane.top）: " ;;
      cf_domain_empty) echo "域名不能为空" ;;
      cf_domain_invalid) echo "域名格式不正确（仅支持域名，不支持 IP）" ;;
      cf_token_prompt) echo "请输入 CF API Token: " ;;
      cf_token_empty) echo "Token 不能为空" ;;
      cf_zone_failed) echo "无法通过 CF API 获取 zone（Token 无效或无权限）" ;;
      cf_zone_check) echo "请检查：1) Token 是否有效 2) 是否有 SSL:Certificates:Edit 权限 3) 区域资源是否包含 ${1:-}" ;;
      cf_token_ok) echo "CF Token 验证通过（zone: ${1:-}）" ;;
      cf_issuing) echo "正在向 Cloudflare 申请 Origin CA 证书..." ;;
      cf_no_openssl) echo "未找到 openssl，无法生成本地 CSR（请安装 openssl）" ;;
      cf_key_failed) echo "私钥生成失败" ;;
      cf_csr_failed) echo "CSR 生成失败" ;;
      cf_csr_read_failed) echo "CSR 读取失败" ;;
      cf_issue_failed) echo "CF 证书签发失败" ;;
      cf_saved) echo "CF Origin CA 证书已保存到 ${1:-}" ;;
      cf_write_failed) echo "证书文件写入失败" ;;
      us_checking) echo "检测到当前 derp v${1:-}，检查最新版本..." ;;
      us_downloading) echo "下载: ${1:-}" ;;
      us_valid) echo "  → 版本 ${1:-}，有效" ;;
      us_no_version) echo "  → 下载成功但无法解析版本号，跳过" ;;
      us_syntax_bad) echo "  → 下载成功但语法错误，跳过" ;;
      us_dl_failed) echo "  → 下载失败" ;;
      us_all_failed) echo "所有源下载失败或无有效文件，请检查网络后重试" ;;
      us_newer_download_failed) echo "发现新版本 v${1:-}，但未能下载到（当前拿到最高 v${2:-}），请检查网络后重试" ;;
      us_found) echo "发现新版本 v${1:-}，正在更新..." ;;
      us_updated) echo "derp 已更新：v${1:-} → v${2:-}" ;;
      us_reload) echo "按回车重新加载菜单..." ;;
      us_reenter) echo "请退出后重新输入 derp 进入菜单（将显示新版本）" ;;
      us_uptodate) echo "当前已是最新版本 v${1:-}，无需更新" ;;
      need_root) echo "请以 root 权限运行（sudo 或 root 用户）" ;;
      env_synced) echo "已同步 ${1:-}/.env（含变量映射）" ;;
      *) echo "$key" ;;
    esac
  fi
}

# ------------------------------------------------------------
# 工具函数
# ------------------------------------------------------------

# 检查 root 权限
check_root() {
  if [ "$(id -u)" -ne 0 ]; then
    _error "$(msg need_root)"
    exit 1
  fi
}

# 生成随机区域 ID（首次后持久化到 tderp.env，避免每次菜单刷新导致 ACL 拷贝不稳定）
# 见 gen_region_id 调用处
gen_region_id() {
  local rid
  rid="$(env_get REGION_ID)"
  if [ -n "${rid}" ]; then
    echo "${rid}"
    return
  fi
  rid=$((900 + RANDOM % 100))
  env_set "REGION_ID" "${rid}"
  echo "${rid}"
}

# 读取 .env 文件中的变量
env_get() {
  local key="$1"
  local val=""
  if [ -f "${ENV_FILE}" ]; then
    val=$(grep -E "^${key}=" "${ENV_FILE}" 2>/dev/null | tail -1 | cut -d'=' -f2-)
  fi
  echo "$val"
}

# 写入 .env 文件
# 采用「删除旧行 + 追加新行」方式，避免 sed 替换时 val 含 / & 等特殊字符破坏正则
env_set() {
  local key="$1" val="$2"
  mkdir -p "${INSTALL_DIR}"
  if [ -f "${ENV_FILE}" ]; then
    # 删除所有同名 key 行（避免重复），再追加；用 grep -v 安全过滤
    # umask 077 保证临时文件创建即 600，不让 chmod 600 的加固在重写后失效
    ( umask 077; grep -vE "^${key}=" "${ENV_FILE}" > "${ENV_FILE}.tmp" 2>/dev/null || true )
    mv -f "${ENV_FILE}.tmp" "${ENV_FILE}"
  fi
  ( umask 077; echo "${key}=${val}" >> "${ENV_FILE}" )
  chmod 600 "${ENV_FILE}" 2>/dev/null || true
}

# 将 tderp.env 同步为 .env（docker compose 默认读取同目录 .env）
# 修复：compose 模板用 ${VAR} 插值时若读不到 tderp.env 会导致空变量
# 注意：tderp.env 和 compose 模板变量名不一致，需映射
sync_compose_env() {
  if [ -f "${ENV_FILE}" ]; then
    # 先直接复制
    sed 's/^export //' "${ENV_FILE}" > "${INSTALL_DIR}/.env"
    # 补充 compose 模板需要的变量名（tderp.env 里的命名可能不同）
    local cert_mode
    cert_mode="$(env_get CERT_MODE)"
    [ -n "${cert_mode}" ] && echo "DERP_CERT_MODE=${cert_mode}" >> "${INSTALL_DIR}/.env"
    local http_port
    http_port="$(env_get HTTP_PORT)"
    [ -n "${http_port}" ] && echo "DERP_HTTP_PORT=${http_port}" >> "${INSTALL_DIR}/.env"
    local verify_clients
    verify_clients="$(env_get VERIFY_CLIENTS)"
    [ -n "${verify_clients}" ] && echo "DERP_VERIFY_CLIENTS=${verify_clients}" >> "${INSTALL_DIR}/.env"
    _ok "$(msg env_synced "${INSTALL_DIR}")"
  fi
}

# 检测 Docker 是否安装
docker_installed() {
  command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1
}

# 检测 docker compose 插件（v2 语法）或 standalone
docker_compose_cmd() {
  if docker compose version >/dev/null 2>&1; then
    echo "docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    echo "docker-compose"
  else
    echo ""
  fi
}

# 检测指定端口是否被占用（精确匹配 sport/dport，避免子串误报）
port_in_use() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tuln "( sport = :${port} or dport = :${port} )" 2>/dev/null | grep -q ":${port} "
  elif command -v netstat >/dev/null 2>&1; then
    netstat -tuln 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"
  else
    return 1  # 无法检测，放行
  fi
}

# 检测 DNS 能否解析域名（B0）
dns_check() {
  local host="$1"
  # 提取 hostname（去掉协议前缀和端口）
  host="${host#*://}"
  host="${host%%/*}"
  host="${host%%:*}"
  # 如果是 IP 直接通过
  if echo "$host" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    return 0
  fi
  # 优先 getent ahosts（NXDOMAIN 会非零且无输出）；nslookup 对 NXDOMAIN 可能返回 0，
  # 所以有 getent/dig 时不用 nslookup，用 nslookup 时也必须校验 Address 输出。
  if command -v getent >/dev/null 2>&1; then
    getent ahosts "$host" >/dev/null 2>&1
  elif command -v dig >/dev/null 2>&1; then
    [ -n "$(dig +short A "$host" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)" ]
  elif command -v nslookup >/dev/null 2>&1; then
    nslookup "$host" 2>/dev/null | grep -qE '^Address: [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'
  else
    ping -c 1 -W 2 "$host" >/dev/null 2>&1
  fi
}

# 输入验证：域名
validate_domain() {
  local input="$1"
  [[ "$input" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)*$ ]]
}

# 输入验证：IPv4
validate_ip() {
  local input="$1"
  [[ "$input" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  local IFS='.' part
  for part in $input; do
    [ "$part" -ge 0 ] && [ "$part" -le 255 ] || return 1
  done
  return 0
}

# 输入验证：FQDN 域名（拒绝纯 IP / 单标签，用于 LE 与 CF）
validate_fqdn() {
  local input="$1"
  validate_domain "$input" || return 1
  validate_ip "$input" && return 1
  case "$input" in
    *.*) return 0 ;;
    *) return 1 ;;
  esac
}

# 输入验证：端口
validate_port() {
  local input="$1"
  [[ "$input" =~ ^[0-9]+$ ]] && [ "$input" -ge 1 ] && [ "$input" -le 65535 ]
}

# 获取公网 IP（并发探测多源，取首个有效结果，整体更快）
get_public_ip() {
  local ip="" tmpd i url
  tmpd="$(mktemp -d)"
  # 并发请求，每个写到独立临时文件（用序号命名，不依赖 md5sum）
  i=0
  for url in "https://api.ip.sb/ip" "https://ifconfig.me/ip" "https://ipinfo.io/ip"; do
    i=$((i + 1))
    ( curl -s --max-time 5 "$url" 2>/dev/null | tr -d ' \n' > "${tmpd}/${i}" ) &
  done
  wait
  # 按源顺序取首个有效 IP
  i=0
  for url in "https://api.ip.sb/ip" "https://ifconfig.me/ip" "https://ipinfo.io/ip"; do
    i=$((i + 1))
    ip="$(cat "${tmpd}/${i}" 2>/dev/null)"
    if validate_ip "$ip"; then
      rm -rf "${tmpd}"
      echo "$ip"
      return 0
    fi
  done
  rm -rf "${tmpd}"
  echo ""
  return 1
}

# 检查 tderp 是否已安装（存在环境文件）
is_installed() {
  # 有 tderp.env 才算已安装（/opt/tderp 目录可能因自举创建而存在）
  [ -f "${ENV_FILE}" ]
}

# 获取容器运行状态
container_status() {
  if ! docker_installed; then
    echo "no_docker"
  elif docker inspect -f '{{.State.Running}}' derper >/dev/null 2>&1; then
    local running
    running=$(docker inspect -f '{{.State.Running}}' derper 2>/dev/null)
    if [ "$running" = "true" ]; then
      echo "running"
    else
      echo "stopped"
    fi
  else
    echo "not_found"
  fi
}

# 等待容器就绪：优先检查 healthcheck 状态（新 compose 模板），
# 旧模板没有 healthcheck 时退回只看 State.Running。
wait_container_ready() {
  local tries="${1:-15}" i=0 status health
  while [ "$i" -lt "$tries" ]; do
    status="$(container_status)"
    if [ "$status" = "running" ]; then
      health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' derper 2>/dev/null || echo none)"
      case "${health}" in
        healthy|none) return 0 ;;
        unhealthy) return 1 ;;
      esac
    fi
    sleep 2
    i=$((i + 1))
  done
  return 1
}

# 证书剩余天数
cert_days_left() {
  local domain="$1"
  local certfile=""
  if [ -f "${CERTS_DIR}/${domain}.crt" ]; then
    certfile="${CERTS_DIR}/${domain}.crt"
  elif ls "${CERTS_DIR}"/*.crt >/dev/null 2>&1; then
    certfile=$(ls "${CERTS_DIR}"/*.crt 2>/dev/null | head -1)
  else
    echo ""
    return
  fi
  if command -v openssl >/dev/null 2>&1; then
    local enddate
    enddate=$(openssl x509 -in "$certfile" -noout -enddate 2>/dev/null | cut -d= -f2)
    if [ -n "$enddate" ]; then
      local end_epoch now_epoch
      end_epoch=$(date -d "$enddate" +%s 2>/dev/null || echo 0)
      now_epoch=$(date +%s)
      if [ "$end_epoch" -gt "$now_epoch" ] 2>/dev/null; then
        echo $(( (end_epoch - now_epoch) / 86400 ))
        return
      fi
    fi
  fi
  echo ""
}

# 证书模式友好名（中英双语，用于摘要/状态行展示）
# 入参: CERT_MODE CERT_CF(可选)
cert_mode_name() {
  local mode="${1:-manual}" cf="${2:-}"
  if [ "${mode}" = "letsencrypt" ]; then
    echo "$(t cert_le)"
  elif [ "${cf:-}" = "true" ]; then
    echo "$(t cert_cf)"
  else
    echo "$(t cert_self_name)"
  fi
}

# 判断证书是否由 Cloudflare 签发（Origin CA）
cert_is_cf() {
  local domain="$1"
  local certfile=""
  if [ -f "${CERTS_DIR}/${domain}.crt" ]; then
    certfile="${CERTS_DIR}/${domain}.crt"
  elif ls "${CERTS_DIR}"/*.crt >/dev/null 2>&1; then
    certfile=$(ls "${CERTS_DIR}"/*.crt 2>/dev/null | head -1)
  else
    return 1
  fi
  # 检查签发者是否含 Cloudflare
  if command -v openssl >/dev/null 2>&1; then
    local issuer
    issuer=$(openssl x509 -in "$certfile" -noout -issuer 2>/dev/null | grep -io "cloudflare" | head -1)
    [ -n "$issuer" ] && return 0
  fi
  return 1
}

ask_yes_no() {
  local prompt="$1" default="${2:-y}"
  local ans
  echo -n "${prompt} [Y/n] "
  read -r ans
  ans=$(echo "$ans" | tr '[:upper:]' '[:lower:]')
  if [ -z "$ans" ]; then ans="$default"; fi
  [ "$ans" = "y" ] || [ "$ans" = "yes" ]
}

# ---- 本机防火墙（与云厂商安全组是两处独立关口）----
# 探测系统内实际生效的防火墙，未启用或无法识别时返回空串。
# 只放行云安全组而 ufw 仍拒绝 3478/udp 时，derper 的 STUN 端口收不到包，
# 客户端 netcheck 测不出本区域延迟 → 该 DERP 永远不会被选为 home DERP。
local_firewall_detect() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    echo "ufw"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qi '^running'; then
    echo "firewalld"
  fi
}

# 生成手动放行命令（提示用，不做任何修改）
# 第 4 参数 http_port 可选：Let's Encrypt 证书模式需要 80/tcp
local_firewall_cmd() {
  local fw="$1" derp_port="$2" stun_port="$3" http_port="${4:-}"
  case "$fw" in
    ufw)
      if [ -n "${http_port}" ]; then
        echo "ufw allow ${derp_port}/tcp && ufw allow ${stun_port}/udp && ufw allow ${http_port}/tcp"
      else
        echo "ufw allow ${derp_port}/tcp && ufw allow ${stun_port}/udp"
      fi
      ;;
    firewalld)
      if [ -n "${http_port}" ]; then
        echo "firewall-cmd --permanent --add-port=${derp_port}/tcp && firewall-cmd --permanent --add-port=${stun_port}/udp && firewall-cmd --permanent --add-port=${http_port}/tcp && firewall-cmd --reload"
      else
        echo "firewall-cmd --permanent --add-port=${derp_port}/tcp && firewall-cmd --permanent --add-port=${stun_port}/udp && firewall-cmd --reload"
      fi
      ;;
  esac
}

# 自动放行 DERP(TCP)、STUN(UDP)，以及可选的 HTTP(TCP)
local_firewall_open() {
  local fw="$1" derp_port="$2" stun_port="$3" http_port="${4:-}"
  case "$fw" in
    ufw)
      ufw allow "${derp_port}/tcp" >/dev/null 2>&1 || return 1
      ufw allow "${stun_port}/udp" >/dev/null 2>&1 || return 1
      if [ -n "${http_port}" ]; then
        ufw allow "${http_port}/tcp" >/dev/null 2>&1 || return 1
      fi
      ;;
    firewalld)
      firewall-cmd --permanent --add-port="${derp_port}/tcp" >/dev/null 2>&1 || return 1
      firewall-cmd --permanent --add-port="${stun_port}/udp" >/dev/null 2>&1 || return 1
      if [ -n "${http_port}" ]; then
        firewall-cmd --permanent --add-port="${http_port}/tcp" >/dev/null 2>&1 || return 1
      fi
      firewall-cmd --reload >/dev/null 2>&1 || return 1
      ;;
    *)
      return 1
      ;;
  esac
}

# 语义化版本号比较：v1 > v2 返回 0，否则返回 1
# 支持多段数字（如 3.0.4、3.0.10），每段按数字比较
version_gt() {
  local v1="$1" v2="$2"
  local IFS=.
  local a b
  IFS=. read -ra a <<< "$v1"
  IFS=. read -ra b <<< "$v2"
  local i max=${#a[@]}
  [ ${#b[@]} -gt "$max" ] && max=${#b[@]}
  for ((i=0; i<max; i++)); do
    local na="${a[$i]:-0}" nb="${b[$i]:-0}"
    # 去除非数字前缀（如 "v3.0.4" → "3.0.4"）
    na="${na//[!0-9]/}"; nb="${nb//[!0-9]/}"
    na="${na:-0}"; nb="${nb:-0}"
    if [ "$na" -gt "$nb" ] 2>/dev/null; then return 0; fi
    if [ "$na" -lt "$nb" ] 2>/dev/null; then return 1; fi
  done
  return 1
}
# ============================================================
# 安装 Docker 引擎（G2: 区分国内外）
# ============================================================
install_docker_engine() {
  _info "$(msg docker_missing)"
  echo ""
  echo "----------------------------------------------"
  echo "$(msg docker_menu)"
  echo "----------------------------------------------"
  echo "$(msg docker_cn)"
  echo "$(msg docker_intl)"
  echo "$(msg docker_manual)"
  echo "----------------------------------------------"
  local choice
  while true; do
    read -r -p "$(msg docker_choice)" choice
    [ -z "$choice" ] && choice=2
    case "$choice" in
      1|2|3) break ;;
      *) _warn "$(msg invalid_123)" ;;
    esac
  done

  case "$choice" in
    1)
      _info "$(msg aliyun_install)"
      bash <(curl -sSL https://mirrors.aliyun.com/docker-ce/linux/install.sh) || {
        _error "$(msg aliyun_failed)"
        bash <(curl -sSL https://get.docker.com) || { _error "$(msg docker_failed)"; return 1; }
      }
      ;;
    2)
      _info "$(msg official_install)"
      curl -fsSL https://get.docker.com | bash || { _error "$(msg docker_failed)"; return 1; }
      ;;
    3)
      _warn "$(msg docker_skipped)"
      return 1
      ;;
  esac

  systemctl enable --now docker 2>/dev/null || true
  _info "$(msg docker_verify)"
  if docker_installed; then
    _ok "$(msg docker_installed)"
    if [ -z "$(docker_compose_cmd)" ]; then
      _warn "$(msg compose_missing)"
      apt-get update -qq && apt-get install -y -qq docker-compose-plugin 2>/dev/null || \
      DEBIAN_FRONTEND=noninteractive apt-get install -y docker-compose-v2 2>/dev/null || \
      (command -v dnf >/dev/null 2>&1 && dnf install -y docker-compose-plugin 2>/dev/null) || \
      (command -v yum >/dev/null 2>&1 && yum install -y docker-compose-plugin 2>/dev/null) || \
      _warn "$(msg compose_failed)"
    fi
    return 0
  else
    _error "$(msg docker_unusable)"
    return 1
  fi
}

# ============================================================
# 端口占用检测（B0b）
# ============================================================
step_port_check() {
  local dport="$1" sport="$2"
  _step 5 11 "$(t step_install_2 "${dport}" "${sport}")"
  local ok=true
  if port_in_use "${dport}"; then
    _error "$(msg port_tcp_busy "${dport}")"
    ok=false
  fi
  if port_in_use "${sport}"; then
    _error "$(msg port_udp_busy "${sport}")"
    ok=false
  fi
  if [ "$ok" = "false" ]; then
    echo ""
    echo "$(msg solution)"
    echo "$(msg port_solution1 "${dport}" "${sport}")"
    echo "$(msg port_solution2)"
    echo ""
    return 1
  fi
  _ok "$(msg ports_free)"
  return 0
}

# ============================================================
# 镜像加速地址选择（需求 10）— 仅中文模式
# ============================================================
step_mirror_select() {
  echo ""
  echo "----------------------------------------------"
  echo "$(msg mirror_menu)"
  echo "----------------------------------------------"
  echo "$(msg mirror_direct)"
  echo "$(msg mirror_recommended)"
  echo "$(msg mirror_backup)"
  echo "$(msg mirror_nju)"
  echo "$(msg mirror_proxy)"
  echo "$(msg mirror_custom)"
  echo "----------------------------------------------"
  local choice
  while true; do
    read -r -p "$(msg mirror_choice)" choice
    [ -z "$choice" ] && choice=2
    case "$choice" in
      1) MIRROR_PREFIX="ghcr.io"; break ;;
      2) MIRROR_PREFIX="ghcr.chenby.cn"; break ;;
      3) MIRROR_PREFIX="ghcr.milu.moe"; break ;;
      4) MIRROR_PREFIX="ghcr.nju.edu.cn"; break ;;
      5) MIRROR_PREFIX="ghcr.dockerproxy.com"; break ;;
      c|C)
        read -r -p "$(msg mirror_custom_prompt)" custom
        if [ -n "$custom" ]; then
          MIRROR_PREFIX="${custom}"
          break
        else
          _warn "$(msg input_empty)"
        fi
        ;;
      *) _warn "$(msg input_invalid)" ;;
    esac
  done
  _ok "$(msg mirror_prefix "${MIRROR_PREFIX}")"
  if ! dns_check "${MIRROR_PREFIX}"; then
    _warn "$(msg mirror_unresolved "${MIRROR_PREFIX}")"
  fi
}

# ============================================================
# Cloudflare Origin CA 证书获取
# 通过 CF API 签发 Origin CA 证书（最长 15 年）
# 需用户提供 CF API Token（权限: SSL and Certificates > Edit）
# ============================================================
fetch_cf_cert() {
  echo ""
  echo "----------------------------------------------"
  echo "$(msg cf_title)"
  echo "----------------------------------------------"
  echo "$(msg cf_desc1)"
  echo "$(msg cf_desc2)"
  echo ""
  echo "$(msg cf_token_title)"
  echo "$(msg cf_token_step1)"
  echo "$(msg cf_token_step2)"
  echo "$(msg cf_token_step3)"
  echo "$(msg cf_token_step4)"
  echo "----------------------------------------------"

  # 读取域名
  local cf_domain="${DERP_DOMAIN:-}"
  if [ -z "${cf_domain}" ]; then
    read -r -p "$(msg cf_domain_prompt)" cf_domain
  fi
  if [ -z "${cf_domain}" ]; then
    _error "$(msg cf_domain_empty)"
    return 1
  fi
  if ! validate_fqdn "${cf_domain}"; then
    _error "$(msg cf_domain_invalid)"
    return 1
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    _error "$(msg dep_missing python3)"
    return 1
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    _error "$(msg cf_no_openssl)"
    return 1
  fi
  DERP_DOMAIN="${cf_domain}"

  # 读取 CF API Token（显示为星号回显）
  local cf_token=""
  local ch=""
  local _t=""
  while [ -z "${cf_token}" ]; do
    printf "%s" "$(msg cf_token_prompt)"
    cf_token=""
    stty -echo 2>/dev/null || true
    trap 'stty echo 2>/dev/null || true; exit 130' INT TERM
    while IFS= read -r -n1 ch; do
      if [ "${ch}" = "" ] || [ "${ch}" = $'\n' ] || [ "${ch}" = $'\r' ]; then
        break
      fi
      cf_token="${cf_token}${ch}"
      printf "*"
    done
    stty echo 2>/dev/null || true
    trap - INT TERM
    printf "\n"
    [ -z "${cf_token}" ] && _warn "$(msg cf_token_empty)"
  done

  # 通过 API 获取 zone id（用于校验 token 有效性）
  # 逐级去掉左侧子域尝试匹配真实 zone（CF zones?name= 需要精确 zone 名），
  # 否则多级子域（a.derp.example.com）只去一层会查不到 zone。
  local zone_id="" zone_name="${cf_domain}"
  while [ -n "${zone_name}" ]; do
    zone_id="$(curl -sS --max-time 15 -H "Authorization: Bearer ${cf_token}" \
      "https://api.cloudflare.com/client/v4/zones?name=${zone_name}" 2>/dev/null \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('result',[{}])[0].get('id','') if d.get('success') else '')" 2>/dev/null || echo "")"
    if [ -n "${zone_id}" ]; then
      break
    fi
    case "${zone_name}" in
      *.*) zone_name="${zone_name#*.}" ;;
      *) zone_name="" ;;
    esac
  done
  if [ -z "${zone_id}" ]; then
    _error "$(msg cf_zone_failed)"
    _warn "$(msg cf_zone_check "${cf_domain}")"
    return 1
  fi
  _ok "$(msg cf_token_ok "${zone_name}")"

  # 签发 Origin CA 证书（15年）
    _info "$(msg cf_issuing)"
    mkdir -p "${CERTS_DIR}"

    # 生成本地私钥 + CSR（CF Origin CA 需要真实 CSR，不能传空串）
    local cf_key="${CERTS_DIR}/${cf_domain}.key"
    local cf_csr="${CERTS_DIR}/${cf_domain}.csr"
    local cf_csr_b64=""
    if ! command -v openssl >/dev/null 2>&1; then
      _error "$(msg cf_no_openssl)"
      return 1
    fi
    # 生成 2048 位 RSA 私钥
    openssl genrsa -out "${cf_key}" 2048 >/dev/null 2>&1 || { _error "$(msg cf_key_failed)"; return 1; }
    # 生成 CSR（带 SAN）
    openssl req -new -key "${cf_key}" -out "${cf_csr}" \
      -subj "/CN=${cf_domain}" \
      -addext "subjectAltName=DNS:${cf_domain}" >/dev/null 2>&1 || { _error "$(msg cf_csr_failed)"; return 1; }
    # CSR 转成单行 JSON 安全格式（把换行转义为 \n）
    cf_csr_b64="$(openssl req -in "${cf_csr}" -outform PEM 2>/dev/null | sed 's/$/\\n/' | tr -d '\n')"
    [ -z "${cf_csr_b64}" ] && { _error "$(msg cf_csr_read_failed)"; return 1; }

    local cert_resp
    cert_resp="$(curl -sS --max-time 30 -X POST \
      -H "Authorization: Bearer ${cf_token}" \
      -H "Content-Type: application/json" \
      --data "{\"hostnames\":[\"${cf_domain}\"],\"requested_validity\":5475,\"request_type\":\"origin-rsa\",\"csr\":\"${cf_csr_b64}\"}" \
      "https://api.cloudflare.com/client/v4/certificates" 2>/dev/null)"
  local success
  success="$(echo "${cert_resp}" | python3 -c "import sys,json; d=json.load(sys.stdin); print('true' if d.get('success') else 'false')" 2>/dev/null || echo "false")"
  if [ "${success}" != "true" ]; then
    _error "$(msg cf_issue_failed)"
    echo "${cert_resp}" | python3 -c "import sys,json; d=json.load(sys.stdin); [print('  -', e.get('message','')) for e in d.get('errors',[])]" 2>/dev/null
    return 1
  fi
  # 提取证书（私钥已生成本地）
  # 证书路径经环境变量传入 Python，绝不拼进 Python 源码（防注入/路径异常）。
  local cf_cert="${CERTS_DIR}/${cf_domain}.crt"
  if ! printf '%s' "${cert_resp}" | CF_CERT_PATH="${cf_cert}" python3 -c '
import os, sys, json
d = json.load(sys.stdin)
r = d["result"]
cert = r["certificate"]
with open(os.environ["CF_CERT_PATH"], "w") as f:
    f.write(cert + "\n")
print("expires:", r.get("expires_on", ""))
' ; then
    _error "$(msg cf_write_failed)"
    return 1
  fi
  if [ -s "${cf_cert}" ] && [ -f "${CERTS_DIR}/${cf_domain}.key" ]; then
    chmod 600 "${CERTS_DIR}/${cf_domain}.key"
    rm -f "${CERTS_DIR}/${cf_domain}.csr"   # 清理临时 CSR
    _ok "$(msg cf_saved "${cf_cert}")"
    return 0
  else
    _error "$(msg cf_write_failed)"
    return 1
  fi
}

# ============================================================
# 证书方案选择（需求 11）
# ============================================================
step_cert_select() {
  echo ""
  echo "----------------------------------------------"
  if [ "${LANG}" = "${LANG_EN}" ]; then
    # ===== 英文版：四种证书模式 =====
    echo " Certificate mode (choose one)"
    echo "----------------------------------------------"
    echo "  1. Let's Encrypt (domain) - default"
    echo "     - Domain must resolve to this server"
    echo "     - Auto renew, supports verify-clients"
    echo "     - ★ Requires port 80 (HTTP-01)"
    echo ""
    echo "  2. Self-signed (IP, no domain)"
    echo "     - No domain needed, use public IP"
    echo "     - 10-year self-signed cert, auto-generated"
    echo "     - Requires no port 80"
    echo "     - Client trusts via CertName fingerprint (sha256-raw)"
    echo ""
    echo "  3. Cloudflare Origin CA"
    echo "     - Domain hosted on Cloudflare"
    echo "     - No port 80, no ICP filing needed"
    echo "     - Client trusts via CertName fingerprint (sha256-raw)"
    echo ""
    echo "  4. Self-signed"
    echo "     - No domain, no port 80"
    echo "     - 10-year validity"
    echo "     - Client trusts via CertName fingerprint (sha256-raw)"
    echo "----------------------------------------------"
    local choice
    while true; do
      read -r -p "Select [1-4] (default 1): " choice
      [ -z "$choice" ] && choice=1
      case "$choice" in
        1|2|3|4) break ;;
        *) _warn "Invalid input, enter 1-4" ;;
      esac
    done
    case "$choice" in
      1)
        CERT_MODE="letsencrypt"; HTTP_PORT="80"; CERT_LE_DOMAIN="true"; CERT_IP_MODE=""
        _info "Selected Let's Encrypt (domain)"
        ;;
      2)
        CERT_MODE="manual"; HTTP_PORT="-1"; CERT_LE_DOMAIN=""; CERT_IP_MODE="true"
        _info "Selected Self-signed (IP)"
        ;;
      3)
        CERT_MODE="manual"; HTTP_PORT="-1"; CERT_LE_DOMAIN=""; CERT_IP_MODE=""; CERT_CF="true"
        _info "Selected Cloudflare Origin CA"
        ;;
      4)
        CERT_MODE="manual"; HTTP_PORT="-1"; CERT_LE_DOMAIN=""; CERT_IP_MODE=""
        _info "Selected Self-signed"
        ;;
    esac
  else
    # ===== 中文版：自签名 / CF 证书（LE 提示切英文）=====
    echo " 证书方式选择（二选一）"
    echo "----------------------------------------------"
    echo "  1. 自签名证书（默认）"
    echo "     - 无需域名、无需开放 80 端口"
    echo "     - 证书自动生成，有效期 10 年"
    echo "     - 客户端通过 CertName 指纹(sha256-raw)信任自签证书"
    echo ""
    echo "  2. Cloudflare Origin CA（推荐国内 VPS）"
    echo "     - 域名托管在 Cloudflare，无需 80 端口、无需备案"
    echo "     - 通过 CF API 自动签发，有效期 15 年，客户端通过 CertName 指纹信任"
    echo ""
    echo "  ⚠️ 如需 Let's Encrypt 域名/纯IP 证书，"
    echo "     请切换到英文模式安装（安装前按菜单 1 切换语言）"
    echo "----------------------------------------------"
    local choice
    while true; do
      read -r -p "请选择 [1-2] (默认 1): " choice
      [ -z "$choice" ] && choice=1
      case "$choice" in
        1|2) break ;;
        *) _warn "输入无效，请输入 1 或 2" ;;
      esac
    done
    case "$choice" in
      1)
        CERT_MODE="manual"; HTTP_PORT="-1"; CERT_LE_DOMAIN=""; CERT_IP_MODE=""; CERT_CF=""
        _info "已选自签名证书模式"
        ;;
      2)
        CERT_MODE="manual"; HTTP_PORT="-1"; CERT_LE_DOMAIN=""; CERT_IP_MODE=""; CERT_CF="true"
        _info "已选 Cloudflare Origin CA 模式"
        ;;
    esac
  fi

  echo ""
  echo "──────────────────────────────────────────────"
  if [ "${CERT_MODE}" = "letsencrypt" ] && [ "${CERT_LE_DOMAIN:-}" = "true" ]; then
    echo "$(msg cert_le_title)"
    echo "$(msg cert_le_1)"
    echo "$(msg cert_le_2)"
    echo "$(msg cert_le_3)"
    echo "$(msg cert_le_4)"
  elif [ "${CERT_IP_MODE:-}" = "true" ]; then
    echo "$(msg cert_ip_title)"
    echo "$(msg cert_ip_1)"
    echo "$(msg cert_ip_2)"
    echo "$(msg cert_ip_3)"
  elif [ "${CERT_CF:-}" = "true" ]; then
    echo "$(msg cert_cf_title)"
    echo "$(msg cert_cf_1)"
    echo "$(msg cert_cf_2)"
    echo "$(msg cert_cf_3)"
  else
    echo "$(msg cert_self_title)"
    echo "$(msg cert_self_1)"
    echo "$(msg cert_self_2)"
    echo "$(msg cert_self_3)"
  fi
  echo "──────────────────────────────────────────────"
  echo ""
  read -r -p "$(msg press_return_continue)"
}

# ============================================================
# verify-clients 防白嫖询问（G1）
# ============================================================
step_verify_clients() {
  VERIFY_CLIENTS="false"
  echo ""
  echo "----------------------------------------------"
  echo "$(msg verify_title)"
  echo "----------------------------------------------"
  echo "$(msg verify_desc1)"
  echo "$(msg verify_desc2)"
  echo "$(msg verify_desc3)"
  echo "----------------------------------------------"
  if ask_yes_no "$(msg verify_prompt)" "n"; then
    VERIFY_CLIENTS="true"
    _info "$(msg verify_enabled)"
    if ! command -v tailscale >/dev/null 2>&1; then
      _warn "$(msg tailscale_missing)"
      install_tailscale_client || {
        _warn "$(msg tailscale_install_failed)"
        VERIFY_CLIENTS="false"
      }
    fi
    if [ "${VERIFY_CLIENTS}" = "true" ]; then
      _info "$(msg tailscale_ready)"
    fi
  fi
}

# ============================================================
# 安装 tailscale 客户端（G1 辅助）
# ============================================================
install_tailscale_client() {
  _info "$(msg tailscale_installing)"
  if curl -fsSL https://tailscale.com/install.sh | bash; then
    _ok "$(msg tailscale_installed)"
    echo "$(msg tailscale_login_command)"
    echo "    tailscale up"
    echo "$(msg tailscale_login_hint)"
    return 0
  else
    _error "$(msg tailscale_install_failed)"
    return 1
  fi
}

# ============================================================
# 安装主流程（11 步）
# ============================================================
install_derp() {
  _info "$(msg install_start)"
  echo ""

  if is_installed; then
    _warn "$(msg already_installed)"
    if ! ask_yes_no "$(msg reinstall_prompt)" "n"; then
      _info "$(msg install_cancelled)"
      return 0
    fi
    _info "$(msg cleanup_old)"
    rm -rf "${INSTALL_DIR}"
  fi

  # ---------- B0: DNS 解析检测 ----------
  if ! command -v curl >/dev/null 2>&1; then
    _error "$(msg dep_missing curl)"
    return 1
  fi
  MIRROR_PREFIX="ghcr.io"   # 镜像前缀在拉取前选择（见 [7/11] 后）
  DERP_IMAGE="${MIRROR_PREFIX}/$(ghcr_derp_repo_path):latest"
  _step 1 11 "$(t step_install_1 "${MIRROR_PREFIX}")"
  if ! dns_check "${MIRROR_PREFIX}"; then
    _error "$(msg dns_failed "${MIRROR_PREFIX}")"
    echo "$(msg dns_retry)"
    return 1
  fi

  # ---------- B1: Docker 检测 ----------
  _step 2 11 "$(t step_install_3)"
  if ! command -v docker >/dev/null 2>&1; then
    _warn "$(msg no_docker)"
    if ! ask_yes_no "$(msg install_docker_prompt)" "y"; then
      _info "$(msg docker_retry)"
      return 1
    fi
    install_docker_engine || return 1
  else
    # docker 命令存在但 daemon 未运行：先尝试启动，不要误导用户重装 Docker
    if ! docker info >/dev/null 2>&1; then
      _warn "$(msg docker_daemon_down)"
      systemctl start docker 2>/dev/null || service docker start 2>/dev/null || true
      sleep 2
    fi
    if docker info >/dev/null 2>&1; then
      _ok "$(msg docker_installed)"
    else
      _error "$(msg docker_unusable)"
      return 1
    fi
  fi

  # ---------- B7: 证书方案（先选模式，决定后续只能输入域名还是 IP）----------
  _step 3 11 "$(t step_install_5)"
  if ! step_cert_select; then
    return 1
  fi

  # ---------- B3: 输入域名/IP ----------
  echo ""
  echo "----------------------------------------------"
  echo "$(msg derp_domain_title)"
  echo "----------------------------------------------"
  if [ "${CERT_IP_MODE:-}" = "true" ]; then
    _info "$(msg ip_mode)"
    PUBLIC_IP="$(get_public_ip)" || true
    if [ -n "${PUBLIC_IP}" ]; then
      _ok "$(msg detected_ip "${PUBLIC_IP}")"
      if ask_yes_no "$(msg use_detected_ip)" "y"; then
        DERP_DOMAIN="${PUBLIC_IP}"
      else
        while true; do
          read -r -p "$(msg manual_ip)" DERP_DOMAIN
          if validate_ip "${DERP_DOMAIN}"; then break; else _warn "$(msg invalid_ip)"; fi
        done
      fi
    else
      _warn "$(msg auto_ip_failed)"
      while true; do
        read -r -p "$(msg manual_ip)" DERP_DOMAIN
        if validate_ip "${DERP_DOMAIN}"; then break; else _warn "$(msg invalid_ip)"; fi
      done
    fi
  elif [ "${CERT_MODE}" = "letsencrypt" ] || [ "${CERT_CF:-}" = "true" ]; then
    # Let's Encrypt / Cloudflare Origin CA 只支持域名（纯 IP 无法签发）
    _info "$(msg domain_prompt)"
    _info "$(msg domain_example)"
    while true; do
      read -r -p "$(msg domain_ip_prompt)" DERP_DOMAIN
      if validate_fqdn "${DERP_DOMAIN}"; then
        break
      else
        _warn "$(msg invalid_domain_ip)"
      fi
    done
    PUBLIC_IP="$(get_public_ip)" || true
  else
    # 自签名：域名或公网 IP 均可
    _info "$(msg domain_prompt)"
    _info "$(msg domain_example)"
    _info "$(msg ip_example)"
    while true; do
      read -r -p "$(msg domain_ip_prompt)" DERP_DOMAIN
      if validate_domain "${DERP_DOMAIN}" || validate_ip "${DERP_DOMAIN}"; then
        break
      else
        _warn "$(msg invalid_domain_ip)"
      fi
    done
    if validate_domain "${DERP_DOMAIN}" && ! validate_ip "${DERP_DOMAIN}"; then
      PUBLIC_IP="$(get_public_ip)" || true
    fi
  fi
  # IP 模式下 IPv4 就是 DERP_DOMAIN 本身（覆盖自动探测值，避免手动输入时不一致）
  if validate_ip "${DERP_DOMAIN}"; then
    PUBLIC_IP="${DERP_DOMAIN}"
  fi
  _ok "$(msg derp_address "${DERP_DOMAIN}")"

  # CF Origin CA 证书签发（域名已在上面校验；失败则中止安装）
  if [ "${CERT_CF:-}" = "true" ]; then
    if ! fetch_cf_cert; then
      return 1
    fi
  fi

  # ---------- B5: DERP 端口 ----------
  echo ""
  echo "----------------------------------------------"
  echo "$(msg ports_title)"
  echo "----------------------------------------------"
  read -r -p "$(msg derp_port)" DERP_PORT
  DERP_PORT="${DERP_PORT:-12345}"
  while ! validate_port "${DERP_PORT}"; do
    _warn "$(msg invalid_port)"
    read -r -p "$(msg derp_port_retry)" DERP_PORT
    DERP_PORT="${DERP_PORT:-12345}"
  done

  # ---------- B6: STUN 端口 ----------
  read -r -p "$(msg stun_port)" STUN_PORT
  STUN_PORT="${STUN_PORT:-3478}"
  while ! validate_port "${STUN_PORT}"; do
    _warn "$(msg invalid_port)"
    read -r -p "$(msg stun_port_retry)" STUN_PORT
    STUN_PORT="${STUN_PORT:-3478}"
  done

  # ---------- 端口占用检测（B0b）----------
  _step 4 11 "$(t step_install_4)"
  if ! step_port_check "${DERP_PORT}" "${STUN_PORT}"; then
    return 1
  fi

  # ---------- G1: verify-clients ----------
  step_verify_clients

  # ---------- 端口放行指引 ----------
  echo ""
  echo "----------------------------------------------"
  echo "$(msg firewall_title)"
  echo "----------------------------------------------"
  echo "$(msg firewall_intro)"
  echo "$(msg firewall_derp "${DERP_PORT}")"
  echo "$(msg firewall_stun "${STUN_PORT}")"
  if [ "${HTTP_PORT}" = "80" ]; then
    echo "$(msg firewall_http)"
  fi

  # 云厂商安全组之外，系统内可能还有一层 ufw / firewalld。
  # 实测（v3.3.0 + 1Panel 的 ufw）：只放行安全组时 3478/udp 被本机 ufw 静默丢弃，
  # 客户端 netcheck 完全测不到本区域延迟 → 该 DERP 永远不会被选为 home DERP，
  # 中继静默绕行海外节点，而安装过程没有任何报错。
  local LOCAL_FW LOCAL_HTTP_PORT
  LOCAL_FW="$(local_firewall_detect)"
  if [ -n "${LOCAL_FW}" ]; then
    LOCAL_HTTP_PORT=""
    if [ "${HTTP_PORT}" = "80" ]; then
      LOCAL_HTTP_PORT="${HTTP_PORT}"
    fi
    echo "----------------------------------------------"
    echo "$(msg firewall_local_title "${LOCAL_FW}")"
    echo "$(msg firewall_local_warn)"
    echo "$(msg firewall_local_cmd "$(local_firewall_cmd "${LOCAL_FW}" "${DERP_PORT}" "${STUN_PORT}" "${LOCAL_HTTP_PORT}")")"
    if ask_yes_no "$(msg firewall_local_ask "${LOCAL_FW}")" "y"; then
      if local_firewall_open "${LOCAL_FW}" "${DERP_PORT}" "${STUN_PORT}" "${LOCAL_HTTP_PORT}"; then
        _ok "$(msg firewall_local_opened)"
      else
        _warn "$(msg firewall_local_open_failed)"
      fi
    fi
  fi

  echo "----------------------------------------------"
  read -r -p "$(msg firewall_confirm)"

  # ---------- B8: 生成 compose + 启动 ----------
  _step 6 11 "$(t step_install_6)"
  mkdir -p "${INSTALL_DIR}" "${CERTS_DIR}"
  # 收紧权限：data/certs 含私钥（chmod 700），INSTALL_DIR 仅 owner 可读写（chmod 700），
  # 下方的 env_set 写完 tderp.env 后再 chmod 600 它本身（可能含 CF token 标记等敏感信息）
  chmod 700 "${INSTALL_DIR}"
  chmod 700 "${CERTS_DIR}"
  _ok "$(msg dirs_created "${INSTALL_DIR}")"

  env_set "LANG" "${LANG}"
  env_set "DERP_IMAGE" "${DERP_IMAGE}"
  env_set "DERP_DOMAIN" "${DERP_DOMAIN}"
  env_set "DERP_PORT" "${DERP_PORT}"
  env_set "STUN_PORT" "${STUN_PORT}"
  env_set "CERT_MODE" "${CERT_MODE}"
  env_set "HTTP_PORT" "${HTTP_PORT}"
  env_set "CERT_CF" "${CERT_CF:-}"
  env_set "VERIFY_CLIENTS" "${VERIFY_CLIENTS}"
  env_set "PUBLIC_IP" "${PUBLIC_IP:-}"
  env_set "INSTALLED_VERSION" "${VERSION}"
  # tderp.env 收紧 600——可能含敏感标记（CERT_CF、CERT_MODE 等）。
  # 注意：CF API Token 不会写入此文件（仅局部变量，签完即丢），但保持 600 习惯性安全。
  chmod 600 "${ENV_FILE}" 2>/dev/null || true
  _ok "$(msg config_written "${ENV_FILE}")"

  # 下载 compose 模板
  _step 7 11 "$(t step_install_7)"
  local compose_ok=0
  for u in $(asset_urls docker-compose.yml); do
    if curl -fsSL --connect-timeout 5 --max-time 15 "${u}" -o "${COMPOSE_FILE}" 2>/dev/null && [ -s "${COMPOSE_FILE}" ]; then
      compose_ok=1
      break
    fi
  done
  if [ "${compose_ok}" != "1" ]; then
    _error "$(msg compose_download_failed)"
    _warn "$(msg rollback_cleanup)"
    rm -rf "${INSTALL_DIR}"
    return 1
  fi
  _ok "$(msg compose_downloaded)"

  # LE 模式之外不监听 80，移除宿主机 80 映射（避免与宿主机 80 服务冲突）
  if [ "${HTTP_PORT:-80}" != "80" ]; then
    sed -i '/- "80:80"/d' "${COMPOSE_FILE}"
    _info "$(msg compose_no_http_port)"
  fi

  # 如果开启了防白嫖，取消注释 tailscale socket 挂载
  if [ "${VERIFY_CLIENTS:-}" = "true" ]; then
    # 注意：只去掉 "# " 前缀，保留原有 6 空格缩进（与 ./data/certs 对齐）
    sed -i 's|^\(\s*\)# - /var/run/tailscale/tailscaled.sock|\1- /var/run/tailscale/tailscaled.sock|' "${COMPOSE_FILE}"
    _info "$(msg verify_socket)"
  fi

  # 镜像加速选择（无论中英文都弹出，中国用户必需）
  step_mirror_select
  DERP_IMAGE="${MIRROR_PREFIX}/$(ghcr_derp_repo_path):latest"
  env_set "DERP_IMAGE" "${DERP_IMAGE}"

  # 拉取镜像（B8）
  _step 8 11 "$(t step_install_8 "${DERP_IMAGE}")"
  if ! docker pull "${DERP_IMAGE}"; then
    _error "$(msg image_pull_failed)"
    echo "$(msg image_tip)"
    echo "$(msg image_tip1 "${DERP_IMAGE}")"
    echo "$(msg image_tip2)"
    echo "$(msg image_tip3)"
    _warn "$(msg rollback_cleanup)"
    rm -rf "${INSTALL_DIR}"
    return 1
  fi
  _ok "$(msg image_pulled)"

  # 启动容器（B9）
  _step 9 11 "$(t step_install_9)"
  local COMPOSE_CMD
  COMPOSE_CMD="$(docker_compose_cmd)"
  if [ -z "${COMPOSE_CMD}" ]; then
    _error "$(msg compose_missing_error)"
    return 1
  fi
  cd "${INSTALL_DIR}"
  sync_compose_env
  # 启动前预校验 compose YAML（避免启动失败后才回滚，v3.0.4 教训：缩进错误导致启动失败）
  if ! ${COMPOSE_CMD} config >/dev/null 2>&1; then
    _error "$(msg compose_config_failed)"
    echo "$(msg image_tip)"
    echo "$(msg compose_config_tip1 "${INSTALL_DIR}")"
    echo "$(msg compose_config_tip2 "${COMPOSE_CMD}")"
    echo "$(msg compose_config_tip3)"
    _warn "$(msg config_retained "${INSTALL_DIR}")"
    return 1
  fi
  if ! ${COMPOSE_CMD} up -d --remove-orphans; then
    _error "$(msg compose_start_failed)"
    _warn "$(msg compose_rollback "${INSTALL_DIR}")"
    ${COMPOSE_CMD} down 2>/dev/null || true
    echo "$(msg image_tip)"
    echo "$(msg compose_start_tip1)"
    echo "$(msg compose_start_tip2 "${INSTALL_DIR}")"
    echo "$(msg compose_config_tip3)"
    return 1
  fi

  # 等待容器启动
  _step 10 11 "$(t step_install_10)"
  if wait_container_ready 15; then
    _ok "$(msg container_running)"
  else
    local status
    status="$(container_status)"
    _warn "$(msg container_status "${status}")"
    ${COMPOSE_CMD} logs --tail 20 derper 2>/dev/null || true
  fi

  # ---------- 如果开启了 verify-clients，自动登录 tailscale ----------
  if [ "${VERIFY_CLIENTS}" = "true" ]; then
    echo ""
    echo "----------------------------------------------"
    echo "$(msg auth_title)"
    echo "----------------------------------------------"
    if command -v tailscale >/dev/null 2>&1; then
      _info "$(msg auth_run)"
      echo "$(msg auth_link)"
      echo ""
      tailscale up 2>&1 || true
      echo ""
    else
      _warn "$(msg tailscale_not_found)"
    fi
    echo ""
    read -r -p "$(msg logged_in_prompt)"
  fi

  # 注册 derp 命令
  _step 11 11 "$(t step_install_11)"
  # bash <(curl ...) 时 $0 是 pipe，cp 会失败，需 fallback 到 GitHub 下载
  if [ ! -f "${INSTALL_DIR}/install.sh" ]; then
      _info "$(msg register_script)"
      # 尝试国内加速，失败用官方 raw
      local u
      for u in $(script_urls install.sh); do
        curl -sSL --max-time 30 -o "${INSTALL_DIR}/install.sh" "${u}" 2>/dev/null \
          && [ -s "${INSTALL_DIR}/install.sh" ] && break
      done
      [ -s "${INSTALL_DIR}/install.sh" ] || _warn "$(msg register_failed "${INSTALL_DIR}")"
    fi
    chmod +x "${INSTALL_DIR}/install.sh" 2>/dev/null || true
    ln -sf "${INSTALL_DIR}/install.sh" "${BIN_LINK}" 2>/dev/null || true
    ln -sf "${INSTALL_DIR}/install.sh" "${LEGACY_BIN_LINK}" 2>/dev/null || true
    _ok "$(msg registered "${BIN_LINK}")"

    # 自动更新定时任务（可选，默认开启）
    if ask_yes_no "$(msg autoupdate_install_prompt)" "y"; then
      if autoupdate_install; then
        if [ -f "${AUTOUPDATE_CRON_FILE}" ]; then
          _ok "$(msg autoupdate_enabled_cron)"
        else
          _ok "$(msg autoupdate_enabled)"
        fi
      else
        _warn "$(msg autoupdate_enable_failed)"
      fi
    fi

    echo ""
    echo -e "  ${C_BOLD}${C_GREEN}╭──────────────────────────────────────────╮${C_RESET}"
    echo -e "  ${C_BOLD}${C_GREEN}│${C_RESET}  $(msg install_complete)${C_BOLD}${C_GREEN}  │${C_RESET}"
    echo -e "  ${C_BOLD}${C_GREEN}╰──────────────────────────────────────────╯${C_RESET}"
    echo ""
    echo "$(msg summary_derp "${DERP_DOMAIN}" "${DERP_PORT}")"
    echo "$(msg summary_stun "${STUN_PORT}")"
    echo "$(msg summary_cert "$(cert_mode_name "${CERT_MODE}" "${CERT_CF:-}")")"
    echo "$(msg summary_command)"
    echo ""
    echo "$(msg next_steps)"
    echo "$(msg next_acl)"
    echo "$(msg next_derpmap)"
    echo "$(msg next_restart)"
    echo ""
    read -r -p "$(msg press_return_continue)"
  }

# ============================================================
# 状态检测显示
# ============================================================
show_status_line() {
  local status status_text status_color
  status="$(container_status)"
  case "$status" in
    running) status_text="🟢 $(t status_running)"; status_color="${C_GREEN}" ;;
    stopped) status_text="🟡 $(t status_stopped)"; status_color="${C_YELLOW}" ;;
    *)       status_text="🔴 $(t status_unknown)"; status_color="${C_RED}" ;;
  esac

  local domain port
  domain="$(env_get DERP_DOMAIN)"
  port="$(env_get DERP_PORT)"

  if [ -n "$domain" ] && [ -n "$port" ]; then
    local cert_mode cert_cf
    cert_mode="$(env_get CERT_MODE)"
    cert_cf="$(env_get CERT_CF)"
    if [ "${cert_mode}" = "letsencrypt" ]; then
      echo -e "  $(t status_label): ${status_color}${status_text}${C_RESET}  |  $(t status_domain_ip): ${domain}:${port}  |  $(cert_mode_name "${cert_mode}" "${cert_cf}")"
    else
      local cert
      cert="$(cert_days_left "$domain")"
      if [ -n "$cert" ]; then
        if cert_is_cf "$domain"; then
          echo -e "  $(t status_label): ${status_color}${status_text}${C_RESET}  |  $(t status_domain_ip): ${domain}:${port}  |  $(cert_mode_name "${cert_mode}" "true")（$(t cert_days "$cert")）"
        else
          echo -e "  $(t status_label): ${status_color}${status_text}${C_RESET}  |  $(t status_domain_ip): ${domain}:${port}  |  $(cert_mode_name "${cert_mode}" "${cert_cf}")（$(t cert_days "$cert")）"
        fi
      else
        echo -e "  $(t status_label): ${status_color}${status_text}${C_RESET}  |  $(t status_domain_ip): ${domain}:${port}  |  $(cert_mode_name "${cert_mode}" "${cert_cf}")"
      fi
    fi
  else
    echo -e "  $(t status_label): ${status_color}${status_text}${C_RESET}  |  $(t status_not_installed)"
  fi
}

# ============================================================
# 主菜单
# ============================================================
show_menu() {
  clear 2>/dev/null || true
  echo ""
  echo -e "  ${C_BOLD}${C_BLUE}╭───────────────────────────────────────────╮${C_RESET}"
  echo -e "  ${C_BOLD}${C_BLUE}│${C_RESET}        $(t menu_title)              ${C_BOLD}${C_BLUE}│${C_RESET}"
  echo -e "  ${C_BOLD}${C_BLUE}│${C_RESET}             $(t menu_version)                   ${C_BOLD}${C_BLUE}│${C_RESET}"
  echo -e "  ${C_BOLD}${C_BLUE}╰───────────────────────────────────────────╯${C_RESET}"
  echo ""
  show_status_line
  echo ""
  echo -e "  ${C_DIM}─────────────────────────────────────────────${C_RESET}"
  echo ""
  echo -e "  ${C_BOLD}${C_CYAN}1.${C_RESET} $(t opt_lang | sed 's/^1. //')"
  echo -e "  ${C_BOLD}${C_CYAN}2.${C_RESET} $(t opt_install | sed 's/^2. //')"
  echo -e "  ${C_BOLD}${C_CYAN}3.${C_RESET} $(t opt_logs | sed 's/^3. //')"
  echo -e "  ${C_BOLD}${C_CYAN}4.${C_RESET} $(t opt_restart | sed 's/^4. //')"
  echo -e "  ${C_BOLD}${C_CYAN}5.${C_RESET} $(t opt_stop | sed 's/^5. //')"
  echo -e "  ${C_BOLD}${C_CYAN}6.${C_RESET} $(t opt_update | sed 's/^6. //')"
  echo -e "  ${C_BOLD}${C_CYAN}7.${C_RESET} $(t opt_acl | sed 's/^7. //')"
  echo -e "  ${C_BOLD}${C_CYAN}8.${C_RESET} $(t opt_uninstall | sed 's/^8. //')"
  echo -e "  ${C_BOLD}${C_CYAN}9.${C_RESET} $(t opt_bbr | sed 's/^9. //')"
  echo -e "  ${C_BOLD}${C_CYAN}d.${C_RESET} $(t opt_dns | sed 's/^d. //')"
  echo -e "  ${C_BOLD}${C_CYAN}u.${C_RESET} $(t opt_updatescript | sed 's/^u. //')"
  echo -e "  ${C_BOLD}${C_CYAN}a.${C_RESET} $(t opt_autoupdate | sed 's/^a. //')"
  echo -e "  ${C_BOLD}${C_CYAN}0.${C_RESET} $(t opt_exit | sed 's/^0. //')"
  echo ""
}

# ============================================================
# 菜单操作 1: 中英文切换（需求 02/10）
# ============================================================
menu_lang() {
  if [ "${LANG}" = "${LANG_ZH}" ]; then
    LANG="${LANG_EN}"
    _info "Language switched to English"
  else
    LANG="${LANG_ZH}"
    _info "已切换到中文"
  fi
  if is_installed; then
    env_set "LANG" "${LANG}"
  fi
  sleep 1
}

# ============================================================
# 菜单操作 2: 安装
# ============================================================
menu_install() {
  install_derp || true
}

# ============================================================
# 菜单操作 3: 查看实时日志（G6）
# ============================================================
menu_logs() {
  local status
  status="$(container_status)"
  if [ "$status" != "running" ]; then
    _warn "$(msg log_not_running)"
    read -r -p "$(msg press_return)"
    return 0
  fi
  echo ""
  echo "$(msg log_live_hint)"
  echo "------------------------------------------"
  cd "${INSTALL_DIR}" 2>/dev/null || true
  docker logs -f --tail 50 derper 2>&1 || true
  echo ""
  read -r -p "$(msg acl_return)"
}

# ============================================================
# 菜单操作 4: 重启服务（需求 13: 仅重启 derper 容器）
# ============================================================
menu_restart() {
  local status
  status="$(container_status)"
  local COMPOSE_CMD
  COMPOSE_CMD="$(docker_compose_cmd)"
  if [ "$status" = "no_docker" ] || { [ "$status" = "not_found" ] && ! is_installed; }; then
    _warn "$(msg restart_not_running)"
    read -r -p "$(msg press_return)"
    return 0
  fi
  cd "${INSTALL_DIR}" 2>/dev/null || true
  if [ "$status" = "running" ]; then
    _info "$(msg restart_doing)"
    if [ -n "${COMPOSE_CMD}" ]; then
      sync_compose_env
      ${COMPOSE_CMD} restart derper || true
    else
      docker restart derper || true
    fi
  else
    _info "$(msg start_doing)"
    if [ -n "${COMPOSE_CMD}" ]; then
      sync_compose_env
      ${COMPOSE_CMD} up -d --remove-orphans || true
    else
      docker start derper || true
    fi
  fi
  sleep 3
  if wait_container_ready 12; then
    if [ "$status" = "running" ]; then
      _ok "$(msg restart_ok)"
    else
      _ok "$(msg start_ok)"
    fi
  else
    if [ "$status" = "running" ]; then
      _error "$(msg restart_fail)"
    else
      _error "$(msg start_fail)"
    fi
  fi
  read -r -p "$(msg press_return)"
}

# ============================================================
# 菜单操作 5: 停止服务（需求 13）
# ============================================================
menu_stop() {
  local status
  status="$(container_status)"
  if [ "$status" != "running" ]; then
    _warn "$(msg stop_not_running)"
    read -r -p "$(msg press_return)"
    return 0
  fi
  if ask_yes_no "$(msg stop_confirm)" "n"; then
    cd "${INSTALL_DIR}" 2>/dev/null || true
    local COMPOSE_CMD
    COMPOSE_CMD="$(docker_compose_cmd)"
    if [ -n "${COMPOSE_CMD}" ]; then
      ${COMPOSE_CMD} stop derper
    else
      docker stop derper
    fi
    _ok "$(msg stop_ok)"
  else
    _info "$(msg cancelled)"
  fi
  read -r -p "$(msg press_return)"
}

# ============================================================
# 菜单操作 6: 更新 derper（G3）
# ============================================================
menu_update() {
  # 升级检测查的是【本 fork 自己的 ghcr 包】，而非 Tailscale 官方 channel。
  # fork 了就必须自己通过 build-derper-image 工作流生成包；包不存在时提示用户去生成。
  if ! command -v python3 >/dev/null 2>&1; then
    _error "$(msg dep_missing python3)"
    read -r -p "$(msg press_return)"
    return 1
  fi
  local repo tags latest current
  repo="$(ghcr_derp_repo)"
  _info "$(msg checking_own_package "${repo}")"

  tags="$(ghcr_pkg_tags)"
  if [ -z "${tags}" ]; then
    _error "$(msg pkg_not_found "${repo}")"
    echo "$(msg pkg_howto_generate)"
    read -r -p "$(msg press_return)"
    return 1
  fi

  # 取最高版本号 tag 用于比较。
  # 不能用字面量 'latest'：镜像 OCI label 是 v1.102.3 这类版本号，拿 'latest'
  # 去比永远不相等，"已是最新"分支就成了死代码（每次点菜单 6 都提示升级）。
  latest="$(printf '%s\n' "${tags}" | ghcr_latest_version_tag)"
  if [ -z "${latest}" ]; then
    _error "$(msg pkg_no_version_tag "${repo}")"
    read -r -p "$(msg press_return)"
    return 1
  fi
  _info "$(msg pkg_latest "${latest}")"

  # 读取当前运行容器镜像的版本标签（OCI label）
  local current_known=1
  current="$(docker inspect derper --format '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null || echo "")"
  if [ -z "${current}" ]; then
    current_known=0
    current="$(msg pkg_version_unknown)"
  fi
  _info "$(msg pkg_current "${current}")"

  # 版本比较：当前已是最新则无需升级
  # 容器只拉 :latest，故“已是最新”以“当前 running 镜像 label == latest 指向的版本”近似判断：
  # 简化策略——只要用户点了升级就拉 latest 重建；但先提示“已是最新”避免无谓拉取。
  if [ "${current_known}" = "1" ] && [ "${current}" = "${latest}" ]; then
    _ok "$(msg pkg_up_to_date "${current}")"
    read -r -p "$(msg press_return)"
    return 0
  fi

  if ! ask_yes_no "$(msg pkg_confirm_upgrade "${latest}")" "n"; then
    _info "$(msg cancelled)"
    read -r -p "$(msg press_return)"
    return 0
  fi

  # 拉新镜像（始终拉 :latest，即本 fork 最近一次构建的包）
  local image
  image="$(env_get DERP_IMAGE)"
  image="${image:-${DERP_IMAGE_DEFAULT}}"
  _info "$(msg pkg_pulling "${image}")"
  if ! docker pull "${image}"; then
    _error "$(msg pkg_pull_failed)"
    read -r -p "$(msg press_return)"
    return 1
  fi

  # 重建容器（不保留旧镜像）
  local COMPOSE_CMD
  COMPOSE_CMD="$(docker_compose_cmd)"
  if [ -z "${COMPOSE_CMD}" ]; then
    _error "$(msg compose_missing_error)"
    read -r -p "$(msg press_return)"
    return 1
  fi
  if ! cd "${INSTALL_DIR}"; then
    _error "$(msg compose_missing_error)"
    read -r -p "$(msg press_return)"
    return 1
  fi
  sync_compose_env
  if ! ${COMPOSE_CMD} up -d --force-recreate --remove-orphans; then
    _error "$(msg compose_start_failed)"
    read -r -p "$(msg press_return)"
    return 1
  fi

  sleep 3
  if wait_container_ready 12; then
    _ok "$(msg pkg_upgraded)"
  else
    _error "$(msg pkg_upgrade_failed)"
  fi
  read -r -p "$(msg press_return)"
}

# ============================================================
# 菜单操作 u: 更新 derp 管理脚本（需求）
# ============================================================
menu_update_script() {
  _info "$(msg us_checking "${VERSION}")"
  mkdir -p "${INSTALL_DIR}"
  # 清理上次中断残留的临时下载文件
  rm -f "${INSTALL_DIR}"/install.sh.tmp.* 2>/dev/null || true

  # 多源全部下载，取版本号最大的（D3: Bob 决策）
  local remote_latest=""
  remote_latest="$(jsdelivr_latest_script_version 2>/dev/null || true)"
  local candidates=()  # 格式: "版本号:文件路径"
  for url in $(script_urls install.sh "${remote_latest}"); do
    local tmpf="${INSTALL_DIR}/install.sh.tmp.${RANDOM}"
    _info "$(msg us_downloading "${url}")"
    if curl -fsSL --connect-timeout 5 --max-time 30 -o "${tmpf}" "${url}" 2>/dev/null && [ -s "${tmpf}" ]; then
      # 语法校验
      if bash -n "${tmpf}" 2>/dev/null; then
        local ver
        ver="$(grep '^VERSION=' "${tmpf}" | head -1 | cut -d'=' -f2 | tr -d '"')"
        if [ -n "${ver}" ]; then
          candidates+=("${ver}:${tmpf}")
          _info "$(msg us_valid "${ver}")"
        else
          _warn "$(msg us_no_version)"
          rm -f "${tmpf}"
        fi
      else
        _warn "$(msg us_syntax_bad)"
        rm -f "${tmpf}"
      fi
    else
      _warn "$(msg us_dl_failed)"
      rm -f "${tmpf}" 2>/dev/null || true
    fi
  done

  if [ ${#candidates[@]} -eq 0 ]; then
    if [ -n "${remote_latest}" ]; then
      _warn "$(msg us_newer_download_failed "${remote_latest}" "${VERSION}")"
    fi
    _error "$(msg us_all_failed)"
    read -r -p "$(msg press_return)"
    return 1
  fi

  # 取版本号最大的
  local best_ver="" best_file=""
  for entry in "${candidates[@]}"; do
    local ver="${entry%%:*}"
    local file="${entry#*:}"
    if [ -z "${best_ver}" ] || version_gt "${ver}" "${best_ver}"; then
      [ -n "${best_file}" ] && rm -f "${best_file}"
      best_ver="${ver}"
      best_file="${file}"
    else
      rm -f "${file}"
    fi
  done

  # 诊断：元数据里有更新版本但所有下载源都只拿到旧版本时给出明确提示
  if [ -n "${remote_latest}" ] && version_gt "${remote_latest}" "${best_ver}"; then
    _warn "$(msg us_newer_download_failed "${remote_latest}" "${best_ver}")"
  fi

  # 版本号门禁：只有大于当前版本才覆盖
  if version_gt "${best_ver}" "${VERSION}"; then
    _info "$(msg us_found "${best_ver}")"
    mv -f "${best_file}" "${INSTALL_DIR}/install.sh"
    chmod +x "${INSTALL_DIR}/install.sh"
    ln -sf "${INSTALL_DIR}/install.sh" "${BIN_LINK}"
    ln -sf "${INSTALL_DIR}/install.sh" "${LEGACY_BIN_LINK}"
    env_set "INSTALLED_VERSION" "${best_ver}"
    _ok "$(msg us_updated "${VERSION}" "${best_ver}")"
    read -r -p "$(msg us_reload)"
    if [ -x "${BIN_LINK}" ]; then
      exec bash "${BIN_LINK}"
    fi
    _warn "$(msg us_reenter)"
  else
    _ok "$(msg us_uptodate "${VERSION}")"
    rm -f "${best_file}"
    read -r -p "$(msg press_return)"
  fi
}

# ============================================================
# 自动更新：定时检查 derper 镜像包并在后台升级（每天 05:00 服务器本地时间）
# ============================================================
autoupdate_is_enabled() {
  if [ -f "${AUTOUPDATE_TIMER_FILE}" ] && command -v systemctl >/dev/null 2>&1 \
    && systemctl is-enabled "${AUTOUPDATE_TIMER_NAME}" >/dev/null 2>&1; then
    return 0
  fi
  [ -f "${AUTOUPDATE_CRON_FILE}" ]
}

autoupdate_install() {
  mkdir -p "${INSTALL_DIR}" 2>/dev/null || true
  if [ ! -x "${INSTALL_DIR}/install.sh" ]; then
    return 1
  fi
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    cat > "${AUTOUPDATE_SERVICE_FILE}" << EOF
[Unit]
Description=derp DERP image auto-update
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${INSTALL_DIR}/install.sh autoupdate-run
EOF
    cat > "${AUTOUPDATE_TIMER_FILE}" << EOF
[Unit]
Description=Daily check for derper image updates

[Timer]
OnCalendar=*-*-* 05:00:00
RandomizedDelaySec=15m
Persistent=true
Unit=derp-autoupdate.service

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    if systemctl enable --now "${AUTOUPDATE_TIMER_NAME}" >/dev/null 2>&1; then
      rm -f "${AUTOUPDATE_CRON_FILE}" 2>/dev/null || true
      return 0
    fi
    return 1
  elif [ -d /etc/cron.d ]; then
    cat > "${AUTOUPDATE_CRON_FILE}" << EOF
# derp auto-update (daily 05:00 server local time)
0 5 * * * root ${INSTALL_DIR}/install.sh autoupdate-run >> ${AUTOUPDATE_LOG} 2>&1
EOF
    chmod 644 "${AUTOUPDATE_CRON_FILE}" 2>/dev/null || true
    return 0
  fi
  return 1
}

autoupdate_uninstall() {
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now "${AUTOUPDATE_TIMER_NAME}" >/dev/null 2>&1 || true
  fi
  rm -f "${AUTOUPDATE_TIMER_FILE}" "${AUTOUPDATE_SERVICE_FILE}" 2>/dev/null || true
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  rm -f "${AUTOUPDATE_CRON_FILE}" 2>/dev/null || true
  return 0
}

# 非交互：检查 ghcr 镜像包最新版本号，比当前容器 OCI label 新则拉取重建；
# 重建后等待健康检查，失败则用旧镜像 ID 回滚。输出写入 AUTOUPDATE_LOG。
auto_update_derper() {
  mkdir -p "${INSTALL_DIR}" 2>/dev/null || true
  {
    echo "=== $(msg au_start "$(date '+%Y-%m-%d %H:%M:%S %Z')") ==="
    if ! is_installed; then
      echo "$(msg au_not_installed)"
      return 0
    fi
    if ! command -v docker >/dev/null 2>&1; then
      echo "$(msg au_missing_dep docker)"
      return 0
    fi
    if [ "$(container_status)" != "running" ]; then
      echo "$(msg au_not_running)"
      return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
      echo "$(msg au_missing_dep python3)"
      return 0
    fi
    local repo tags latest current image compose prev_id
    repo="$(ghcr_derp_repo)"
    tags="$(ghcr_pkg_tags)"
    if [ -z "${tags}" ]; then
      echo "$(msg au_pkg_empty "${repo}")"
      return 0
    fi
    latest="$(printf '%s\n' "${tags}" | ghcr_latest_version_tag)"
    if [ -z "${latest}" ]; then
      echo "$(msg au_no_version_tag)"
      return 0
    fi
    current="$(docker inspect derper --format '{{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null || echo "")"
    if [ -z "${current}" ]; then
      echo "$(msg au_current_unknown)"
      return 0
    fi
    if ! version_gt "${latest}" "${current}"; then
      echo "$(msg au_up_to_date "${current}")"
      return 0
    fi
    image="$(env_get DERP_IMAGE)"
    image="${image:-${DERP_IMAGE_DEFAULT}}"
    compose="$(docker_compose_cmd)"
    if [ -z "${compose}" ]; then
      echo "$(msg au_compose_missing)"
      return 1
    fi
    echo "$(msg au_new_version "${current}" "${latest}" "${image}")"
    prev_id="$(docker inspect -f '{{.Image}}' derper 2>/dev/null || true)"
    if ! docker pull "${image}" >/dev/null 2>&1; then
      echo "$(msg au_pull_failed)"
      return 1
    fi
    if ! cd "${INSTALL_DIR}"; then
      echo "$(msg au_compose_missing)"
      return 1
    fi
    sync_compose_env >/dev/null 2>&1 || true
    if ${compose} up -d --force-recreate --remove-orphans >/dev/null 2>&1 && wait_container_ready 20; then
      echo "$(msg au_upgraded "${latest}")"
      return 0
    fi
    echo "$(msg au_upgrade_failed)"
    if [ -n "${prev_id}" ]; then
      docker tag "${prev_id}" "${image}" >/dev/null 2>&1 || true
      ${compose} up -d --force-recreate --remove-orphans >/dev/null 2>&1 || true
      if wait_container_ready 10; then
        echo "$(msg au_rolled_back)"
      else
        echo "$(msg au_rollback_failed)"
      fi
    else
      echo "$(msg au_rollback_failed)"
    fi
    return 1
  } >> "${AUTOUPDATE_LOG}" 2>&1
}

menu_autoupdate() {
  while true; do
    echo ""
    echo "=============================================="
    echo "$(msg autoupdate_title)"
    echo "=============================================="
    echo "$(msg autoupdate_desc)"
    if autoupdate_is_enabled; then
      _ok "$(msg autoupdate_status_on)"
    else
      _warn "$(msg autoupdate_status_off)"
    fi
    if [ -f "${AUTOUPDATE_LOG}" ]; then
      echo "$(msg autoupdate_last_runs)"
      tail -n 6 "${AUTOUPDATE_LOG}" 2>/dev/null | sed 's/^/    /'
    fi
    echo "----------------------------------------------"
    echo "$(msg autoupdate_opt_enable)"
    echo "$(msg autoupdate_opt_disable)"
    echo "$(msg autoupdate_opt_run)"
    echo "$(msg autoupdate_opt_back)"
    echo "----------------------------------------------"
    local choice
    read -r -p "$(msg autoupdate_choice)" choice || return 0
    case "$choice" in
      1)
        if autoupdate_install; then
          if [ -f "${AUTOUPDATE_CRON_FILE}" ]; then
            _ok "$(msg autoupdate_enabled_cron)"
          else
            _ok "$(msg autoupdate_enabled)"
          fi
        else
          _error "$(msg autoupdate_enable_failed)"
        fi
        read -r -p "$(msg press_return)"
        ;;
      2)
        autoupdate_uninstall
        _ok "$(msg autoupdate_disabled)"
        read -r -p "$(msg press_return)"
        ;;
      3)
        _info "$(msg autoupdate_running)"
        auto_update_derper || true
        echo "$(msg autoupdate_log_header)"
        tail -n 10 "${AUTOUPDATE_LOG}" 2>/dev/null || true
        read -r -p "$(msg press_return)"
        ;;
      0|"")
        return 0
        ;;
      *)
        _warn "$(msg input_invalid)"
        ;;
    esac
  done
}

# ============================================================
# 菜单操作 7: 显示 ACL 配置（G8）
# ============================================================
menu_acl() {
  local domain port region_id public_ip stun_port
  domain="$(env_get DERP_DOMAIN)"
  port="$(env_get DERP_PORT)"
  public_ip="$(env_get PUBLIC_IP)"
  stun_port="$(env_get STUN_PORT)"
  stun_port="${stun_port:-3478}"

  if [ -z "$domain" ]; then
    _warn "$(msg acl_not_installed)"
    read -r -p "$(msg press_return)"
    return 0
  fi

  # 只有已安装（env 里有 DERP_DOMAIN）才生成/持久化 REGION_ID，
  # 避免未安装时查看 ACL 创建 tderp.env 导致 is_installed 误判。
  region_id="$(gen_region_id)"

  # 证书模式决定 derpMap 节点如何被客户端信任
  # 注意：InsecureForTests 是 Tailscale 测试专用标志（官方明确"用户不应设置"），
  # 自签证书/CF Origin CA（私有 CA）的正确做法是把证书 SHA256 指纹写入
  # CertName: "sha256-raw:<fp>"，客户端据此指纹信任该证书（官方推荐机制）。
  local cert_mode cert_cf cert_fp cert_field secure_line
  cert_mode="$(env_get CERT_MODE)"
  cert_cf="$(env_get CERT_CF)"
  cert_field=""
  if [ "${cert_mode}" != "letsencrypt" ]; then
    local certfile="${INSTALL_DIR}/data/certs/${domain}.crt"
    if [ -f "${certfile}" ]; then
      cert_fp="$(openssl x509 -in "${certfile}" -noout -fingerprint -sha256 2>/dev/null \
        | sed 's/^[^=]*=//; s/://g' | tr 'A-F' 'a-f')" || cert_fp=""
      if [ -n "${cert_fp}" ]; then
        cert_field="            \"CertName\": \"sha256-raw:${cert_fp}\""
        if [ "${cert_cf:-}" = "true" ]; then
          secure_line="$(msg acl_secure_cf)"
        else
          secure_line="$(msg acl_secure_self)"
        fi
      else
        secure_line="$(msg acl_secure_nofp)"
      fi
    else
      secure_line="$(msg acl_secure_pending)"
    fi
  else
    secure_line="$(msg acl_secure_le)"
  fi

  echo ""
   echo "═══════════════════════════════════════════════"
   echo "  $(msg acl_title)"
   echo "═══════════════════════════════════════════════"
   echo "  $(msg acl_copy_1)"
   echo "  $(msg acl_copy_2)"
   echo ""
   echo '{'
   echo '  "derpMap": {'
   echo '    "OmitDefaultRegions": false,'
   echo '    "Regions": {'
   echo "      \"${region_id}\": {"
   echo "        \"RegionID\":   ${region_id},"
   echo '        "RegionCode": "CN",'
   echo '        "RegionName": "DERP-CN",'
   echo '        "Nodes": ['
   echo '          {'
   echo '            "Name": "tderp1",'
   echo "            \"RegionID\": ${region_id},"
   echo "            \"HostName\": \"${domain}\","
   if [ -n "${public_ip}" ]; then
     echo "            \"IPv4\":     \"${public_ip}\","
   fi
   echo "            \"DERPPort\": ${port},"
   if [ -n "${cert_field}" ]; then
     echo "            \"STUNPort\": ${stun_port},"
     echo "${cert_field}"
   else
     echo "            \"STUNPort\": ${stun_port}"
   fi
   echo '          }'
   echo '        ]'
   echo '      }'
   echo '    }'
   echo '  },'
   echo ''
   echo '  "acls": ['
   echo '    {'
   echo '      "action": "accept",'
   echo '      "src":    ["*"],'
   echo '      "dst":    ["*:*"]'
   echo '    }'
   echo '  ],'
   echo ''
   echo '  "ssh": []'
   echo '}'
   echo ""
   echo "  ${secure_line}"
   echo "  $(msg acl_note_omit)"
   echo "═══════════════════════════════════════════════"
   echo ""
   read -r -p "$(msg acl_return)"
 }

# ============================================================
# 菜单操作 8: 完全卸载（需求 13: 干净清除）
# ============================================================
menu_uninstall() {
  echo ""
  echo "----------------------------------------------"
  echo "$(msg uninstall_title)"
  echo "$(msg uninstall_item1)"
  echo "$(msg uninstall_item2)"
  echo "$(msg uninstall_item3)"
  echo "$(msg uninstall_item4)"
  echo "$(msg uninstall_item_autoupdate)"
  echo "----------------------------------------------"
  if ! ask_yes_no "$(msg prompt_confirm_uninstall)" "n"; then
    _info "$(msg info_cancelled)"
    return 0
  fi
  _info "$(msg info_stop_container)"
  cd "${INSTALL_DIR}" 2>/dev/null || true
  local COMPOSE_CMD
  COMPOSE_CMD="$(docker_compose_cmd)"
  if [ -n "${COMPOSE_CMD}" ]; then
    ${COMPOSE_CMD} down --remove-orphans 2>/dev/null || true
  else
    docker stop derper 2>/dev/null || true
    docker rm derper 2>/dev/null || true
  fi

  _info "$(msg info_remove_image)"
  local image
  image="$(env_get DERP_IMAGE)"
  image="${image:-${DERP_IMAGE_DEFAULT}}"
  docker rmi "${image}" 2>/dev/null || true

  _info "$(msg info_remove_dirs)"
  autoupdate_uninstall >/dev/null 2>&1 || true
  rm -rf "${INSTALL_DIR}"
  rm -f "${BIN_LINK}" "${LEGACY_BIN_LINK}"

  # 清理 tailscale 登录状态（如果需要）
  if command -v tailscale >/dev/null 2>&1; then
    _info "$(msg info_cleanup_tailscale)"
    tailscale logout 2>/dev/null || true
    _ok "$(msg ok_tailscale_logged_out)"
  fi

  _ok "$(msg ok_uninstall_done)"
  read -r -p "$(msg prompt_return)"
}

# ============================================================

# ============================================================
# 菜单操作 d: DNS 修复（阿里云VPS）
# ============================================================
menu_dns() {
  _info "$(msg dns_checking)"
  echo ""

  local dns_ok=0
  if dns_check github.com; then
    _ok "$(msg dns_ok)"
    dns_ok=1
  else
    _warn "$(msg dns_failed "github.com")"
  fi

  echo ""
  if [ "${dns_ok}" = "1" ]; then
    _ok "$(msg dns_healthy)"
    echo "$(msg current_dns)"
    cat /etc/resolv.conf 2>/dev/null | grep -v "^#" | grep -v "^$" | sed 's/^/    /'
    read -r -p "$(msg press_return)"
    return 0
  fi

  echo "----------------------------------------------"
  echo "$(msg dns_title)"
  echo "----------------------------------------------"
  echo "$(msg aliyun_dns_issue)"
  echo ""
  echo "$(msg fix_method)"
  echo "   - $(msg aliyun_dns)"
  echo "   - $(msg google_dns)"
  echo "----------------------------------------------"
  echo "  1. $(msg fix_auto)"
  echo "  2. $(msg fix_manual)"
  echo "  3. $(msg fix_skip)"
  echo "  4. $(msg fix_restore)"
  echo "----------------------------------------------"
  local dns_choice
  while true; do
    read -r -p "$(msg fix_choice)" dns_choice
    [ -z "$dns_choice" ] && dns_choice=1
    case "$dns_choice" in
      1|2|3|4) break ;;
      *) _warn "$(msg input_invalid)" ;;
    esac
  done

  if [ "$dns_choice" = "1" ]; then
    _info "$(msg fixing_dns)"
    # 首次修复前备份原 resolv.conf 与 systemd-resolved 状态，供选项 4 恢复
    if [ ! -f "${DNS_BACKUP}" ] && [ -f /etc/resolv.conf ]; then
      cp -a /etc/resolv.conf "${DNS_BACKUP}" 2>/dev/null || true
      {
        systemctl is-active systemd-resolved 2>/dev/null || true
        systemctl is-enabled systemd-resolved 2>/dev/null || true
      } > "${DNS_STATE}" 2>/dev/null || true
    fi
    if systemctl is-active systemd-resolved >/dev/null 2>&1; then
      systemctl stop systemd-resolved 2>/dev/null || true
      systemctl disable systemd-resolved 2>/dev/null || true
    fi
    chattr -i /etc/resolv.conf 2>/dev/null || true
    cat > /etc/resolv.conf << 'EOF'
nameserver 223.5.5.5
nameserver 8.8.8.8
EOF
    chattr +i /etc/resolv.conf 2>/dev/null || true
    echo ""
    if dns_check github.com; then
      _ok "$(msg dns_fixed)"
      echo "$(msg current_dns)"
      cat /etc/resolv.conf 2>/dev/null | grep -v "^#" | grep -v "^$" | sed 's/^/    /'
    else
      _warn "$(msg dns_unfixed)"
    fi
  elif [ "$dns_choice" = "2" ]; then
    _info "$(msg fix_manual_steps)"
    echo "  systemctl stop systemd-resolved"
    echo "  systemctl disable systemd-resolved"
    echo "  rm -f /etc/resolv.conf"
    echo "  echo 'nameserver 223.5.5.5' > /etc/resolv.conf"
    echo "  echo 'nameserver 8.8.8.8' >> /etc/resolv.conf"
    echo "  chattr +i /etc/resolv.conf"
  elif [ "$dns_choice" = "4" ]; then
    if [ ! -f "${DNS_BACKUP}" ]; then
      _warn "$(msg fix_no_backup)"
    else
      chattr -i /etc/resolv.conf 2>/dev/null || true
      if cp -a "${DNS_BACKUP}" /etc/resolv.conf; then
        _ok "$(msg fix_restored)"
        if [ -f "${DNS_STATE}" ]; then
          local was_active was_enabled
          was_active="$(sed -n '1p' "${DNS_STATE}" 2>/dev/null || true)"
          was_enabled="$(sed -n '2p' "${DNS_STATE}" 2>/dev/null || true)"
          if [ "${was_active}" = "active" ] || [ "${was_enabled}" = "enabled" ]; then
            systemctl enable --now systemd-resolved 2>/dev/null || true
          fi
        fi
        echo "$(msg current_dns)"
        cat /etc/resolv.conf 2>/dev/null | grep -v "^#" | grep -v "^$" | sed 's/^/    /'
      else
        _warn "$(msg fix_restore_failed)"
      fi
    fi
  else
    _info "$(msg fix_skip_msg)"
  fi
  read -r -p "$(msg press_return)"
}

# ============================================================
# 菜单操作 9: 配置 BBR 加速
# ============================================================
menu_bbr() {
  _info "$(msg bbr_checking)"
  echo ""

  _info "$(msg kernel_version "$(uname -r)")"

  # 检查当前拥塞控制算法
  local current_cc
  if [ -f /proc/sys/net/ipv4/tcp_congestion_control ]; then
    current_cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control)
    echo "$(msg current_algorithm "${current_cc}")"
  fi

  # 如果已开启 BBR，直接显示状态
  if [ "${current_cc}" = "bbr" ]; then
    _ok "$(msg bbr_already)"
    _info "$(msg disable_bbr_hint)"
    echo "  sed -i '/net.core.default_qdisc/d; /net.ipv4.tcp_congestion_control/d' /etc/sysctl.d/99-bbr.conf"
    echo "  sysctl -p /etc/sysctl.d/99-bbr.conf"
    echo "  sysctl -w net.ipv4.tcp_congestion_control=cubic"
    read -r -p "$(msg press_return)"
    return 0
  fi

  # 检测：可用算法列表 / 尝试加载 BBR 模块 / 内核版本
  local bbr_available=0
  local avail_list
  avail_list="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)"
  if echo "${avail_list}" | grep -qi "bbr"; then
    bbr_available=1
    _ok "$(msg available_algorithms "${avail_list}")"
  elif modprobe tcp_bbr 2>/dev/null; then
    bbr_available=1
    _ok "$(msg module_load "tcp_bbr")"
  else
    echo "$(msg module_unavailable "tcp_bbr")"
  fi

  # 检查内核版本（4.9+ 都支持 BBR）
  local kver
  kver="$(uname -r | cut -d'.' -f1-2)"
  if [ "$(printf '%s\n' "4.9" "${kver}" | sort -V | head -1)" = "4.9" ]; then
    _ok "$(msg kernel_ok "$(uname -r)")"
  fi

  echo ""
  if [ "${bbr_available}" = "1" ]; then
    _ok "$(msg bbr_supported)"
    if ask_yes_no "$(msg enable_bbr_prompt)" "y"; then
      _info "$(msg enabling_bbr)"
      local sysctl_conf="/etc/sysctl.d/99-bbr.conf"
      mkdir -p /etc/sysctl.d
      cat > "${sysctl_conf}" << EOF
# BBR TCP congestion control
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
      sysctl -p "${sysctl_conf}" >/dev/null 2>&1 || true
      sleep 1
      local new_cc
      new_cc="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || true)"
      if [ "${new_cc}" = "bbr" ]; then
        _ok "$(msg bbr_enabled "${new_cc}")"
      else
        _warn "$(msg bbr_failed "${new_cc}")"
      fi
    else
      _info "$(msg bbr_skipped)"
    fi
    read -r -p "$(msg press_return)"
    return 0
  fi

  _warn "$(msg bbr_not_supported)"
  echo ""
  echo "----------------------------------------------"
  echo "$(msg kernel_unsupported)"
  echo "----------------------------------------------"
  echo "$(msg install_kernel)"
  echo "$(msg skip_kernel)"
  echo "----------------------------------------------"
  local kernel_choice
  while true; do
    read -r -p "$(msg kernel_source_choice)" kernel_choice
    [ -z "$kernel_choice" ] && kernel_choice=1
    case "$kernel_choice" in
      1|2) break ;;
      *) _warn "$(msg input_invalid)" ;;
    esac
  done

  if [ "$kernel_choice" = "2" ]; then
    _info "$(msg kernel_skipped_msg)"
    read -r -p "$(msg press_return)"
    return 0
  fi

  echo ""
  echo "----------------------------------------------"
  echo "$(msg kernel_source)"
  echo "----------------------------------------------"
  echo "$(msg kernel_source_cn)"
  echo "$(msg kernel_source_intl)"
  echo "$(msg kernel_source_manual)"
  echo "----------------------------------------------"
  local mirror_choice
  while true; do
    read -r -p "$(msg kernel_source_choice)" mirror_choice
    [ -z "$mirror_choice" ] && mirror_choice=1
    case "$mirror_choice" in
      1|2|3) break ;;
      *) _warn "$(msg input_invalid)" ;;
    esac
  done
  if [ "$mirror_choice" = "3" ]; then
    _info "$(msg kernel_skipped_msg)"
    read -r -p "$(msg press_return)"
    return 0
  fi

  local install_ok=0
  if [ -f /etc/os-release ]; then
    . /etc/os-release
    case "${ID}" in
      ubuntu|debian)
        _info "$(msg debian_installing)"
        if [ "$mirror_choice" = "1" ]; then
          _info "$(msg debian_mirror)"
        fi
        apt-get update -qq || true
        if apt-get install -y -qq linux-image-amd64 2>/dev/null || \
           apt-get install -y -qq linux-image-generic 2>/dev/null; then
          install_ok=1
        else
          _warn "$(msg debian_failed)"
        fi
        ;;
      centos|rhel|fedora|almalinux|rocky)
        _info "$(msg rhel_installing)"
        local rel ver rpm_url gpg_url
        rel="${VERSION_ID%%.*}"
        case "${rel}" in
          7|8|9) ver="${rel}" ;;
          *) ver="" ;;
        esac
        if [ -z "${ver}" ]; then
          _warn "$(msg unknown_system "${ID} ${VERSION_ID}")"
        else
          if [ "$mirror_choice" = "1" ]; then
            _info "$(msg rhel_mirror)"
            gpg_url="https://mirrors.aliyun.com/elrepo/RPM-GPG-KEY-elrepo.org"
            rpm_url="https://mirrors.aliyun.com/elrepo/elrepo-release/${ver}.el${ver}.elrepo.noarch.rpm"
          else
            gpg_url="https://www.elrepo.org/RPM-GPG-KEY-elrepo.org"
            rpm_url="https://www.elrepo.org/elrepo-release-${ver}.el${ver}.elrepo.noarch.rpm"
          fi
          rpm --import "${gpg_url}" 2>/dev/null || true
          if rpm -Uvh "${rpm_url}" 2>/dev/null && yum install -y kernel-ml 2>/dev/null; then
            install_ok=1
          else
            _warn "$(msg rhel_failed)"
          fi
        fi
        ;;
      *)
        _warn "$(msg unknown_system "${ID}")"
        ;;
    esac
  else
    _warn "$(msg unknown_system "unknown")"
  fi

  if [ "${install_ok}" = "1" ]; then
    _info "$(msg kernel_done)"
    echo "$(msg reboot_hint)"
  fi
  read -r -p "$(msg press_return)"
}

# 主入口
# ============================================================
main() {
  check_root

  # 确保 derp 命令可用——bash <(curl ...) 一次就注册
  # 不管是否已安装，只要 derp 链接不存在就尝试创建
  if [ ! -L "${BIN_LINK}" ]; then
    mkdir -p "${INSTALL_DIR}" 2>/dev/null || true
    local disk_ver=""
    if [ -s "${INSTALL_DIR}/install.sh" ]; then
      disk_ver="$(grep '^VERSION=' "${INSTALL_DIR}/install.sh" | head -1 | cut -d'=' -f2 | tr -d '"')"
    fi
    # 本地已有同版本或更高版本脚本时不重复下载；升级时才尝试拉最新
    if [ ! -s "${INSTALL_DIR}/install.sh" ] || version_gt "${VERSION}" "${disk_ver:-0}"; then
      echo "$(msg first_run_download)"
      # 多源全部下载，取版本号最大的（与 menu_update_script 一致）
      local best_ver="${disk_ver}"
      for url in $(script_urls install.sh); do
        local tmpf="${INSTALL_DIR}/install.sh.tmp.${RANDOM}"
        echo "$(msg first_run_trying "${url}")"
        if curl -sSL --connect-timeout 5 --max-time 20 -o "${tmpf}" "${url}" 2>/dev/null && [ -s "${tmpf}" ] && bash -n "${tmpf}" 2>/dev/null; then
          local ver
          ver="$(grep '^VERSION=' "${tmpf}" | head -1 | cut -d'=' -f2 | tr -d '"')"
          if [ -n "${ver}" ] && { [ -z "${best_ver}" ] || version_gt "${ver}" "${best_ver}"; }; then
            mv -f "${tmpf}" "${INSTALL_DIR}/install.sh"
            best_ver="${ver}"
          else
            rm -f "${tmpf}"
          fi
        else
          rm -f "${tmpf}" 2>/dev/null || true
        fi
      done
    fi
    if [ -s "${INSTALL_DIR}/install.sh" ]; then
      chmod +x "${INSTALL_DIR}/install.sh"
      ln -sf "${INSTALL_DIR}/install.sh" "${BIN_LINK}"
      ln -sf "${INSTALL_DIR}/install.sh" "${LEGACY_BIN_LINK}"
      echo "$(msg first_run_registered)"
    else
      echo "$(msg first_run_failed)"
    fi
  fi

  # 读取已安装的语言设置
  if is_installed; then
    local saved_lang
    saved_lang="$(env_get LANG)"
    if [ -n "${saved_lang}" ]; then
      LANG="${saved_lang}"
    fi
  fi

  # 命令行参数快速操作（兼容 v1 风格）
  case "${1:-}" in
    status) show_status_line; exit 0 ;;
    logs)   menu_logs; exit 0 ;;
    restart) menu_restart; exit 0 ;;
    stop)   menu_stop; exit 0 ;;
    update) menu_update; exit 0 ;;
    acl)    menu_acl; exit 0 ;;
    bbr)    menu_bbr; exit 0 ;;
    dns)    menu_dns; exit 0 ;;
    uninstall) menu_uninstall; exit 0 ;;
    updatescript) menu_update_script; exit 0 ;;
    autoupdate) menu_autoupdate; exit 0 ;;
    autoupdate-run) auto_update_derper; exit $? ;;
    help|-h|--help)
      echo "$(msg help_usage)"
      echo "$(msg help_none)"
      echo "$(msg help_status)"
      echo "$(msg help_logs)"
      echo "$(msg help_restart)"
      echo "$(msg help_stop)"
      echo "$(msg help_update)"
      echo "$(msg help_acl)"
      echo "$(msg help_bbr)"
      echo "$(msg help_dns)"
      echo "$(msg help_updatescript)"
      echo "$(msg help_autoupdate)"
      echo "$(msg help_uninstall)"
      exit 0
      ;;
  esac

  # 交互菜单循环
  while true; do
    show_menu
    local choice
    read -r -p "$(t prompt_choice)" choice
    case "$choice" in
      1) menu_lang ;;
      2) menu_install ;;
      3) menu_logs ;;
      4) menu_restart ;;
      5) menu_stop ;;
      6) menu_update ;;
      7) menu_acl ;;
      8) menu_uninstall ;;
      9) menu_bbr ;;
      d|D) menu_dns ;;
      u|U) menu_update_script ;;
      a|A) menu_autoupdate ;;
      0|q|Q) echo ""; echo "$(t bye)"; exit 0 ;;
      *) _warn "$(t invalid_option)" ; sleep 1 ;;
    esac
  done
}

# 启动（被 source 时不执行主流程，便于测试）
if [ "${BASH_SOURCE[0]}" = "$0" ] || [ -z "${BASH_SOURCE[0]}" ]; then
  main "$@"
fi
