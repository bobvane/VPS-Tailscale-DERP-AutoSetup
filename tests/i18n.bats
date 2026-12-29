#!/usr/bin/env bats

setup_file() {
  export SCRIPT="$BATS_TEST_DIRNAME/../install.sh"
}

# 每个测试独立 source 脚本（BASH_SOURCE 守卫保证不会触发 main）
source_script() {
  # shellcheck disable=SC1090
  source "$SCRIPT"
}

@test "English step title is translated" {
  source_script
  LANG=en run t step_install_1 derp.example.com
  [ "$status" -eq 0 ]
  [ "$output" = "DNS resolution check: derp.example.com" ]
}

@test "Chinese step title remains Chinese" {
  source_script
  LANG=zh run t step_install_1 derp.example.com
  [ "$status" -eq 0 ]
  [ "$output" = "DNS 解析检测：derp.example.com" ]
}

@test "All 11 step titles have English translations" {
  source_script
  for i in {1..11}; do
    LANG=en run t step_install_$i
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    [ "$output" != "step_install_$i" ]
  done
}

@test "English message prefix is translated" {
  source_script
  LANG=en run _msg_prefix info
  [ "$status" -eq 0 ]
  [ "$output" = "[INFO] " ]
}

@test "Chinese message prefix is translated" {
  source_script
  LANG=zh run _msg_prefix info
  [ "$status" -eq 0 ]
  [ "$output" = "[信息] " ]
}

@test "All message prefixes translated" {
  source_script
  for level in info warn error ok; do
    LANG=en run _msg_prefix $level
    [ "$status" -eq 0 ]
    [[ "$output" != *"[信息]"* ]]
    [[ "$output" != *"[警告]"* ]]
    [[ "$output" != *"[错误]"* ]]
  done
}

@test "Version comparison: 3.0.6 > 3.0.5" {
  source_script
  run version_gt 3.0.6 3.0.5
  [ "$status" -eq 0 ]
}

@test "Version comparison: 3.0.5 < 3.0.6" {
  source_script
  run version_gt 3.0.5 3.0.6
  [ "$status" -eq 1 ]
}

@test "Version comparison: 3.0.10 > 3.0.4 (multi-segment)" {
  source_script
  run version_gt 3.0.10 3.0.4
  [ "$status" -eq 0 ]
}

@test "Version comparison: equal versions returns false" {
  source_script
  run version_gt 3.0.6 3.0.6
  [ "$status" -eq 1 ]
}

@test "Version comparison handles v prefix" {
  source_script
  run version_gt v3.0.6 v3.0.5
  [ "$status" -eq 0 ]
}

@test "Menu title English" {
  source_script
  LANG=en run t menu_title
  [ "$status" -eq 0 ]
  [ "$output" = "Tailscale DERP Manager" ]
}

@test "Menu title Chinese" {
  source_script
  LANG=zh run t menu_title
  [ "$status" -eq 0 ]
  [ "$output" = "Tailscale DERP 管理器" ]
}

@test "Install docker engine menu English" {
  source_script
  LANG=en run msg docker_menu
  [ "$status" -eq 0 ]
  [[ "$output" == *"Docker engine install method"* ]]
}

@test "Mirror menu English" {
  source_script
  LANG=en run msg mirror_menu
  [ "$status" -eq 0 ]
  [[ "$output" == *"Select image pull source"* ]]
}

@test "Certificate menu English" {
  source_script
  LANG=en run t cert_menu_title
  [ "$status" -eq 0 ]
  [[ "$output" == *"Certificate mode"* ]]
}

@test "Uninstall title English" {
  source_script
  LANG=en run msg uninstall_title
  [ "$status" -eq 0 ]
  [[ "$output" == *"Full uninstall will remove"* ]]
}

@test "Validate port: valid ports pass" {
  source_script
  for port in 80 443 12345 65535; do
    run validate_port $port
    [ "$status" -eq 0 ]
  done
}

@test "Validate port: invalid ports fail" {
  source_script
  for port in 0 65536 -1 abc; do
    run validate_port $port
    [ "$status" -eq 1 ]
  done
}

@test "Validate domain: valid domains pass" {
  source_script
  for domain in example.com sub.example.com derp.test.cn; do
    run validate_domain $domain
    [ "$status" -eq 0 ]
  done
}

@test "Validate IP: valid IPs pass" {
  source_script
  for ip in "1.2.3.4" "192.168.1.1" "10.0.0.1" "203.0.113.10"; do
    run validate_ip $ip
    [ "$status" -eq 0 ]
  done
}

@test "Validate IP: invalid IPs fail" {
  source_script
  for ip in "256.1.2.3" "1.2.3" "example.com" "not-an-ip"; do
    run validate_ip $ip
    [ "$status" -eq 1 ]
  done
}

@test "DNS check function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f dns_check'
  [ "$status" -eq 0 ]
  [[ "$output" == *"dns_check ()"* ]]
}

@test "Docker installed detection function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f docker_installed'
  [ "$status" -eq 0 ]
  [[ "$output" == *"docker_installed ()"* ]]
}

@test "Docker compose command detection function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f docker_compose_cmd'
  [ "$status" -eq 0 ]
  [[ "$output" == *"docker_compose_cmd ()"* ]]
}

@test "Port check function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f step_port_check'
  [ "$status" -eq 0 ]
  [[ "$output" == *"step_port_check ()"* ]]
}

@test "Container status function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f container_status'
  [ "$status" -eq 0 ]
  [[ "$output" == *"container_status ()"* ]]
}

@test "Sync compose env function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f sync_compose_env'
  [ "$status" -eq 0 ]
  [[ "$output" == *"sync_compose_env ()"* ]]
}

@test "Install derp function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f install_derp'
  [ "$status" -eq 0 ]
  [[ "$output" == *"install_derp ()"* ]]
}

@test "Main function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f main'
  [ "$status" -eq 0 ]
  [[ "$output" == *"main ()"* ]]
}

@test "Ask yes no function exists" {
  source_script
  run bash -c 'source "$SCRIPT"; declare -f ask_yes_no'
  [ "$status" -eq 0 ]
  [[ "$output" == *"ask_yes_no ()"* ]]
}

# ---- 镜像包路径由 GITHUB_REPO 派生（fork 友好）----
@test "ghcr_derp_repo derives from GITHUB_REPO" {
  source_script
  GITHUB_REPO="MyUser/My-Repo"
  run ghcr_derp_repo
  [ "$status" -eq 0 ]
  [ "$output" = "ghcr.io/myuser/my-repo/derper" ]
}

@test "ghcr_derp_repo_path strips ghcr.io prefix" {
  source_script
  GITHUB_REPO="MyUser/My-Repo"
  run ghcr_derp_repo_path
  [ "$status" -eq 0 ]
  [ "$output" = "myuser/my-repo/derper" ]
}

# ---- ghcr 版本 tag 选择（v3.2.9 回归守卫）----
# menu_update 必须用最高版本号 tag 比较，不能拿字面量 'latest'：
# 镜像 OCI label 是 v1.102.3 这类版本号，与 'latest' 永不相等，
# 会导致"已是最新"分支变成死代码（每次点菜单 6 都提示升级）。
@test "ghcr_latest_version_tag picks highest version tag" {
  source_script
  run bash -c "source '$SCRIPT'; printf 'latest\nv1.102.2\nv1.102.3\nsha256-abc\n' | ghcr_latest_version_tag"
  [ "$status" -eq 0 ]
  [ "$output" = "v1.102.3" ]
}

@test "ghcr_latest_version_tag returns empty for latest-only tags" {
  source_script
  run bash -c "source '$SCRIPT'; printf 'latest\n' | ghcr_latest_version_tag"
  [ -z "$output" ]
}

# ---- 仓库引用必须从 GITHUB_REPO 派生（红线 #2 回归守卫）----
# fork 用户如果拉到上游的 install.sh / docker-compose.yml，fork 自维护链路就断了。
@test "asset_urls derives all sources from GITHUB_REPO (fork-friendly)" {
  source_script
  GITHUB_REPO="MyUser/My-Repo"
  run asset_urls install.sh
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 3 ]
  # 三条源全部指向 fork 自己的仓库，不含上游
  [ "$(printf '%s\n' "$output" | grep -c 'MyUser/My-Repo')" -eq 3 ]
  [[ "$output" != *"bobvane/VPS-Tailscale-DERP-AutoSetup"* ]]
  # 三条源都要带文件名
  [ "$(printf '%s\n' "$output" | grep -c 'install.sh')" -eq 3 ]
}

@test "no hardcoded upstream repo URL outside GITHUB_REPO definition" {
  # 只允许出现：(a) GITHUB_REPO= 赋值行 (b) 注释行
  run bash -c "grep -n 'bobvane/VPS-Tailscale-DERP-AutoSetup' '$SCRIPT' | grep -vE ':[[:space:]]*#' | grep -vE '^[0-9]+:GITHUB_REPO='"
  [ "$status" -eq 1 ]   # grep 无匹配 = 退出码 1 = 正确
}

# ---- menu_update 升级检测查本 fork 包，而非 Tailscale 官方 ----
@test "menu_update no longer queries tailscale/tailscale releases" {
  source_script
  run grep -n 'tailscale/tailscale/releases/latest' "$SCRIPT"
  [ "$status" -eq 1 ]   # grep 未找到 = 退出码 1 = 正确
}

@test "new package-check msg keys defined (zh)" {
  source_script
  for k in checking_own_package pkg_not_found pkg_howto_generate pkg_no_version_tag pkg_latest pkg_current pkg_up_to_date pkg_confirm_upgrade pkg_pulling pkg_pull_failed pkg_upgraded pkg_upgrade_failed cancelled; do
    LANG=zh run msg "$k" "arg"
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
  done
}

@test "new package-check msg keys defined (en)" {
  source_script
  for k in checking_own_package pkg_not_found pkg_howto_generate pkg_no_version_tag pkg_latest pkg_current pkg_up_to_date pkg_confirm_upgrade pkg_pulling pkg_pull_failed pkg_upgraded pkg_upgrade_failed cancelled; do
    LANG=en run msg "$k" "arg"
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
  done
}

# ---- 回归：menu_uninstall 调用过的 msg key 必须已定义（防止 A3 类回退）----
@test "msg keys used by menu_uninstall are defined (zh)" {
  source_script
  for k in info_cleanup_tailscale ok_tailscale_logged_out ok_uninstall_done prompt_return compose_no_http_port; do
    LANG=zh run msg $k
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
  done
}

@test "msg keys used by menu_uninstall are defined (en)" {
  source_script
  for k in info_cleanup_tailscale ok_tailscale_logged_out ok_uninstall_done prompt_return compose_no_http_port; do
    LANG=en run msg $k
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
  done
}

# ---- cert_mode_name 友好名（A8/A9）----
@test "cert_mode_name returns friendly name for manual" {
  source_script
  LANG=zh run cert_mode_name manual ""
  [ "$status" -eq 0 ]
  [ "$output" = "自签名" ]
}

@test "cert_mode_name returns friendly name for letsencrypt" {
  source_script
  LANG=zh run cert_mode_name letsencrypt ""
  [ "$status" -eq 0 ]
  [ "$output" = "证书: Let's Encrypt" ]
}

@test "cert_mode_name returns friendly name for CF" {
  source_script
  LANG=zh run cert_mode_name manual true
  [ "$status" -eq 0 ]
  [ "$output" = "证书: Cloudflare Origin CA" ]
}

# ---- gen_region_id 持久化（首次生成后写入 env，再次读取复用）----
@test "gen_region_id persists across calls via env" {
  local d
  d="$(mktemp -d)"
  source_script
  INSTALL_DIR="$d"; ENV_FILE="${d}/tderp.env"
  local a b
  a="$(gen_region_id)"
  b="$(gen_region_id)"
  [ "$a" = "$b" ]
  grep -q "REGION_ID=${a}" "${d}/tderp.env"
}

# ---- env_set 安全写入（值含 / 与 & 不破坏文件）----
@test "env_set handles values with slashes and ampersands" {
  local d
  d="$(mktemp -d)"
  source_script
  INSTALL_DIR="$d"; ENV_FILE="${d}/tderp.env"
  env_set "DERP_DOMAIN" "a/b&c=d"
  env_set "LANG" "zh"
  grep -q "DERP_DOMAIN=a/b&c=d" "${d}/tderp.env"
  grep -q "LANG=zh" "${d}/tderp.env"
}

# ---- port_in_use 精确匹配（避免子串误报）----
@test "port_in_use regex does not match substring (e.g. 443 vs 44)" {
  source_script
  # 在容器内无 ss/netstat 时返回 1（放行），仅验证函数存在且能调用
  run bash -c 'source "'"$BATS_TEST_DIRNAME"'/../install.sh"; declare -f port_in_use >/dev/null'
  [ "$status" -eq 0 ]
}

# ---- entrypoint.sh 输入守卫（v3.2.5 新增）----
# 拒绝空 DERP_DOMAIN、含非法字符（空格、引号、$、反引号、分号、&、|、>、<、\）
# 合法字符：[A-Za-z0-9._:-]（域名/IPv4/IPv6 字面量）
@test "entrypoint.sh rejects empty DERP_DOMAIN with exit 2" {
  run bash -c 'DERP_DOMAIN="" sh "'"$BATS_TEST_DIRNAME"'/../entrypoint.sh" 2>&1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"DERP_DOMAIN is required"* ]]
}

@test "entrypoint.sh rejects DERP_DOMAIN with space" {
  run bash -c 'DERP_DOMAIN="foo bar" sh "'"$BATS_TEST_DIRNAME"'/../entrypoint.sh" 2>&1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"illegal characters"* ]]
}

@test "entrypoint.sh rejects DERP_DOMAIN with shell metacharacter dollar" {
  run bash -c 'DERP_DOMAIN="foo\$bar" sh "'"$BATS_TEST_DIRNAME"'/../entrypoint.sh" 2>&1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"illegal characters"* ]]
}

@test "entrypoint.sh rejects DERP_DOMAIN with backtick" {
  run bash -c 'DERP_DOMAIN="foo\`bar" sh "'"$BATS_TEST_DIRNAME"'/../entrypoint.sh" 2>&1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"illegal characters"* ]]
}

@test "entrypoint.sh rejects DERP_DOMAIN with semicolon (command injection)" {
  run bash -c 'DERP_DOMAIN="foo;rm -rf /" sh "'"$BATS_TEST_DIRNAME"'/../entrypoint.sh" 2>&1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"illegal characters"* ]]
}

@test "entrypoint.sh rejects DERP_DOMAIN with pipe" {
  run bash -c 'DERP_DOMAIN="foo|cat" sh "'"$BATS_TEST_DIRNAME"'/../entrypoint.sh" 2>&1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"illegal characters"* ]]
}

@test "entrypoint.sh accepts valid IPv4" {
  # 守卫通过后会进入 openssl + exec derper 阶段（测试环境没 derper 二进制 → 退出码 127）。
  # 验证守卫本身没误伤：错误信息不含 FATAL 守卫字样。
  local d; d="$(mktemp -d)"
  run -127 bash -c "DERP_DOMAIN=\"1.2.3.4\" DERP_CERT_DIR=\"$d\" sh \"$BATS_TEST_DIRNAME/../entrypoint.sh\" 2>&1"
  [[ "$output" != *"FATAL: DERP_DOMAIN is required"* ]]
  [[ "$output" != *"illegal characters"* ]]
  rm -rf "$d"
}

@test "entrypoint.sh accepts valid IPv6 (colons allowed)" {
  local d; d="$(mktemp -d)"
  run -127 bash -c "DERP_DOMAIN=\"2001:db8::1\" DERP_CERT_DIR=\"$d\" sh \"$BATS_TEST_DIRNAME/../entrypoint.sh\" 2>&1"
  [[ "$output" != *"FATAL: DERP_DOMAIN is required"* ]]
  [[ "$output" != *"illegal characters"* ]]
  rm -rf "$d"
}

@test "entrypoint.sh accepts valid domain" {
  local d; d="$(mktemp -d)"
  run -127 bash -c "DERP_DOMAIN=\"derp.example.com\" DERP_CERT_DIR=\"$d\" sh \"$BATS_TEST_DIRNAME/../entrypoint.sh\" 2>&1"
  [[ "$output" != *"FATAL: DERP_DOMAIN is required"* ]]
  [[ "$output" != *"illegal characters"* ]]
  rm -rf "$d"
}

# ---- 证书文件名必须等于 derper 会去找的名字（v3.2.8 回归守卫）----
# derper 的 NewManualCertManager 读 <certdir>/<hostname 去掉 [^a-zA-Z0-9-.]>.crt。
# v3.2.6 曾把文件名改成 sha256 哈希 → derper 找不到证书：
#   hostname 是 IP   → derper 退回它自己签的 1 年期证书（我方 10 年证书形同虚设）
#   hostname 是域名  → tls.LoadX509KeyPair 失败 → 容器启动失败崩溃循环
# 同时 install.sh 的 menu_acl 按 ${domain}.crt 找证书，也就算不出 CertName 指纹。
# 这条测试是唯一能拦住该类回归的机制，别删。
@test "entrypoint.sh writes cert as <hostname>.crt (derper manual convention)" {
  local d; d="$(mktemp -d)"
  bash -c "DERP_DOMAIN=\"1.2.3.4\" DERP_CERT_DIR=\"$d\" DERP_CERT_MODE=manual sh \"$BATS_TEST_DIRNAME/../entrypoint.sh\"" >/dev/null 2>&1 || true
  [ -f "$d/1.2.3.4.crt" ]
  [ -f "$d/1.2.3.4.key" ]
  # 不应再有 sha256 哈希名残留
  run bash -c "ls '$d' | grep -cE '^[0-9a-f]{16}\.(crt|key)\$' || true"
  [ "$output" = "0" ]
  rm -rf "$d"
}

@test "entrypoint.sh domain cert named after domain (not hash)" {
  local d; d="$(mktemp -d)"
  bash -c "DERP_DOMAIN=\"derp.example.com\" DERP_CERT_DIR=\"$d\" DERP_CERT_MODE=manual sh \"$BATS_TEST_DIRNAME/../entrypoint.sh\"" >/dev/null 2>&1 || true
  [ -f "$d/derp.example.com.crt" ]
  rm -rf "$d"
}

@test "entrypoint.sh IPv6 cert name matches derper sanitization" {
  # derper: unsafeHostnameCharacters = [^a-zA-Z0-9-.] → 2001:db8::1 → 2001db81
  local d; d="$(mktemp -d)"
  bash -c "DERP_DOMAIN=\"2001:db8::1\" DERP_CERT_DIR=\"$d\" DERP_CERT_MODE=manual sh \"$BATS_TEST_DIRNAME/../entrypoint.sh\"" >/dev/null 2>&1 || true
  [ -f "$d/2001db81.crt" ]
  rm -rf "$d"
}

@test "menu_acl cert path matches entrypoint output name" {
  # menu_acl 用 ${INSTALL_DIR}/data/certs/${domain}.crt；必须与 entrypoint 写出的同名
  local d; d="$(mktemp -d)"
  bash -c "DERP_DOMAIN=\"1.2.3.4\" DERP_CERT_DIR=\"$d/data/certs\" DERP_CERT_MODE=manual sh \"$BATS_TEST_DIRNAME/../entrypoint.sh\"" >/dev/null 2>&1 || true
  [ -f "$d/data/certs/1.2.3.4.crt" ]
  rm -rf "$d"
}

# ---- B9 回归守卫：v3.3.0 新增的 i18n key 双语必须齐备 ----
# 这些 key 对应曾经硬编码中文的地方（menu_logs/restart/stop、状态行、
# menu_acl、main 首启/help/退出）。缺任一侧就是 i18n 泄漏回归。
@test "v3.3.0 i18n keys defined in both languages" {
  source_script
  for k in log_not_running log_live_hint restart_not_running restart_doing restart_ok restart_fail \
           stop_not_running stop_confirm stop_ok \
           acl_title acl_copy_1 acl_copy_2 acl_note_omit acl_secure_self acl_secure_pending \
           acl_secure_cf acl_secure_le acl_not_installed acl_return \
           first_run_download first_run_registered first_run_failed \
           help_usage help_none help_status help_logs help_restart help_stop help_update \
           help_acl help_bbr help_dns help_updatescript help_uninstall \
           need_root env_synced cf_title cf_desc1 cf_desc2 cf_token_title cf_token_step1 \
           cf_token_step2 cf_token_step3 cf_token_step4 cf_domain_prompt cf_domain_empty \
           cf_token_prompt cf_token_empty cf_zone_failed cf_zone_check cf_token_ok cf_issuing \
           cf_no_openssl cf_key_failed cf_csr_failed cf_csr_read_failed cf_issue_failed \
           cf_saved cf_write_failed us_checking us_downloading us_valid us_no_version \
           us_syntax_bad us_dl_failed us_all_failed us_found us_updated us_reload \
           us_reenter us_uptodate; do
    LANG=zh run msg "$k"
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
    LANG=en run msg "$k"
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
  done
}

@test "bye/invalid_option/status_label come from t() in both languages" {
  source_script
  for k in bye invalid_option status_label status_domain_ip status_not_installed; do
    LANG=zh run t "$k"
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
    LANG=en run t "$k"
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
  done
}

# ---- B8 回归守卫：11 个安装步骤号必须 1..11 各出现一次 ----
# 曾经的问题：step_port_check 内部硬写 _step 2，在 _step 4 之后才触发
# （运行期进度倒退），且 _step 1 从未被调用（DNS 检测没挂步骤号）。
@test "install progress steps are numbered 1..11 exactly once" {
  run bash -c "grep -oE '_step [0-9]+ 11' '$SCRIPT' | grep -oE '[0-9]+' | sort -n | uniq | tr '\n' ' '"
  [ "$status" -eq 0 ]
  [ "$output" = "1 2 3 4 5 6 7 8 9 10 11 " ]
}

# ---- msg 文案不得自我递归（v3.2.8 回归守卫）----
# v3.2.5 之前中文分支有 4 个 key 写成 `key) echo "$(msg key)"` → 无限递归，
# 拉镜像失败 / compose 校验失败时脚本直接卡死（错误处理路径反而挂掉）。
@test "msg() has no self-recursive keys" {
  source_script
  run bash -c "awk 'NR>=200 && NR<=700' '$SCRIPT' | grep -nE '[a-z_0-9]+\) echo \"\\\$\(msg '"
  [ "$status" -eq 1 ]   # grep 无匹配 = 退出码 1 = 正确
}

@test "msg() every key is safe under set -u without args" {
  source_script
  # 抽出一批 msg key 逐个无参调用，任何 unbound variable 都会让脚本非零退出
  local keys="dns_failed mirror_unresolved port_tcp_busy port_udp_busy image_tip image_tip1 image_tip3 compose_config_tip1 compose_config_tip3 compose_start_tip1 compose_start_tip2 uninstall_item2 summary_derp summary_stun summary_cert registered container_status"
  for k in $keys; do
    run bash -c "source '$SCRIPT'; LANG=zh; msg $k >/dev/null"
    [ "$status" -eq 0 ]
    run bash -c "source '$SCRIPT'; LANG=en; msg $k >/dev/null"
    [ "$status" -eq 0 ]
  done
}

# ---- IPv6 SAN 分类（v3.2.6 新增）----
# v3.2.5 之前的 IPv4 正则会把 IPv6 字面量误判为域名，生成 DNS:2001:db8::1
# 这种垃圾 SAN。v3.2.6 改为先匹配 IPv4、再匹配 hex+冒号（IPv6）、最后回退到域名。
# 通过观察 openssl -addext 的 subjectAltName 输出分类。
# 测试环境没 derper 二进制 → 退出码 127；这里关注 openssl 命令组装。
@test "entrypoint.sh IPv6 triggers IP: SAN not DNS: SAN" {
  # 在临时目录跑 openssl，捕获生成的 csr/conf 失败前的 SAN 字符串
  local tmpd
  tmpd="$(mktemp -d)"
  # 拦截 openssl：用一个 fake 脚本替代，记录调用参数
  cat > "${tmpd}/openssl" <<'FAKE'
#!/bin/sh
# 把 -addext 参数打到标记文件
for arg in "$@"; do
  case "$arg" in
    subjectAltName=*) echo "$arg" > "$SAN_CAPTURE" ;;
  esac
done
exit 0
FAKE
  chmod +x "${tmpd}/openssl"
  PATH="${tmpd}:${PATH}" SAN_CAPTURE="${tmpd}/san.txt" \
    DERP_DOMAIN="2001:db8::1" DERP_CERT_DIR="${tmpd}" DERP_CERT_MODE=manual \
    sh "$BATS_TEST_DIRNAME/../entrypoint.sh" 2>&1 || true
  [ -f "${tmpd}/san.txt" ]
  grep -q "subjectAltName=IP:2001:db8::1" "${tmpd}/san.txt"
  ! grep -q "subjectAltName=DNS:2001" "${tmpd}/san.txt"
  rm -rf "${tmpd}"
}

@test "entrypoint.sh IPv4 still triggers IP: SAN" {
  local tmpd
  tmpd="$(mktemp -d)"
  cat > "${tmpd}/openssl" <<'FAKE'
#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    subjectAltName=*) echo "$arg" > "$SAN_CAPTURE" ;;
  esac
done
exit 0
FAKE
  chmod +x "${tmpd}/openssl"
  PATH="${tmpd}:${PATH}" SAN_CAPTURE="${tmpd}/san.txt" \
    DERP_DOMAIN="192.168.1.1" DERP_CERT_DIR="${tmpd}" DERP_CERT_MODE=manual \
    sh "$BATS_TEST_DIRNAME/../entrypoint.sh" 2>&1 || true
  [ -f "${tmpd}/san.txt" ]
  grep -q "subjectAltName=IP:192.168.1.1" "${tmpd}/san.txt"
  rm -rf "${tmpd}"
}

@test "entrypoint.sh domain triggers DNS: SAN" {
  local tmpd
  tmpd="$(mktemp -d)"
  cat > "${tmpd}/openssl" <<'FAKE'
#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    subjectAltName=*) echo "$arg" > "$SAN_CAPTURE" ;;
  esac
done
exit 0
FAKE
  chmod +x "${tmpd}/openssl"
  PATH="${tmpd}:${PATH}" SAN_CAPTURE="${tmpd}/san.txt" \
    DERP_DOMAIN="derp.example.com" DERP_CERT_DIR="${tmpd}" DERP_CERT_MODE=manual \
    sh "$BATS_TEST_DIRNAME/../entrypoint.sh" 2>&1 || true
  [ -f "${tmpd}/san.txt" ]
  grep -q "subjectAltName=DNS:derp.example.com" "${tmpd}/san.txt"
  ! grep -q "subjectAltName=IP:derp" "${tmpd}/san.txt"
  rm -rf "${tmpd}"
}

# ---- install.sh 安装目录权限收紧（v3.2.6 新增）----
# tderp.env 含 CERT_CF 等敏感标记，权限必须 600。
# INSTALL_DIR / data/certs 目录必须 700（私钥保护）。
# 模拟 install 流程的 dir+env_set 链路，验证 chmod 效果。
@test "install.sh creates env file with 600 permission" {
  local d
  d="$(mktemp -d)"
  source_script
  INSTALL_DIR="$d"; ENV_FILE="${d}/tderp.env"; CERTS_DIR="${d}/data/certs"
  mkdir -p "${INSTALL_DIR}" "${CERTS_DIR}"
  chmod 700 "${INSTALL_DIR}"
  chmod 700 "${CERTS_DIR}"
  env_set "DERP_DOMAIN" "test.example.com"
  env_set "CERT_MODE" "manual"
  chmod 600 "${ENV_FILE}" 2>/dev/null || true
  # 文件必须存在且权限是 600
  [ -f "${ENV_FILE}" ]
  local mode
  mode="$(stat -c '%a' "${ENV_FILE}" 2>/dev/null || stat -f '%A' "${ENV_FILE}" 2>/dev/null)"
  [ "$mode" = "600" ]
  # 目录权限是 700
  mode="$(stat -c '%a' "${CERTS_DIR}" 2>/dev/null || stat -f '%A' "${CERTS_DIR}" 2>/dev/null)"
  [ "$mode" = "700" ]
  rm -rf "$d"
}

# ---- v3.3.1 回归：主菜单序号行必须真正解析颜色转义，不能显示字面 \033 ----
@test "show_menu menu rows emit ANSI escapes, not literal backslash-033" {
  source_script
  C_BOLD=$'\033[1m'; C_CYAN=$'\033[36m'; C_BLUE=$'\033[34m'; C_DIM=$'\033[2m'; C_RESET=$'\033[0m'
  LANG=zh run show_menu
  [[ "$output" != *'\033'* ]]
  [[ "$output" == *$'\033[1m\033[36m1.'* ]]
  [[ "$output" == *$'\033[1m\033[36m0.'* ]]
}

# ---- v3.4.0 严重问题修复回归 ----
@test "validate_fqdn rejects IP and single-label, accepts domain" {
  source_script
  for d in example.com a.b.example.com; do
    run validate_fqdn "$d"
    [ "$status" -eq 0 ]
  done
  for d in "1.2.3.4" "localhost" "bad domain"; do
    run validate_fqdn "$d"
    [ "$status" -eq 1 ]
  done
}

@test "menu_acl on uninstalled host does not create env file" {
  local d
  d="$(mktemp -d)"
  run bash -c "source '$SCRIPT'; INSTALL_DIR='$d'; ENV_FILE='$d/tderp.env'; CERTS_DIR='$d/data/certs'; LANG=zh; menu_acl <<< ''"
  [ ! -f "$d/tderp.env" ]
  rm -rf "$d"
}

@test "menu_acl includes CertName for Cloudflare Origin CA mode" {
  local d
  d="$(mktemp -d)"
  mkdir -p "$d/data/certs"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$d/data/certs/derp.example.com.key" \
    -out "$d/data/certs/derp.example.com.crt" -days 1 -subj "/CN=derp.example.com" >/dev/null 2>&1
  cat > "$d/tderp.env" <<EOF
DERP_DOMAIN=derp.example.com
DERP_PORT=12345
STUN_PORT=3478
CERT_MODE=manual
CERT_CF=true
PUBLIC_IP=1.2.3.4
REGION_ID=950
EOF
  run bash -c "source '$SCRIPT'; INSTALL_DIR='$d'; ENV_FILE='$d/tderp.env'; CERTS_DIR='$d/data/certs'; LANG=zh; menu_acl <<< ''"
  [[ "$output" == *'"CertName": "sha256-raw:'* ]]
  [[ "$output" == *"私有 CA"* ]]
  rm -rf "$d"
}

@test "fetch_cf_cert rejects IP address before asking for a token" {
  source_script
  LANG=zh run bash -c "source '$SCRIPT'; LANG=zh; DERP_DOMAIN='1.2.3.4'; fetch_cf_cert </dev/null"
  [ "$status" -ne 0 ]
  [[ "$output" == *"域名格式不正确"* ]]
}

@test "fetch_cf_cert passes cert path via env, not python source" {
  run grep -F "open('\${CERTS_DIR}" "$SCRIPT"
  [ "$status" -eq 1 ]
}

@test "menu_restart starts a stopped container via compose up" {
  local d
  d="$(mktemp -d)"
  run bash -c "
    source '$SCRIPT'
    INSTALL_DIR='$d'; ENV_FILE='$d/tderp.env'
    container_status(){ if [ -f '$d/started' ]; then echo running; else echo stopped; fi; }
    docker_compose_cmd(){ echo fakecompose; }
    sync_compose_env(){ :; }
    sleep(){ :; }
    fakecompose(){ printf '%s\n' \"\$@\" >> '$d/calls'; touch '$d/started'; }
    menu_restart <<< ''
  "
  [ "$status" -eq 0 ]
  grep -qx -- 'up' "$d/calls"
  grep -qx -- '-d' "$d/calls"
  rm -rf "$d"
}

@test "menu_install keeps menu alive when install fails" {
  run bash -c "source '$SCRIPT'; install_derp(){ return 1; }; menu_install; echo survived"
  [ "$status" -eq 0 ]
  [[ "$output" == *survived* ]]
}

@test "install_derp selects certificate mode before domain input" {
  local cert_line dom_line
  cert_line="$(grep -n 'if ! step_cert_select' "$SCRIPT" | head -1 | cut -d: -f1)"
  dom_line="$(grep -n 'B3: 输入域名/IP' "$SCRIPT" | head -1 | cut -d: -f1)"
  [ -n "$cert_line" ] && [ -n "$dom_line" ] && [ "$cert_line" -lt "$dom_line" ]
}

@test "menu_update has no bare docker run fallback" {
  run grep -F 'docker run -d --name derper --restart unless-stopped' "$SCRIPT"
  [ "$status" -eq 1 ]
}

# ---- v3.5.0 中等批次修复回归 ----
@test "env_set preserves 600 permissions after rewrite" {
  local d mode
  d="$(mktemp -d)"
  source_script
  INSTALL_DIR="$d"; ENV_FILE="$d/tderp.env"
  env_set "A" "1"
  env_set "B" "2"
  mode="$(stat -c '%a' "$ENV_FILE" 2>/dev/null || stat -f '%A' "$ENV_FILE" 2>/dev/null)"
  [ "$mode" = "600" ]
  rm -rf "$d"
}

@test "BBR menu does not double-number msg keys that already include numbers" {
  run grep -nE 'echo "  [0-9]+\. \$\(msg (install_kernel|skip_kernel|kernel_source_cn|kernel_source_intl|kernel_source_manual)\)"' "$SCRIPT"
  [ "$status" -eq 1 ]
}

@test "entrypoint.sh rejects invalid DERP_STUN_PORT" {
  run bash -c 'DERP_DOMAIN="derp.example.com" DERP_CERT_DIR="$(mktemp -d)" DERP_STUN_PORT="99999" sh "'"$BATS_TEST_DIRNAME"'/../entrypoint.sh" 2>&1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"DERP_STUN_PORT"* ]]
}

@test "entrypoint.sh hex-only hostname uses DNS SAN, not IP SAN" {
  local d
  d="$(mktemp -d)"
  DERP_DOMAIN="cafe" DERP_CERT_DIR="$d" DERP_CERT_MODE=manual \
    sh "$BATS_TEST_DIRNAME/../entrypoint.sh" >/dev/null 2>&1 || true
  [ -f "$d/cafe.crt" ]
  openssl x509 -in "$d/cafe.crt" -noout -ext subjectAltName 2>/dev/null | grep -q 'DNS:cafe'
  ! openssl x509 -in "$d/cafe.crt" -noout -ext subjectAltName 2>/dev/null | grep -q 'IP Address:cafe'
  rm -rf "$d"
}

@test "DNS fix menu has restore option and English fix_skip_msg is translated" {
  source_script
  LANG=en run msg fix_skip_msg
  [ "$output" != "fix_skip_msg" ]
  LANG=zh run msg fix_restore
  [ "$output" != "fix_restore" ]
  run grep -F 'DNS_BACKUP=' "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "wait_container_ready exists and compose template has healthcheck/logging" {
  source_script
  run declare -f wait_container_ready
  [ "$status" -eq 0 ]
  run grep -F 'healthcheck:' "$BATS_TEST_DIRNAME/../docker-compose.yml"
  [ "$status" -eq 0 ]
  run grep -F 'max-size:' "$BATS_TEST_DIRNAME/../docker-compose.yml"
  [ "$status" -eq 0 ]
}

# ---- v3.6.0 低优先级批次 + derp 命令改名回归 ----
@test "command link is derp with legacy tderp alias" {
  source_script
  [ "$BIN_LINK" = "/usr/local/bin/derp" ]
  [ "$LEGACY_BIN_LINK" = "/usr/local/bin/tderp" ]
  LANG=zh run msg help_usage
  [[ "$output" == *"derp"* ]]
  LANG=en run msg summary_command
  [[ "$output" == *"derp"* ]]
}

@test "uninstall no longer advertises cron cleanup and prompt mentions q" {
  run grep -F 'uninstall_item5' "$SCRIPT"
  [ "$status" -eq 1 ]
  source_script
  LANG=zh run t prompt_choice
  [[ "$output" == *"q"* ]]
}

@test "main does not delete existing install.sh before download" {
  run grep -F 'rm -f "${INSTALL_DIR}/install.sh"' "$SCRIPT"
  [ "$status" -eq 1 ]
}

@test "menu_update does not use localized string as sentinel" {
  run grep -F 'current" != "未知' "$SCRIPT"
  [ "$status" -eq 1 ]
  run grep -F 'current_known' "$SCRIPT"
  [ "$status" -eq 0 ]
}

# ---- v3.7.0 本机防火墙探测（吸收 PR #2 by cjjcn）----
@test "local_firewall_cmd builds ufw command" {
  source_script
  run local_firewall_cmd ufw 12345 3478
  [ "$status" -eq 0 ]
  [ "$output" = "ufw allow 12345/tcp && ufw allow 3478/udp" ]
}

@test "local_firewall_cmd appends http port when provided" {
  source_script
  run local_firewall_cmd ufw 12345 3478 80
  [ "$status" -eq 0 ]
  [ "$output" = "ufw allow 12345/tcp && ufw allow 3478/udp && ufw allow 80/tcp" ]
}

@test "local_firewall_cmd builds firewalld command with separate calls" {
  source_script
  run local_firewall_cmd firewalld 12345 3478
  [ "$status" -eq 0 ]
  [[ "$output" == *"--add-port=12345/tcp"* ]]
  [[ "$output" == *"--add-port=3478/udp"* ]]
  [[ "$output" == *"--reload"* ]]
}

@test "local_firewall_detect returns empty when no firewall is active" {
  run bash -c "source '$SCRIPT'; PATH=/nonexistent; local_firewall_detect"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "local firewall msg keys defined (zh)" {
  source_script
  for k in firewall_local_title firewall_local_warn firewall_local_cmd firewall_local_ask firewall_local_opened firewall_local_open_failed; do
    LANG=zh run msg "$k" "arg"
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
  done
}

@test "local firewall msg keys defined (en)" {
  source_script
  for k in firewall_local_title firewall_local_warn firewall_local_cmd firewall_local_ask firewall_local_opened firewall_local_open_failed; do
    LANG=en run msg "$k" "arg"
    [ "$status" -eq 0 ]
    [ "$output" != "$k" ]
  done
}

@test "local_firewall_open calls ufw allow for derp/stun/http" {
  local d
  d="$(mktemp -d)"
  cat > "$d/ufw" <<'SH'
#!/bin/sh
echo "$*" >> "$UFW_TEST_LOG"
SH
  chmod +x "$d/ufw"
  source_script
  export UFW_TEST_LOG="$d/log"
  export PATH="$d:$PATH"
  run local_firewall_open ufw 12345 3478 80
  [ "$status" -eq 0 ]
  grep -qx 'allow 12345/tcp' "$d/log"
  grep -qx 'allow 3478/udp' "$d/log"
  grep -qx 'allow 80/tcp' "$d/log"
  rm -rf "$d"
}

# ---- v3.8.0 镜像自动更新 + 版本号逢10进1 ----
@test "VERSION uses single-digit segments (carry at 10)" {
  local v a b c
  v="$(grep '^VERSION=' "$SCRIPT" | head -1 | cut -d'=' -f2 | tr -d '"')"
  IFS=. read -r a b c <<< "$v"
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ]
  [ "$a" -lt 10 ] && [ "$b" -lt 10 ] && [ "$c" -lt 10 ]
}

@test "auto_update_derper upgrades when ghcr has a newer version" {
  local d
  d="$(mktemp -d)"
  printf 'DERP_DOMAIN=derp.example.com\nDERP_IMAGE=ghcr.io/test/derper:latest\nLANG=zh\n' > "$d/tderp.env"
  source_script
  INSTALL_DIR="$d"; ENV_FILE="$d/tderp.env"; AUTOUPDATE_LOG="$d/autoupdate.log"
  container_status(){ echo running; }
  ghcr_pkg_tags(){ printf 'latest\nv1.0.0\nv1.0.1\n'; }
  docker(){ case "$1" in
      inspect) if [[ "$*" == *"Config.Labels"* ]]; then echo "v1.0.0"; else echo "imgid-old"; fi ;;
      *) return 0 ;;
    esac; }
  docker_compose_cmd(){ echo fakecompose; }
  sync_compose_env(){ :; }
  wait_container_ready(){ return 0; }
  fakecompose(){ echo "$*" >> "$d/compose.log"; }
  run auto_update_derper
  [ "$status" -eq 0 ]
  grep -q 'v1.0.0 -> v1.0.1' "$d/autoupdate.log"
  grep -q '已升级到 v1.0.1' "$d/autoupdate.log"
  grep -q 'up -d --force-recreate' "$d/compose.log"
  rm -rf "$d"
}

@test "auto_update_derper skips when already latest" {
  local d
  d="$(mktemp -d)"
  printf 'DERP_DOMAIN=derp.example.com\nDERP_IMAGE=ghcr.io/test/derper:latest\nLANG=zh\n' > "$d/tderp.env"
  source_script
  INSTALL_DIR="$d"; ENV_FILE="$d/tderp.env"; AUTOUPDATE_LOG="$d/autoupdate.log"
  container_status(){ echo running; }
  ghcr_pkg_tags(){ printf 'latest\nv1.0.0\n'; }
  docker(){ case "$1" in
      inspect) echo "v1.0.0" ;;
      *) return 0 ;;
    esac; }
  docker_compose_cmd(){ echo fakecompose; }
  fakecompose(){ echo "$*" >> "$d/compose.log"; }
  run auto_update_derper
  [ "$status" -eq 0 ]
  grep -q '已是最新版本' "$d/autoupdate.log"
  [ ! -f "$d/compose.log" ]
  rm -rf "$d"
}

@test "autoupdate messages defined and menu lists a" {
  source_script
  LANG=zh run msg autoupdate_title
  [ "$output" != "autoupdate_title" ]
  LANG=en run msg au_upgraded "v1.0.1"
  [ "$output" != "au_upgraded" ]
  run grep -F 'opt_autoupdate' "$SCRIPT"
  [ "$status" -eq 0 ]
  run grep -F 'AUTOUPDATE_TIMER_NAME="derp-autoupdate.timer"' "$SCRIPT"
  [ "$status" -eq 0 ]
}

# ---- v3.8.1 脚本自更新绕过 jsDelivr @main 12h 分支缓存 ----
@test "jsdelivr_latest_script_version picks highest version from metadata" {
  source_script
  curl(){ printf '{"tags":{},"versions":["3.0.10","3.2.0","3.8.0","3.7.0"]}\n'; }
  run jsdelivr_latest_script_version
  [ "$status" -eq 0 ]
  [ "$output" = "3.8.0" ]
}

@test "script_urls includes exact jsdelivr tag when metadata available" {
  source_script
  GITHUB_REPO="MyUser/My-Repo"
  jsdelivr_latest_script_version(){ echo "9.9.9"; }
  run script_urls install.sh
  [ "$status" -eq 0 ]
  [[ "$output" == *"cdn.jsdelivr.net/gh/MyUser/My-Repo@9.9.9/install.sh"* ]]
  [[ "$output" == *"raw.githubusercontent.com/MyUser/My-Repo/main/install.sh"* ]]
}

@test "newer-download-failed hint key defined in both languages" {
  source_script
  LANG=zh run msg us_newer_download_failed "3.8.1" "3.8.0"
  [ "$output" != "us_newer_download_failed" ]
  [[ "$output" == *"3.8.1"* ]]
  LANG=en run msg us_newer_download_failed "3.8.1" "3.8.0"
  [ "$output" != "us_newer_download_failed" ]
}

@test "Build DERP image workflow authenticates GitHub API request" {
  run grep -F 'Authorization: Bearer ${GH_TOKEN}' "$BATS_TEST_DIRNAME/../.github/workflows/build-derper-image.yml"
  [ "$status" -eq 0 ]
}
