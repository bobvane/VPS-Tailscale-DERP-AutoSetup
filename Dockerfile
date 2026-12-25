# ============================================================
# Tailscale DERP 多阶段构建
# 阶段 1: 编译 derper 二进制
# 阶段 2: 最小运行镜像
#
# 构建时通过 --build-arg VERSION=<tailscale版本tag> 指定版本
# 例: docker build --build-arg VERSION=v1.72.0 -t derper .
# 不指定则默认使用最新
# ============================================================

# ---------- 阶段 1: 编译 ----------
ARG VERSION=latest
# 用 1-alpine 跟随最新 Go（tailscale 高频更新常要求新版 Go，固定版本会编译失败）
FROM golang:1-alpine AS builder

# 国内构建可用 GOPROXY 加速（默认走官方，Actions 环境无障碍）
ARG GOPROXY_ENV=https://proxy.golang.org,direct
ARG VERSION=latest

ENV GOPROXY=${GOPROXY_ENV} \
    CGO_ENABLED=0

WORKDIR /build

# 安装 git（go install 需要解析 tailscale 源码）
RUN apk add --no-cache git

# 编译 derper，VERSION 可以是 tag(v1.72.0) 或 latest
RUN if [ "${VERSION}" != "latest" ]; then \
      go install tailscale.com/cmd/derper@${VERSION}; \
    else \
      go install tailscale.com/cmd/derper@latest; \
    fi

# ---------- 阶段 2: 运行 ----------
FROM alpine:3.20

# OCI 镜像标签（用于版本检测，menu_update 通过 docker inspect 读取）
ARG VERSION
ARG BUILD_DATE
LABEL org.opencontainers.image.title="Tailscale DERP"
LABEL org.opencontainers.image.version=${VERSION}
LABEL org.opencontainers.image.source=https://github.com/bobvane/VPS-Tailscale-DERP-AutoSetup
LABEL org.opencontainers.image.description="Tailscale DERP relay server"
LABEL org.opencontainers.image.created=${BUILD_DATE}

# 证书：derper 需要根证书来验证出站连接（ACME/LE）
# 同时自签名也需要 openssl（供脚本在容器内检查证书）
RUN apk add --no-cache ca-certificates openssl tzdata \
    && mkdir -p /app/certs

# 复制编译好的 derper
COPY --from=builder /go/bin/derper /usr/local/bin/derper

# 复制入口脚本
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# DERP 服务端口（TLS）
# STUN 端口（UDP）也在容器内开放，通过 3478/udp 映射
EXPOSE 443 80 3478/udp

ENV DERP_CERT_MODE=manual \
    DERP_CERT_DIR=/app/certs \
    DERP_ADDR=:443 \
    DERP_HTTP_PORT=80 \
    DERP_STUN=true \
    DERP_STUN_PORT=3478 \
    DERP_VERIFY_CLIENTS=false

# 容器健康检查：用 openssl 做 TLS 握手探测 derper 监听端口（镜像自带 openssl）
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \
  CMD sh -c 'openssl s_client -connect "127.0.0.1:${DERP_ADDR##*:}" </dev/null >/dev/null 2>&1'

ENTRYPOINT ["/entrypoint.sh"]