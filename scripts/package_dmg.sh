#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

SKIP_BUILD=0
if [ "${1:-}" = "--skip-build" ]; then
    SKIP_BUILD=1
fi

APP_DIR="$ROOT_DIR/dist/YuanFTP.app"
if [ "$SKIP_BUILD" -eq 0 ] || [ ! -d "$APP_DIR" ]; then
    "$ROOT_DIR/scripts/package_app.sh"
fi

VERSION="$(defaults read "$APP_DIR/Contents/Info.plist" CFBundleShortVersionString)"
DMG_NAME="YuanFTP-${VERSION}-arm64.dmg"
DMG_PATH="$ROOT_DIR/dist/${DMG_NAME}"
SHA_PATH="${DMG_PATH}.sha256"
STAGING_DIR="$ROOT_DIR/build/dmg_staging"
MOUNT_DIR=""

cleanup() {
    if [ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ]; then
        hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
        rmdir "$MOUNT_DIR" 2>/dev/null || true
    fi
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

echo "==> Preparing DMG staging directory..."
shopt -s nullglob
for vol in "/Volumes/YuanFTP ${VERSION}" /Volumes/YuanFTP*; do
    if [ -d "$vol" ]; then
        hdiutil detach "$vol" -quiet 2>/dev/null || hdiutil detach "$vol" -force -quiet 2>/dev/null || true
    fi
done
shopt -u nullglob
rm -rf "$STAGING_DIR" "$DMG_PATH" "$SHA_PATH"
rm -f "$ROOT_DIR"/dist/YuanFTP-*-arm64.dmg "$ROOT_DIR"/dist/YuanFTP-*-arm64.dmg.sha256
mkdir -p "$STAGING_DIR" "$ROOT_DIR/dist"

ditto "$APP_DIR" "$STAGING_DIR/YuanFTP.app"
ln -s /Applications "$STAGING_DIR/Applications"

cat > "$STAGING_DIR/安装说明.txt" <<EOF
YuanFTP v${VERSION} (Apple Silicon) 安装说明
========================================

一、系统要求
- Apple Silicon Mac（M1 / M2 / M3 / M4 系列芯片）
- macOS 14.0（Sonoma）及更高版本
- 内置全部运行库（libssh2 / OpenSSL 3），无需安装 Homebrew 或任何依赖

二、安装方法
1. 将本窗口中的 YuanFTP.app 拖入 Applications（应用程序）文件夹。
2. 在「应用程序」或启动台中打开 YuanFTP。

三、首次打开提示说明（无付费 Apple Developer ID 公证）
本软件采用本地签名，通过微信 / QQ / 网盘 / 浏览器下载后，macOS 可能会附加隔离属性并弹出安全提示：

方式一（图形界面）：
- 右键点击「应用程序」中的 YuanFTP.app，选择「打开」，再点确认；
- 若提示无法验证开发者，请打开「系统设置 → 隐私与安全性」，拉到下方点击「仍要打开」。

方式二（如 macOS 15+ 提示“已损坏，无法打开”）：
- 打开「终端」，执行下面一行命令后再双击打开即可：
  xattr -cr /Applications/YuanFTP.app

四、许可与主页
- 本软件采用 MITNC-1.0 协议授权，仅限非商业正常使用，严禁二次开发与商用。
- 个人主页：https://www.qianyujinyuan.top/

----------------------------------------
YuanFTP v${VERSION} (Apple Silicon) Installation Guide
----------------------------------------
Requirements: Apple Silicon Mac (M1/M2/M3/M4), macOS 14.0+. No external dependencies required.
Install: Drag YuanFTP.app into the Applications folder.
First launch: Because this build is ad-hoc signed without Apple notarization, macOS may block it.
- Right-click YuanFTP.app -> Open (or System Settings -> Privacy & Security -> Open Anyway).
- If macOS reports the app is "damaged", run in Terminal:
  xattr -cr /Applications/YuanFTP.app
License: MITNC-1.0 (Non-commercial use only; no derivative works or commercial use).
Homepage: https://www.qianyujinyuan.top/
EOF

echo "==> Building compressed DMG: $DMG_PATH"
hdiutil create \
    -volname "YuanFTP ${VERSION}" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"

echo "==> Generating SHA-256 checksum..."
(
    cd "$ROOT_DIR/dist"
    shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256"
)

echo "==> Verifying DMG integrity..."
hdiutil verify "$DMG_PATH"

MOUNT_DIR="$(mktemp -d)"
hdiutil attach "$DMG_PATH" -readonly -nobrowse -mountpoint "$MOUNT_DIR" -quiet

MOUNTED_APP="$MOUNT_DIR/YuanFTP.app"
echo "==> Verifying mounted app signature and portability..."
codesign --verify --deep --strict "$MOUNTED_APP"

for bin in \
    "$MOUNTED_APP/Contents/MacOS/YuanFTP" \
    "$MOUNTED_APP/Contents/Frameworks/libcrypto.3.dylib" \
    "$MOUNTED_APP/Contents/Frameworks/libssl.3.dylib" \
    "$MOUNTED_APP/Contents/Frameworks/libssh2.1.dylib"; do
    echo "--- $(basename "$bin") ---"
    vtool -show-build "$bin" | grep -E "platform|minos|sdk"
    if otool -L "$bin" | grep -qi "/opt/homebrew"; then
        echo "ERROR: Found /opt/homebrew reference in $bin" >&2
        exit 1
    fi
done

echo "==> DMG ready:"
ls -lh "$DMG_PATH" "$SHA_PATH"
cat "$SHA_PATH"
echo "SUCCESS: $DMG_PATH verified and ready to share."
