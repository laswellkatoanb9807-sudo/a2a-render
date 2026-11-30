# syntax=docker/dockerfile:1
# AIStudio2API v0.3.16 + 云端补丁（CRLF + 服务端工具签名保留）· Render 自建镜像
#
# 设计要点（2026-11-01 定案，2026-11-30 升级 v0.3.16）：
#   - 二进制不在仓库里（81MB 太大，GitHub 推大文件必 408）
#   - 改为构建时从上游源码编译：拉 v0.3.16 → 打 patches/cloud-patches.diff → CGO+SpiderMonkey+libwebp 静态编译
#   - 补丁约 11KB 文本，随仓库同步；上游原生处理普通函数签名，本补丁补 CRLF 归一化并保留 STRIP 下服务端工具的真实签名
#   - 用 --platform=$BUILDPLATFORM 让编译在原生 amd64 上跑（Render 是 amd64，无模拟开销）

# ---------- 阶段 1：编译底座 + 上游源码 + 云端补丁 ----------
FROM --platform=$BUILDPLATFORM golang:1.27-bookworm AS src

ARG UPSTREAM_REPO=https://github.com/Mag1cFall/AIStudio2API.git
ARG UPSTREAM_TAG=v0.3.16
# 固定静态库版本 + Asset ID + SHA-256；直链优先（不耗 GitHub API 匿名配额），失败回退 Asset API，均带硬超时防死卡
ARG SPIDERMONKEY_TAG=v158.0.1-aistudio2api.2
ARG SPIDERMONKEY_ASSET_ID=753383704
ARG SPIDERMONKEY_SHA256=e9cf3cb2ad2a8ce68a62cf960670ecd58791f87e895e6c313741984838c8c437
ARG LIBWEBP_TAG=v1.6.0-aistudio2api.1
ARG LIBWEBP_ASSET_ID=712536926
ARG LIBWEBP_SHA256=1c89878d1f7c7b7232ea8fad1292a8f6c70f3d2d92fffc24c1fa6ac9e8070c85

# SpiderMonkey v158.0.1-aistudio2api.2 + libwebp v1.6.0-aistudio2api.1 静态库
# 使用 linux-amd64-gnu 配合 bookworm 原生 gcc/g++，避免 Zig 编译 libcxx 在 2GB 构建容器 OOM
RUN set -eux; \
    mkdir -p /opt/spidermonkey /opt/libwebp; \
    dl() { \
      out="$1"; direct="$2"; api="$3"; \
      final="$(curl -fsSLI --connect-timeout 15 --max-time 30 -o /dev/null -w '%{url_effective}' "$direct" \
        || curl -fsSLI --connect-timeout 15 --max-time 30 -H "Accept: application/octet-stream" -o /dev/null -w '%{url_effective}' "$api")"; \
      size="$(curl -fsSI --connect-timeout 15 --max-time 30 "$final" | awk -F': ' 'tolower($1)=="content-length"{gsub("\r","");print $2}' | tail -n1)"; \
      if [ -n "$size" ] && [ "$size" -gt 4000000 ]; then \
        n=8; chunk=$(( (size + n - 1) / n )); pids=""; i=0; \
        while [ "$i" -lt "$n" ]; do \
          s=$(( i * chunk )); e=$(( s + chunk - 1 )); [ "$e" -ge "$size" ] && e=$(( size - 1 )); \
          curl -fsS --connect-timeout 15 --speed-time 30 --speed-limit 4096 --retry 3 --retry-delay 2 \
            -r "${s}-${e}" -o "${out}.p${i}" "$final" & \
          pids="$pids $!"; i=$(( i + 1 )); \
        done; \
        ok=1; for p in $pids; do wait "$p" || ok=0; done; \
        if [ "$ok" -eq 1 ]; then \
          cat "${out}.p0" "${out}.p1" "${out}.p2" "${out}.p3" "${out}.p4" "${out}.p5" "${out}.p6" "${out}.p7" > "$out"; \
          rm -f "${out}".p*; return 0; \
        fi; \
        rm -f "${out}".p*; \
      fi; \
      curl -fsSL --connect-timeout 15 --speed-time 30 --speed-limit 4096 --retry 3 --retry-delay 2 -o "$out" "$final"; \
    }; \
    dl /tmp/spidermonkey.tar.gz \
      "https://github.com/Mag1cFall/firefox/releases/download/${SPIDERMONKEY_TAG}/spidermonkey-${SPIDERMONKEY_TAG}-linux-amd64-gnu.tar.gz" \
      "https://api.github.com/repos/Mag1cFall/firefox/releases/assets/${SPIDERMONKEY_ASSET_ID}"; \
    echo "${SPIDERMONKEY_SHA256}  /tmp/spidermonkey.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/spidermonkey.tar.gz --no-same-owner -C /opt/spidermonkey; \
    dl /tmp/libwebp.tar.gz \
      "https://github.com/Mag1cFall/libwebp/releases/download/${LIBWEBP_TAG}/libwebp-${LIBWEBP_TAG}-linux-amd64-gnu.tar.gz" \
      "https://api.github.com/repos/Mag1cFall/libwebp/releases/assets/${LIBWEBP_ASSET_ID}"; \
    echo "${LIBWEBP_SHA256}  /tmp/libwebp.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/libwebp.tar.gz --no-same-owner -C /opt/libwebp; \
    rm -f /tmp/spidermonkey.tar.gz /tmp/libwebp.tar.gz; \
    ls /opt/spidermonkey/lib /opt/libwebp/lib

WORKDIR /src

# 拉上游指定 tag
RUN git clone --depth 1 --branch "${UPSTREAM_TAG}" "${UPSTREAM_REPO}" . \
    && git log --oneline -1

# 打入云端补丁：CRLF 全链路归一化 + STRIP 下保留服务端工具签名（缺失则构建失败）
COPY patches/cloud-patches.diff /tmp/cloud-patches.diff
RUN git apply --check /tmp/cloud-patches.diff \
 && git apply /tmp/cloud-patches.diff \
 && grep -c "normalizeGenerateRequestLineEndings" internal/aistudio/generate.go \
 && grep -c "normalizeGenerateRequestLineEndings" internal/aistudio/service.go \
 && grep -c "normalizePromptLineEndings" internal/aistudio/runtime_native.go \
 && grep -c "normalizePromptLineEndings" internal/aistudio/waa.go \
 && test -f internal/aistudio/lineending_test.go \
 && test -f internal/aistudio/thoughtsig_strip_test.go \
 && grep -c "ToolCall/ToolResponse 必须按上游原样重放" internal/aistudio/request.go

# ---------- 阶段 2：前端产物（独立 Node 22 阶段，与上游 Dockerfile 一致） ----------
FROM --platform=$BUILDPLATFORM node:22-bookworm-slim AS web
WORKDIR /src/web
COPY --from=src /src/web/package.json /src/web/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY --from=src /src/web/ ./
# v0.3.0 起前端 6 个 locale 从 ../../../internal/i18n/messages/*.json 取服务端文案翻译表；
# 少了这一行 npx vp build 必报 6 个 UNRESOLVED_IMPORT（上游自带 Dockerfile 也漏了）
COPY --from=src /src/internal/i18n/messages /src/internal/i18n/messages
RUN npx vp build && test -f /src/internal/webui/dist/index.html

# ---------- 阶段 3：CGO + SpiderMonkey 编译（与上游 CI checks job 一致） ----------
FROM src AS build

# 依赖（GOPROXY 走国内镜像更快，失败回落官方）
ENV GOPROXY=https://goproxy.cn,https://proxy.golang.org,direct \
    GOSUMDB=off \
    GOFLAGS=-mod=readonly

RUN go mod download

# 前端产物：上游仓库不含 internal/webui/dist（//go:embed），必须自己构建
COPY --from=web /src/internal/webui/dist internal/webui/dist
RUN test -f internal/webui/dist/index.html

RUN set -eux; \
    printf '#include <stdlib.h>\n#include <stdio.h>\n#include <stdarg.h>\nlong __isoc23_strtol(const char *s, char **e, int b){return strtol(s,e,b);}\nunsigned long __isoc23_strtoul(const char *s, char **e, int b){return strtoul(s,e,b);}\nlong long __isoc23_strtoll(const char *s, char **e, int b){return strtoll(s,e,b);}\nunsigned long long __isoc23_strtoull(const char *s, char **e, int b){return strtoull(s,e,b);}\nint __isoc23_sscanf(const char *s, const char *f, ...){va_list a;va_start(a,f);int r=vsscanf(s,f,a);va_end(a);return r;}\n' > /tmp/isoc23.c; \
    gcc -O2 -c /tmp/isoc23.c -o /tmp/isoc23.o; \
    ar rcs /opt/spidermonkey/lib/libjs_static.a /tmp/isoc23.o; \
    ar rcs /opt/spidermonkey/lib/libjsrust.a /tmp/isoc23.o; \
    VERSION="$(git describe --tags --exact-match 2>/dev/null || git rev-parse --short HEAD)"; \
    CGO_ENABLED=1 GOOS=linux GOARCH=amd64 \
    CGO_CPPFLAGS="-I/opt/spidermonkey/include -I/opt/libwebp/include" \
    CGO_LDFLAGS="-L/opt/spidermonkey/lib -L/opt/libwebp/lib" \
    go build -p 2 -trimpath \
      -ldflags="-s -w -X github.com/Mag1cFall/AIStudio2API/internal/app.version=${VERSION}-cloud -X github.com/Mag1cFall/AIStudio2API/internal/app.managedBy=render-docker" \
      -o /out/aistudio2api ./cmd/aistudio2api; \
    ls -lh /out/aistudio2api; \
    grep -a -c "render-docker" /out/aistudio2api

# ---------- 运行时镜像（与上游 Dockerfile 一致用 debian:bookworm-slim） ----------
FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates tzdata curl \
    && rm -rf /var/lib/apt/lists/*

# cloudflared 基线 ≥2026.10.2（eMudhra 中间证书事件后 CF 强制），钉 2026.10.7 + sha256
ARG CLOUDFLARED_VERSION=2026.10.7
ARG CLOUDFLARED_SHA256=1f99fb518b83dec2ba8d870a7cc991d82a77e6196295a3d2754ba17ab9f91872
RUN set -eux; \
    curl -fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-delay 2 -o /usr/local/bin/cloudflared \
      "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-amd64"; \
    echo "${CLOUDFLARED_SHA256}  /usr/local/bin/cloudflared" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/cloudflared; \
    cloudflared --version

COPY --from=build /out/aistudio2api /app/aistudio2api
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh /app/aistudio2api \
    && /app/aistudio2api --help | head -n 5

ENV TZ=Asia/Singapore \
    LISTEN_ADDR=0.0.0.0:10000 \
    AISTUDIO_AUTH_STATES=auth

WORKDIR /var/data
EXPOSE 10000

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["/app/aistudio2api", "-open-ui=false"]
