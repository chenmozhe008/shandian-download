#!/usr/bin/env bash
# build_app.sh [run|package] —— 编译、打包成 dist/闪电全能下载.app（run 时顺便打开）
# ARCH=arm64|x86_64 指定芯片（默认本机）；本机以外的芯片只打包到 dist/<芯片>/，不会打开
set -euo pipefail
APP_NAME="闪电全能下载"; EXECUTABLE_NAME="Shandian"; BUNDLE_ID="io.github.chenmozhe008.shandian"; APP_VERSION="1.3.1-dev.1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
ARCH="${ARCH:-$(uname -m)}"
case "$ARCH" in arm64) GOARCH=arm64 ;; x86_64) GOARCH=amd64 ;; *) echo "ARCH 只能是 arm64 或 x86_64"; exit 1 ;; esac
ENGINE_BIN="${SHANDIAN_ENGINE_BIN:-${SHANDIAN_ENGINE_BUILD_DIR:-$HOME/Library/Caches/ShandianBuild}/gopeed-shandian-$GOARCH}"
if [[ ! -x "$ENGINE_BIN" ]]; then
  echo "找不到可执行的下载内核：${ENGINE_BIN}。请先运行 script/build_engine.sh 编译内核。" >&2
  exit 1
fi
if [[ "$ARCH" == "$(uname -m)" ]]; then APP="$ROOT/dist/$APP_NAME.app"; else APP="$ROOT/dist/$ARCH/$APP_NAME.app"; fi
APP="${SHANDIAN_BUILD_APP_PATH:-$APP}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-Apple Development}"
security find-identity -v -p codesigning 2>/dev/null | grep -q "$CODESIGN_IDENTITY" || CODESIGN_IDENTITY="-"

# 默认生成开发版；正式包必须明确指定，并从版本标签对应的干净源码构建。
check_changelog() {
  local file="$1" suffix="$2" heading
  heading="$(awk '/^## / { print; exit }' "$file")"
  case "$heading" in
    "## $APP_VERSION · "????-??-??"$suffix") ;;
    *) echo "$file 首节应为 ${APP_VERSION}，并使用对应的版本标记。" >&2; return 1 ;;
  esac
  if ! awk '/^## / { if (++sections == 2) exit } sections == 1 && /^- [^[:space:]]/ { notes++ } END { exit !notes }' "$file"; then
    echo "$file 的 $APP_VERSION 小节缺少更新内容。" >&2
    return 1
  fi
}

DEV_BUILD=1
if [[ "${SHANDIAN_RELEASE_BUILD:-0}" == "1" ]]; then
  if [[ -n "$(git status --porcelain 2>/dev/null)" ]] || ! git rev-parse -q --verify "refs/tags/v${APP_VERSION}^{commit}" >/dev/null || [[ "$(git rev-parse HEAD)" != "$(git rev-parse "refs/tags/v${APP_VERSION}^{commit}")" ]]; then
    echo "正式打包需要干净的工作区，以及指向当前提交的 v${APP_VERSION} 标签。" >&2
    exit 1
  fi
  # 只检查打进 App 的两份更新记录中的版本标题，正文说明和本机记录不参与。
  if ! awk '/^##[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+[[:space:]]/ && /(（开发版）|\(Development\))[[:space:]]*$/ { exit 1 }' "$ROOT/CHANGELOG.md" "$ROOT/CHANGELOG.en.md"; then
    echo "更新记录无法读取或仍含开发版标题，请先汇总中英文正式记录。" >&2
    exit 1
  fi
  check_changelog CHANGELOG.md ""
  check_changelog CHANGELOG.en.md ""
  DEV_BUILD=0
elif [[ "${1:-}" == "--install-dev" ]]; then
  if [[ ! "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+-dev\.[0-9]+$ ]]; then
    echo "开发版 APP_VERSION 必须符合 X.Y.Z-dev.N 规范（当前：${APP_VERSION}）。" >&2
    exit 1
  fi
  if git rev-parse -q --verify "refs/tags/v${APP_VERSION}^{commit}" >/dev/null; then
    echo "v${APP_VERSION} 已有正式版标签，请递增开发版版本号。" >&2
    exit 1
  fi
  if [[ -n "$(git status --porcelain -- browser-extension/ ':!browser-extension/manifest.json' 2>/dev/null)" ]]; then
    head_ext_ver=$(git show HEAD:browser-extension/manifest.json 2>/dev/null | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
    cur_ext_ver=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' browser-extension/manifest.json | head -1)
    if [[ -n "$head_ext_ver" && "$head_ext_ver" == "$cur_ext_ver" ]]; then
      echo "检测到 browser-extension/ 有改动，请先递增 browser-extension/manifest.json 版本号（当前仍为 ${cur_ext_ver}）。" >&2
      exit 1
    fi
  fi
  check_changelog CHANGELOG.md "（开发版）"
fi

CHECK="$ROOT/script/components.py"
COMPONENT_ARGS=(--binary "$ENGINE_BIN" --arch "$GOARCH")
if [[ "$DEV_BUILD" == 0 ]]; then
  [[ -n "${SHANDIAN_COMPONENT_REVIEW:-}" ]] || { echo "请先完成正式发版上游核验。"; exit 1; }
  COMPONENT_ARGS+=(--release --review "$SHANDIAN_COMPONENT_REVIEW")
fi
python3 "$CHECK" check "${COMPONENT_ARGS[@]}"

if [[ -f "$HOME/Coding/tools/mac-app-workflow/require-xcode.sh" ]]; then
  source "$HOME/Coding/tools/mac-app-workflow/require-xcode.sh"
fi

TRIPLE="$ARCH-apple-macosx14.0"
# 有外层沙箱（如编辑器内置终端）时 sandbox-exec 无法嵌套，可传 SWIFT_FLAGS=--disable-sandbox
SWIFT_FLAGS="${SWIFT_FLAGS:-}"
swift build -c release --triple "$TRIPLE" $SWIFT_FLAGS
BIN="$(swift build -c release --triple "$TRIPLE" --show-bin-path $SWIFT_FLAGS)/$EXECUTABLE_NAME"

# 图标：AppIcon-source.png 更新过才重做 icns
ICNS="$ROOT/Resources/AppIcon.icns"
if [[ ! -f "$ICNS" || "$ROOT/Resources/AppIcon-source.png" -nt "$ICNS" ]]; then
  SET="$ROOT/tmp/AppIcon.iconset"; rm -rf "$SET"; mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$ROOT/Resources/AppIcon-source.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$ROOT/Resources/AppIcon-source.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o "$ICNS"; rm -rf "$SET"
fi

# 固定官方目录版：首次打包下载并校验，安装包自带，运行时仍可后台更新。
YTDLP_VERSION=$(python3 "$CHECK" read yt-dlp.version)
YTDLP_SHA256=$(python3 "$CHECK" read yt-dlp.zipSHA256)
YTDLP_CACHE="$ROOT/tmp/yt-dlp-$YTDLP_VERSION"
YTDLP_ZIP="$YTDLP_CACHE/yt-dlp_macos.zip"
mkdir -p "$YTDLP_CACHE"
if [[ ! -f "$YTDLP_ZIP" ]] || ! printf '%s  %s\n' "$YTDLP_SHA256" "$YTDLP_ZIP" | shasum -a 256 -c >/dev/null 2>&1; then
  curl -fL --retry 2 -o "$YTDLP_ZIP" "https://github.com/yt-dlp/yt-dlp/releases/download/$YTDLP_VERSION/yt-dlp_macos.zip"
fi
printf '%s  %s\n' "$YTDLP_SHA256" "$YTDLP_ZIP" | shasum -a 256 -c >/dev/null

rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$EXECUTABLE_NAME"
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/CHANGELOG.md" "$ROOT/CHANGELOG.en.md" "$APP/Contents/Resources/"  # 「关于 → 更新记录」直接读它，英文界面读 .en
cp "$ROOT/Resources/done.wav" "$ROOT/Resources/subtitle-done.wav" "$APP/Contents/Resources/"  # 下载完成 / 字幕翻译完成
cp -R "$ROOT/browser-extension" "$APP/Contents/Resources/BrowserExtension"  # 启动时拷到 Application Support（浏览器认固定路径）
ditto -x -k "$YTDLP_ZIP" "$APP/Contents/Resources/yt-dlp_macos"
test -x "$APP/Contents/Resources/yt-dlp_macos/yt-dlp_macos"
printf '%s\n' "$YTDLP_VERSION" > "$APP/Contents/Resources/yt-dlp-version.txt"
# 打过补丁的内核（script/build_engine.sh 编出来的）；App 启动时发现和本机装的不一样就换上
cp "$ENGINE_BIN" "$APP/Contents/Resources/gopeed"
cp -R "$ROOT/Resources/en.lproj" "$APP/Contents/Resources/en.lproj"
# 中文表由英文表的键生成（键 = 值）：中文包要是空的，系统会退回开发语言英文，界面就中英混排
ZH_LPROJ="$APP/Contents/Resources/zh-Hans.lproj"; mkdir -p "$ZH_LPROJ"
sed -E 's/^("([^"\\]|\\.)*")[[:space:]]*=.*;$/\1 = \1;/' "$ROOT/Resources/en.lproj/Localizable.strings" > "$ZH_LPROJ/Localizable.strings"
plutil -lint -s "$ZH_LPROJ/Localizable.strings"
printf '"CFBundleName" = "%s";\n"CFBundleDisplayName" = "%s";\n' "$APP_NAME" "$APP_NAME" > "$ZH_LPROJ/InfoPlist.strings"
# 隐私授权框里的说明（中文）；不写这段系统只给一句干巴巴的「想访问下载文件夹中的文件」
cat >> "$ZH_LPROJ/InfoPlist.strings" <<'STRINGS'
"NSDownloadsFolderUsageDescription" = "闪电要读「下载」里的任务文件夹，才能显示交给迅雷的那些任务的进度。";
"NSDesktopFolderUsageDescription" = "只有当你把下载保存到「桌面」时，闪电才会用到这个文件夹。";
"NSDocumentsFolderUsageDescription" = "只有当你把下载保存到「文稿」时，闪电才会用到这个文件夹。";
"NSRemovableVolumesUsageDescription" = "只有当你把下载目录设在移动硬盘上时，闪电才会读到它。";
"NSNetworkVolumesUsageDescription" = "只有当你把下载目录设在网络磁盘上时，闪电才会读到它。";
STRINGS
# 强调色（琥珀）：侧栏选中行、按钮等系统控件跟随它；SwiftPM 不编译 xcassets，这里用 actool 单独编
# actool 必须写一份 partial Info.plist，但下面的 Info.plist 是手写的、用不到它：写到系统临时目录，用完删掉
ASSETS_PLIST="$(mktemp -t shandian-assets).plist"
xcrun actool "$ROOT/Resources/Assets.xcassets" --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 14.0 --accent-color AccentColor --output-partial-info-plist "$ASSETS_PLIST" >/dev/null
rm -f "$ASSETS_PLIST" "${ASSETS_PLIST%.plist}"
BUILD_NUMBER="314"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
  <key>CFBundleExecutable</key><string>$EXECUTABLE_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>NSAccentColorName</key><string>AccentColor</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>SDDevBuild</key><string>$DEV_BUILD</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Shandian reads tasks inside your Downloads folder to show the progress of downloads it handed to Thunder.</string>
  <key>NSDesktopFolderUsageDescription</key><string>Shandian only touches the Desktop for downloads you choose to save there.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>Shandian only touches Documents for downloads you choose to save there.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>Shandian only touches external drives that hold download folders you picked.</string>
  <key>NSNetworkVolumesUsageDescription</key><string>Shandian only touches network volumes that hold download folders you picked.</string>
  <key>CFBundleURLTypes</key><array>
    <dict><key>CFBundleURLName</key><string>磁力链接</string><key>CFBundleURLSchemes</key><array><string>magnet</string></array></dict>
    <dict><key>CFBundleURLName</key><string>ed2k 链接</string><key>CFBundleURLSchemes</key><array><string>ed2k</string></array></dict>
    <dict><key>CFBundleURLName</key><string>闪电全能下载</string><key>CFBundleURLSchemes</key><array><string>shandian</string></array></dict>
  </array>
  <key>CFBundleDocumentTypes</key><array>
    <dict><key>CFBundleTypeName</key><string>BitTorrent 种子</string><key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>org.bittorrent.torrent</string></array>
      <key>CFBundleTypeExtensions</key><array><string>torrent</string></array></dict>
  </array>
</dict></plist>
PLIST
# 从已生成的 Info.plist 读取实际版本和构建号，不再维护第二处版本。
python3 "$CHECK" bundle "${COMPONENT_ARGS[@]}" --resources "$APP/Contents/Resources"
# 给 AI 工具用的 MCP 服务，先于 App 本身签名
cp "$(dirname "$BIN")/ShandianMCP" "$APP/Contents/MacOS/shandian-mcp"
# 签名前仅从成品副本去除调试映射，防止源码所在的个人目录进入转发包。编译目录保留原始符号。
/usr/bin/strip -S "$APP/Contents/MacOS/$EXECUTABLE_NAME" "$APP/Contents/MacOS/shandian-mcp"
# SwiftPM 可能把开发机 Xcode 的绝对工具链路径写进成品，只移除这类构建路径。
for executable in "$APP/Contents/MacOS/$EXECUTABLE_NAME" "$APP/Contents/MacOS/shandian-mcp"; do
  while IFS= read -r rpath; do
    case "$rpath" in
      /*/Contents/Developer/Toolchains/*.xctoolchain/usr/lib/swift*/macosx)
        /usr/bin/install_name_tool -delete_rpath "$rpath" "$executable" ;;
    esac
  done < <(/usr/bin/otool -l "$executable" | awk '/cmd LC_RPATH$/ {getline; getline; sub(/^ *path /,""); sub(/ \(offset [0-9]+\)$/,""); print}')
done
codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID.mcp" --timestamp=none "$APP/Contents/MacOS/shandian-mcp"
# 内核和 yt-dlp 原来是 ad-hoc 签名（identifier 是 a.out）：系统隐私授权把这种程序当「没身份的陌生人」，
# 换成同一张证书签，身份跟着 App 走，读「下载」的授权才可能沿用（11-15 老弹授权框的诱因之一）
codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID.engine" --timestamp=none "$APP/Contents/Resources/gopeed"
codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID.ytdlp" --timestamp=none "$APP/Contents/Resources/yt-dlp_macos/yt-dlp_macos"
codesign --force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID" --timestamp=none "$APP"
codesign --verify --strict "$APP"
echo "打包完成：$APP"
lipo -info "$APP/Contents/MacOS/$EXECUTABLE_NAME" "$APP/Contents/Resources/gopeed"

# 收尾：只留当前这版的产物，其余移进废纸篓（11-15 用户定：每发一版留几百兆受不了）。
# 移之前必须先注销 LaunchServices —— 废纸篓里的同名 App 会和已装的抢同一个 bundle id，
# 「交给迅雷」时可能启动到旧包，辅助功能授权也就永远对不上（11-15 踩过这个坑）。
cleanup_previous_outputs() {
  local trash="$HOME/.Trash"
  local lsr="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  local cur; cur="$(cd "$(dirname "$APP")" && pwd)"
  local base rel keep d app name
  for base in "$ROOT/output/dev" "$ROOT/output/release"; do
    [[ -d "$base" ]] || continue
    if [[ "$cur" == "$base"/* ]]; then
      rel="${cur#"$base"/}"
      keep="$base/${rel%%/*}"   # 同一个版本目录整体保留（正式包有 AppleSilicon / Intel 两个子目录）
    else
      keep="$(ls -1dt "$base"/*/ 2>/dev/null | head -1 || true)"
      keep="${keep%/}"
    fi
    for d in "$base"/*; do
      [[ -d "$d" ]] || continue
      [[ "$d" == "$keep" ]] && continue
      for app in "$d"/*.app "$d"/*/*.app; do
        [[ -e "$app" ]] && { "$lsr" -u "$app" >/dev/null 2>&1 || true; }
      done
      name="闪电构建-$(basename "$base")-$(basename "$d")-$(date +%Y%m%d%H%M%S)"
      mv "$d" "$trash/$name" 2>/dev/null && echo "已把上一版产物移入废纸篓：${d#"$ROOT"/}"
    done
  done
  # 用自定义路径构建时 dist 会一直是旧的，一并清掉
  if [[ "$cur" != "$ROOT/dist"* && -d "$ROOT/dist" ]]; then
    while IFS= read -r app; do "$lsr" -u "$app" >/dev/null 2>&1 || true; done \
      < <(find "$ROOT/dist" -maxdepth 3 -name "*.app" -type d 2>/dev/null)
    mv "$ROOT/dist" "$trash/闪电构建-dist-$(date +%Y%m%d%H%M%S)" 2>/dev/null && echo "已把旧 dist 移入废纸篓"
  fi
}
cleanup_previous_outputs
if [[ "${1:-run}" == "--install-dev" ]]; then
  [[ "$DEV_BUILD" == 1 && "$ARCH" == "$(uname -m)" ]] || { echo '只能安装本机架构的开发构建。' >&2; exit 1; }
  "$HOME/Coding/tools/mac-app-workflow/install-dev.sh" shandian "$APP"
fi
if [[ "${1:-run}" == "run" && "$ARCH" == "$(uname -m)" ]]; then pkill -x "$EXECUTABLE_NAME" 2>/dev/null || true; sleep 0.5; open -n "$APP"; fi
