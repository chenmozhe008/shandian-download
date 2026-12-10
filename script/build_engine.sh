#!/bin/bash
# 编译打过补丁的 Gopeed 内核（闪电全能下载用）。补丁：engine/shandian-gopeed-v1.9.3.patch
#   - BT 块完成记录落盘 + 不用 .part 文件：重启内核不再整片重新校验
#   - 全局下载限速（BT 和直链共用，配置 extra.shandianDownloadLimit，KB/s）
#   - PUT /api/v1/tasks/{id}/stream：边下边播（按播放顺序下）
# Go 工具链和源码放移动硬盘 ShandianBuild/（不装全局），产物 ShandianBuild/gopeed-shandian-arm64 / -amd64，build_app.sh 按芯片打进 App
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
B="/Volumes/Jack Feng/DevData/ShandianBuild"
PROXY=http://127.0.0.1:7897
mkdir -p "$B"
GO_VERSION="go1.27.5"
GO_SHA256="fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0"
if [ ! -x "$B/go/bin/go" ] || [ "$("$B/go/bin/go" env GOVERSION 2>/dev/null || true)" != "$GO_VERSION" ]; then
  [ -d "$B/go" ] && mv "$B/go" ~/.Trash/"go-old-$(date +%s)"
  curl -sL -x $PROXY -o "$B/go.tgz" "https://go.dev/dl/${GO_VERSION}.darwin-arm64.tar.gz"
  echo "${GO_SHA256}  $B/go.tgz" | shasum -a 256 -c -
  tar xzf "$B/go.tgz" -C "$B" && mv "$B/go.tgz" ~/.Trash/
fi
if [ ! -d "$B/gopeed-src" ]; then
  git -c http.proxy=$PROXY clone -q --depth 1 --branch v1.9.3 https://github.com/GopeedLab/gopeed.git "$B/gopeed-src"
  git -C "$B/gopeed-src" apply "$ROOT/engine/shandian-gopeed-v1.9.3.patch"
fi
mkdir -p "$B/gopeed-src/cmd/web/dist" && echo '<!doctype html><title>Shandian engine</title>' > "$B/gopeed-src/cmd/web/dist/index.html"
cd "$B/gopeed-src"
# 必须开 CGO：不开时 anacrolix 用纯 Go 的 uTP（anacrolix/utp），连 uTP 用户很差，10-28 实测只剩 1 个连接、几十 KB/s；
# 开了用 libutp。本机命令行工具（CommandLineTools）的链接器和 SDK 版本对不上，改用移动硬盘上 Xcode 的工具链和 SDK
X="/Volumes/Jack Feng/DevData/Xcode-26.5.0.app/Contents/Developer"
[ -d "$X" ] || { echo "找不到 Xcode：$X"; exit 1; }
# M 芯片和 Intel 各编一份，分别打进两个安装包（合成通用二进制会让内核从 41 MB 翻倍到 85 MB）
for A in arm64 amd64; do
  CA=$([ $A = amd64 ] && echo x86_64 || echo arm64)
  DEVELOPER_DIR="$X" SDKROOT="$X/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" CC="clang -arch $CA" CXX="clang++ -arch $CA" \
    PATH="$X/Toolchains/XcodeDefault.xctoolchain/usr/bin:$B/go/bin:$PATH" GOPATH="$B/gopath" GOMODCACHE="$B/gopath/pkg/mod" \
    GOCACHE="$B/gocache" GOTOOLCHAIN=local GOFLAGS=-mod=mod HTTPS_PROXY=$PROXY CGO_ENABLED=1 GOOS=darwin GOARCH=$A \
    go build -tags web -trimpath -ldflags "-s -w" -o "$B/gopeed-shandian-$A" ./cmd/web
  [ "$(strings "$B/gopeed-shandian-$A" | grep -c go-libutp)" -gt 0 ] || { echo "$A 没编进 libutp，检查 CGO"; exit 1; }
done
lipo -info "$B/gopeed-shandian-arm64" "$B/gopeed-shandian-amd64"
echo "内核：$B/gopeed-shandian-arm64、$B/gopeed-shandian-amd64"
