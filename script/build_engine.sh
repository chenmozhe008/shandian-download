#!/bin/bash
# 编译打过补丁的 Gopeed 内核（闪电全能下载用）。补丁：engine/shandian-gopeed-v1.9.3.patch
#   - BT 块完成记录落盘 + 不用 .part 文件：重启内核不再整片重新校验
#   - 全局下载限速（BT 和直链共用，配置 extra.shandianDownloadLimit，KB/s）
#   - PUT /api/v1/tasks/{id}/stream：边下边播（按播放顺序下）
# Go 工具链、源码和双架构产物放在独立的 SHANDIAN_ENGINE_BUILD_DIR，不修改系统工具链。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
B="${SHANDIAN_ENGINE_BUILD_DIR:-$HOME/Library/Caches/ShandianBuild}"
mkdir -p "$B"
CHECK="$ROOT/script/components.py"
GO_VERSION=$(python3 "$CHECK" read gopeed.toolchain)
GO_SHA256=$(python3 "$CHECK" read gopeed.goArchiveSHA256)
TAG=$(python3 "$CHECK" read gopeed.tag)
REV=$(python3 "$CHECK" read gopeed.commit)
PATCH=$(python3 "$CHECK" read gopeed.patch)
PATCH_SHA=$(python3 "$CHECK" read gopeed.patchSHA256)
SRC="$B/verified-$REV-$PATCH_SHA"
if [ -e "$B/go" ] || [ -L "$B/go" ]; then
  [[ ! -L "$B/go" && -x "$B/go/bin/go" && "$(GOTOOLCHAIN=local "$B/go/bin/go" env GOVERSION)" == "$GO_VERSION" ]] ||
    { echo "构建目录内的 Go 工具链与锁不匹配，请指定新的 SHANDIAN_ENGINE_BUILD_DIR。"; exit 1; }
else
  [[ "$(uname -m)" == arm64 ]] || { echo '当前锁定的 Go 编译工具链要求 Apple 芯片主机，可为两种芯片交叉编译。'; exit 1; }
  work=$(mktemp -d "$B/.toolchain-XXXXXXXX")
  curl -q -fsSL --proto '=https' --proto-redir '=https' -o "$work/go.tgz" "https://go.dev/dl/${GO_VERSION}.darwin-arm64.tar.gz"
  (cd "$work" && printf '%s  go.tgz\n' "$GO_SHA256" | shasum -a 256 -c -)
  tar xzf "$work/go.tgz" -C "$work"
  mv "$work/go" "$B/go"
  rm "$work/go.tgz"
  rmdir "$work"
fi
# 更换上游或补丁时用新目录，保留上次可回滚源和二进制；旧缓存绝不二次叠补丁。
if [ ! -d "$SRC" ]; then
  tmp=$(mktemp -d "$B/.source-XXXXXXXX")
  git clone -q --depth 1 --branch "$TAG" https://github.com/GopeedLab/gopeed.git "$tmp/repo"
  [[ "$(git -C "$tmp/repo" rev-parse HEAD)" == "$REV" ]] || { echo '上游标签与锁定提交不符'; exit 1; }
  # 分步登记本次新文件，避免部分 Git 版本在 apply --intent-to-add 时丢失其余索引。
  git -C "$tmp/repo" apply "$ROOT/engine/$PATCH"
  git -C "$tmp/repo" add --intent-to-add -- .
  mkdir -p "$tmp/repo/cmd/web/dist"
  echo '<!doctype html><title>Shandian engine</title>' > "$tmp/repo/cmd/web/dist/index.html"
  python3 "$CHECK" source --source "$tmp/repo"
  mv "$tmp/repo" "$SRC"
  rmdir "$tmp"
fi
python3 "$CHECK" source --source "$SRC"
OUT=$(mktemp -d "$B/.fresh-XXXXXXXX")
cd "$SRC"
# 必须开 CGO：不开时 anacrolix 用纯 Go 的 uTP（anacrolix/utp），连 uTP 用户很差，10-28 实测只剩 1 个连接、几十 KB/s；
# 使用与 Xcode 匹配的完整 SDK 和链接器，不写死某台设备的路径。
X="${DEVELOPER_DIR:-$(xcode-select -p)}"
[ -d "$X/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" ] || { echo "请用 DEVELOPER_DIR 选择完整的 Xcode。"; exit 1; }
# M 芯片和 Intel 各编一份，分别打进两个安装包（合成通用二进制会让内核从 41 MB 翻倍到 85 MB）
# 仅设置 MACOSX_DEPLOYMENT_TARGET 不足以区分旧 CGO 编译缓存。
# 把目标写入编译器与链接参数，使原生对象、最终内核都以 macOS 14 为最低版本。
MIN_FLAG="-mmacosx-version-min=14.0"
for A in arm64 amd64; do
  CA=$([ $A = amd64 ] && echo x86_64 || echo arm64)
  DEVELOPER_DIR="$X" SDKROOT="$X/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" CC="clang -arch $CA" CXX="clang++ -arch $CA" MACOSX_DEPLOYMENT_TARGET=14.0 \
    CGO_CFLAGS="-O2 -g $MIN_FLAG" CGO_CXXFLAGS="-O2 -g $MIN_FLAG" CGO_LDFLAGS="-O2 -g $MIN_FLAG" \
    PATH="$X/Toolchains/XcodeDefault.xctoolchain/usr/bin:$B/go/bin:$PATH" GOPATH="$B/gopath" GOMODCACHE="$B/gopath/pkg/mod" \
    GOCACHE="$B/gocache" GOTOOLCHAIN=local GOFLAGS="-mod=readonly -p=1" CGO_ENABLED=1 GOOS=darwin GOARCH=$A \
    go build -tags web -trimpath -ldflags "-s -w" -o "$OUT/gopeed-shandian-$A" ./cmd/web 2>&1 | tee "$OUT/$A.log"
  if grep -Eiq 'ld: warning:|built for newer|warning:.*deployment target' "$OUT/$A.log"; then
    echo "存在链接兼容性警告，停止为 $A 生成内核凭据。" >&2; exit 1
  fi
  if ! /usr/bin/otool -l "$OUT/gopeed-shandian-$A" | awk '
    $1=="cmd" { version = ($2=="LC_BUILD_VERSION") }
    version && $1=="minos" { seen++; if ($2 != "14.0" && $2 != "14.0.0") bad=1 }
    END { exit (seen != 1 || bad) }'; then
    echo "内核最低系统版本不是预期的 macOS 14.0，停止构建。" >&2; exit 1
  fi
  python3 "$CHECK" record --source "$SRC" --go "$B/go/bin/go" --arch "$A" --binary "$OUT/gopeed-shandian-$A"
  python3 "$CHECK" check --arch "$A" --binary "$OUT/gopeed-shandian-$A"
  echo "已核验 $A 内核的版本来源、最低系统与构建凭据"
done
lipo -info "$OUT/gopeed-shandian-arm64" "$OUT/gopeed-shandian-amd64"
# 双架构全部通过才切换；旧文件放同盘唯一的新备份目录，不覆盖或删除历史构建。
BACKUP=$(mktemp -d "$B/.prior-engine-XXXXXXXX")
for A in arm64 amd64; do
  for suffix in "" ".build.json"; do
    name="gopeed-shandian-$A$suffix"
    if [[ -f "$B/$name" ]]; then cp -p "$B/$name" "$BACKUP/$name"; fi
  done
done
for A in arm64 amd64; do
  name="gopeed-shandian-$A"
  mv "$OUT/$A.log" "$BACKUP/build-$A.log"
  mv -f "$OUT/$name.build.json" "$B/$name.build.json"
  mv -f "$OUT/$name" "$B/$name"
done
rmdir "$OUT"
echo "内核已核验；上轮内核备份：$BACKUP"
