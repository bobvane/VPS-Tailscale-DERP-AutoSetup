#!/bin/sh
# ============================================================
# Tailscale DERP 容器入口脚本
#
# 根据环境变量生成 derper 启动命令
# 支持证书模式（继承设计文档需求 11）:
#   1. letsencrypt(域名)   — derper 自动申请 LE 证书（需域名 + 80 端口）
#   2. manual(自签名)      — 无证书时用 openssl 生成自签名；DERP_DOMAIN 为 IP 时自动用 IP SAN
#   注：Tailscale 官方 derper 不支持 Let's Encrypt 纯 IP 证书，纯 IP 场景统一走自签名(IP SAN) + 客户端 CertName 指纹
#
# v3.2.5 变更:
#   - DERP_DOMAIN 必填 + 字符白名单（防证书文件名/参数解析异常）
#   - OpenSSL 错误不再吞（失败时显示根因）
#   - 自签证书私钥自动 chmod 600
#
# v3.2.6 变更:
#   - IPv6 SAN 识别（IP:2001:db8::1 而非 DNS:2001:db8::1）
#
# v3.2.8 变更:
#   - 证书文件名改为与 derper 约定一致（<hostname> 去掉 [^a-zA-Z0-9-.]）。
#     v3.2.6 曾改成 sha256 哈希名，导致 derper 找不到证书（IP 退回自签 1 年证书、
#     域名直接启动失败），且 install.sh 的 menu_acl 也算不出 CertName 指纹。
#
# v3.5.0 变更:
#   - 环境变量完整校验（端口范围/布尔值/路径/监听地址），用位置参数组装 derper 参数
#   - IPv4 严格校验、IPv6 必须含冒号（避免纯 hex 域名被误判为 IP SAN）
#   - 自签证书到期前 30 天自动重签；非自签（CF Origin CA 等）不覆盖，只警告
#
# 关键环境变量:
#   DERP_DOMAIN      域名或 IP（必需）
#   DERP_CERT_MODE   证书模式: manual|letsencrypt
#   DERP_CERT_DIR    证书目录 (默认 /app/certs)
#   DERP_ADDR        监听地址 (默认 :443)
#   DERP_HTTP_PORT   HTTP 端口，-1 禁用 (默认 80)
#   DERP_STUN        启用 STUN (true/false)
#   DERP_STUN_PORT   STUN 端口 (默认 3478)
#   DERP_VERIFY_CLIENTS  防白嫖 (true/false)
# ============================================================

set -e

# ---------- 默认值 ----------
DERP_DOMAIN="${DERP_DOMAIN:-}"
DERP_CERT_MODE="${DERP_CERT_MODE:-manual}"
DERP_CERT_DIR="${DERP_CERT_DIR:-/app/certs}"
DERP_ADDR="${DERP_ADDR:-:443}"
DERP_HTTP_PORT="${DERP_HTTP_PORT:-80}"
DERP_STUN="${DERP_STUN:-true}"
DERP_STUN_PORT="${DERP_STUN_PORT:-3478}"
DERP_VERIFY_CLIENTS="${DERP_VERIFY_CLIENTS:-false}"

fatal() {
  echo "[entrypoint] FATAL: $*" >&2
  exit 2
}

is_port() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

is_bool() {
  case "${1:-}" in
    true|false) return 0 ;;
    *) return 1 ;;
  esac
}

is_ipv4() {
  printf '%s\n' "$1" | grep -qE '^(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])){3}$'
}

is_ipv6() {
  case "$1" in
    *:*) ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$1" | grep -qE '^[0-9A-Fa-f:.]+$'
}

# ---------- 输入校验 ----------
# DERP_DOMAIN 是证书文件名、OpenSSL CN/SAN、derper -hostname 的同一来源。
# 任何字符异常都会让 derper 拒启或签错证书。容器不应假设调用方是 install.sh。
if [ -z "${DERP_DOMAIN}" ]; then
  echo "[entrypoint] FATAL: DERP_DOMAIN is required" >&2
  exit 2
fi
# 白名单：仅允许 [A-Za-z0-9._-]（域名/IPv4/IPv6 字面量）+ IPv6 内部冒号。
# 拒绝空格、引号、$、反引号、分号、&、|、>、<、\\ 等可能造成参数解析或 shell 注入的字符。
# 允许 IPv6 写法如 2001:db8::1（多个冒号是合法的），但禁止其他特殊符号。
if echo "${DERP_DOMAIN}" | grep -qE "[^A-Za-z0-9._:-]"; then
  echo "[entrypoint] FATAL: DERP_DOMAIN contains illegal characters: ${DERP_DOMAIN}" >&2
  exit 2
fi

case "${DERP_CERT_MODE}" in
  manual|letsencrypt) ;;
  *) fatal "DERP_CERT_MODE must be manual or letsencrypt (got: ${DERP_CERT_MODE})" ;;
esac

case "${DERP_CERT_DIR}" in
  /*) ;;
  *) fatal "DERP_CERT_DIR must be an absolute path (got: ${DERP_CERT_DIR})" ;;
esac
if echo "${DERP_CERT_DIR}" | grep -qE "[^A-Za-z0-9._/-]"; then
  fatal "DERP_CERT_DIR contains illegal characters: ${DERP_CERT_DIR}"
fi

if echo "${DERP_ADDR}" | grep -qE "[^A-Za-z0-9.:_-]"; then
  fatal "DERP_ADDR contains illegal characters: ${DERP_ADDR}"
fi
addr_port="${DERP_ADDR##*:}"
if ! is_port "${addr_port}"; then
  fatal "DERP_ADDR has an invalid port: ${DERP_ADDR}"
fi

if [ "${DERP_HTTP_PORT}" != "-1" ] && ! is_port "${DERP_HTTP_PORT}"; then
  fatal "DERP_HTTP_PORT must be -1 or a valid port (got: ${DERP_HTTP_PORT})"
fi
if ! is_port "${DERP_STUN_PORT}"; then
  fatal "DERP_STUN_PORT is invalid: ${DERP_STUN_PORT}"
fi
if ! is_bool "${DERP_STUN}"; then
  fatal "DERP_STUN must be true or false (got: ${DERP_STUN})"
fi
if ! is_bool "${DERP_VERIFY_CLIENTS}"; then
  fatal "DERP_VERIFY_CLIENTS must be true or false (got: ${DERP_VERIFY_CLIENTS})"
fi

# ---------- 参数组装（位置参数，避免字符串分词/注入）----------
set -- -hostname "${DERP_DOMAIN}" \
  -certmode "${DERP_CERT_MODE}" \
  -certdir "${DERP_CERT_DIR}" \
  -a "${DERP_ADDR}" \
  -http-port "${DERP_HTTP_PORT}"

if [ "${DERP_STUN}" = "true" ]; then
  set -- "$@" -stun -stun-port "${DERP_STUN_PORT}"
fi

if [ "${DERP_VERIFY_CLIENTS}" = "true" ]; then
  set -- "$@" -verify-clients
fi

# ---------- 自签名证书处理 ----------
# 仅在 manual 模式下，如果证书目录没有证书文件（或自签证书即将过期），则生成自签名证书
if [ "${DERP_CERT_MODE}" = "manual" ]; then
  mkdir -p "${DERP_CERT_DIR}"
  # derper manual 模式只认 <hostname>.crt（见 cmd/derper/cert.go 的
  # NewManualCertManager：keyname = hostname 去掉 [^a-zA-Z0-9-.] 后的结果）。
  # 必须同名，否则 derper 找不到证书：hostname 是 IP 会退回它自己签的
  # 1 年期证书，是域名则直接启动失败。这里用与 derper 完全相同的规则。
  # 注意：本脚本是 #!/bin/sh，函数外不允许 local 关键字——直接用变量。
  derp_cert_name="$(printf '%s' "${DERP_DOMAIN}" | tr -d -c 'a-zA-Z0-9.-')"
  CERT_FILE="${DERP_CERT_DIR}/${derp_cert_name}.crt"
  KEY_FILE="${DERP_CERT_DIR}/${derp_cert_name}.key"

  need_cert=0
  if [ ! -f "${CERT_FILE}" ] || [ ! -f "${KEY_FILE}" ]; then
    need_cert=1
  elif ! openssl x509 -in "${CERT_FILE}" -noout -checkend 2592000 >/dev/null 2>&1; then
    # 30 天内过期或无法解析：仅自签证书自动重签；CF Origin CA 等外部证书不覆盖
    # （覆盖会改变证书指纹，导致 ACL 里的 CertName 失效）。
    cert_issuer="$(openssl x509 -in "${CERT_FILE}" -noout -issuer 2>/dev/null || true)"
    cert_subject="$(openssl x509 -in "${CERT_FILE}" -noout -subject 2>/dev/null || true)"
    if [ "${cert_issuer}" = "${cert_subject}" ]; then
      echo "[entrypoint] 自签证书将在 30 天内过期，重新生成..."
      need_cert=1
    else
      echo "[entrypoint] WARN: 证书将在 30 天内过期或无法解析（非自签，不自动覆盖，请手动续期）" >&2
    fi
  fi

  if [ "${need_cert}" = "1" ]; then
    echo "[entrypoint] 证书不存在或需重签，生成自签名证书 (${DERP_DOMAIN}, 3650天)..."
    # 判断是 IPv4 / IPv6 / 域名，分别用对应 SAN 类型。
    # 严格 IPv4 校验；IPv6 必须含冒号，避免纯十六进制域名（如 cafe）被误判成 IP。
    if is_ipv4 "${DERP_DOMAIN}" || is_ipv6 "${DERP_DOMAIN}"; then
      SAN="IP:${DERP_DOMAIN}"
    else
      SAN="DNS:${DERP_DOMAIN}"
    fi
    # 不要吞 OpenSSL 错误——失败时必须显示根因
    if ! openssl req -x509 -newkey rsa:2048 \
      -sha256 -days 3650 -nodes \
      -keyout "${KEY_FILE}" \
      -out "${CERT_FILE}" \
      -subj "/CN=${DERP_DOMAIN}" \
      -addext "subjectAltName=${SAN}"; then
      echo "[entrypoint] FATAL: openssl failed to generate self-signed cert for ${DERP_DOMAIN}" >&2
      exit 1
    fi
    # 私钥收紧权限（容器内 derper 以非 root 读取时也安全）
    chmod 600 "${KEY_FILE}" 2>/dev/null || true
    chmod 644 "${CERT_FILE}" 2>/dev/null || true
    echo "[entrypoint] 自签名证书已生成：${CERT_FILE}"
  else
    echo "[entrypoint] 已存在证书：${CERT_FILE}"
  fi
  # manual 模式 derper 会读取 <hostname>.crt/.key
fi

# ---------- 启动 ----------
echo "[entrypoint] 启动 derper: derper $*"
exec /usr/local/bin/derper "$@"
