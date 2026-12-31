#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building YuanFTP (arm64 release)..."
if [ -z "${SDKROOT:-}" ]; then
    if [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
        export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    else
        export SDKROOT="$(xcrun --show-sdk-path)"
    fi
fi
SDK_VERSION="$(xcrun --sdk "$SDKROOT" --show-sdk-version)"
echo "==> Using SDKROOT=$SDKROOT (SDK $SDK_VERSION)"
swift build -c release --arch arm64

BIN_SRC="$(swift build -c release --arch arm64 --show-bin-path)/YuanFTP"
if [ ! -f "$BIN_SRC" ]; then
    BIN_SRC="$ROOT_DIR/.build/arm64-apple-macosx/release/YuanFTP"
fi

APP_DIR="$ROOT_DIR/dist/YuanFTP.app"
CONTENTS="$APP_DIR/Contents"
MACOS="$CONTENTS/MacOS"
FRAMEWORKS="$CONTENTS/Frameworks"
RESOURCES="$CONTENTS/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS" "$FRAMEWORKS" "$RESOURCES"

cp "$BIN_SRC" "$MACOS/YuanFTP"
chmod +x "$MACOS/YuanFTP"

echo "==> Generating AppIcon.icns..."
ICONSET_DIR="$ROOT_DIR/build/YuanFTP.iconset"
mkdir -p "$ROOT_DIR/build"
swift "$ROOT_DIR/scripts/generate_icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES/AppIcon.icns"

echo "==> Bundling and relinking dylibs (libssh2, libssl, libcrypto)..."
LIBSSH2_SRC="/opt/homebrew/opt/libssh2/lib/libssh2.1.dylib"
LIBSSL_SRC="/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib"
LIBCRYPTO_SRC="/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib"

cp -L "$LIBSSH2_SRC" "$FRAMEWORKS/libssh2.1.dylib"
cp -L "$LIBSSL_SRC" "$FRAMEWORKS/libssl.3.dylib"
cp -L "$LIBCRYPTO_SRC" "$FRAMEWORKS/libcrypto.3.dylib"
chmod 755 "$FRAMEWORKS/"*.dylib

install_name_tool -id "@executable_path/../Frameworks/libssh2.1.dylib" "$FRAMEWORKS/libssh2.1.dylib"
install_name_tool -id "@executable_path/../Frameworks/libssl.3.dylib" "$FRAMEWORKS/libssl.3.dylib"
install_name_tool -id "@executable_path/../Frameworks/libcrypto.3.dylib" "$FRAMEWORKS/libcrypto.3.dylib"

# Rewrite internal Homebrew refs inside libssh2.1.dylib & libssl.3.dylib
for dylib in "$FRAMEWORKS/libssh2.1.dylib" "$FRAMEWORKS/libssl.3.dylib" "$FRAMEWORKS/libcrypto.3.dylib"; do
    while IFS= read -r dep; do
        case "$dep" in
            *libssl.3.dylib)
                install_name_tool -change "$dep" "@executable_path/../Frameworks/libssl.3.dylib" "$dylib"
                ;;
            *libcrypto.3.dylib)
                install_name_tool -change "$dep" "@executable_path/../Frameworks/libcrypto.3.dylib" "$dylib"
                ;;
            *libssh2.1.dylib)
                install_name_tool -change "$dep" "@executable_path/../Frameworks/libssh2.1.dylib" "$dylib"
                ;;
        esac
    done < <(otool -L "$dylib" | tail -n +2 | awk '{print $1}')
done

# Rewrite main executable dylib references
while IFS= read -r dep; do
    case "$dep" in
        *libssh2.1.dylib|*libssh2.dylib)
            install_name_tool -change "$dep" "@executable_path/../Frameworks/libssh2.1.dylib" "$MACOS/YuanFTP"
            ;;
        *libssl.3.dylib|*libssl.dylib)
            install_name_tool -change "$dep" "@executable_path/../Frameworks/libssl.3.dylib" "$MACOS/YuanFTP"
            ;;
        *libcrypto.3.dylib|*libcrypto.dylib)
            install_name_tool -change "$dep" "@executable_path/../Frameworks/libcrypto.3.dylib" "$MACOS/YuanFTP"
            ;;
    esac
done < <(otool -L "$MACOS/YuanFTP" | tail -n +2 | awk '{print $1}')

echo "==> Normalizing dylib minimum macOS version to 14.0..."
for dylib in "$FRAMEWORKS/libcrypto.3.dylib" "$FRAMEWORKS/libssl.3.dylib" "$FRAMEWORKS/libssh2.1.dylib"; do
    vtool -set-build-version macos 14.0 14.0 -replace -output "${dylib}.tmp" "$dylib"
    mv "${dylib}.tmp" "$dylib"
    chmod 755 "$dylib"
done

echo "==> Setting main executable SDK version to $SDK_VERSION (preserving minos 14.0)..."
vtool -set-build-version macos 14.0 "$SDK_VERSION" -replace -output "${MACOS}/YuanFTP.tmp" "$MACOS/YuanFTP"
mv "${MACOS}/YuanFTP.tmp" "$MACOS/YuanFTP"
chmod 755 "$MACOS/YuanFTP"

echo "==> Removing machine-local Developer/Xcode/Homebrew rpaths..."
while IFS= read -r rpath; do
    case "$rpath" in
        /Library/Developer/*|/Applications/Xcode*|/opt/homebrew/*)
            install_name_tool -delete_rpath "$rpath" "$MACOS/YuanFTP"
            ;;
    esac
done < <(otool -l "$MACOS/YuanFTP" | awk '/cmd LC_RPATH/{f=1; next} f && /^[[:space:]]*path /{sub(/^[[:space:]]*path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print; f=0}')

cp "$ROOT_DIR/LICENSE" "$RESOURCES/LICENSE"
cp "$ROOT_DIR/PRIVACY.md" "$RESOURCES/PRIVACY.md"
cp "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$RESOURCES/THIRD_PARTY_NOTICES.md"

echo "==> Writing Info.plist..."
cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>YuanFTP</string>
    <key>CFBundleDisplayName</key>
    <string>YuanFTP</string>
    <key>CFBundleExecutable</key>
    <string>YuanFTP</string>
    <key>CFBundleIdentifier</key>
    <string>com.yuanftp.macos</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.2.10</string>
    <key>CFBundleVersion</key>
    <string>130</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 qianyujinyuan (https://www.qianyujinyuan.top/). All Rights Reserved.</string>
</dict>
</plist>
PLIST

echo "==> Ad-hoc signing Frameworks and YuanFTP.app..."
codesign --force --sign - "$FRAMEWORKS/libcrypto.3.dylib"
codesign --force --sign - "$FRAMEWORKS/libssl.3.dylib"
codesign --force --sign - "$FRAMEWORKS/libssh2.1.dylib"
codesign --force --deep --sign - "$APP_DIR"

echo "==> Verification:"
file "$MACOS/YuanFTP"
otool -L "$MACOS/YuanFTP"
echo "--- Frameworks ---"
otool -L "$FRAMEWORKS/libssh2.1.dylib" "$FRAMEWORKS/libssl.3.dylib" "$FRAMEWORKS/libcrypto.3.dylib"
echo "--- Build Versions & Portability ---"
for bin in "$MACOS/YuanFTP" "$FRAMEWORKS/libssh2.1.dylib" "$FRAMEWORKS/libssl.3.dylib" "$FRAMEWORKS/libcrypto.3.dylib"; do
    echo "[$bin]"
    vtool -show-build "$bin" | grep -E "platform|minos|sdk"
    if otool -L "$bin" | grep -qi "/opt/homebrew"; then
        echo "ERROR: Found /opt/homebrew reference in $bin" >&2
        exit 1
    fi
done
MAIN_BUILD_INFO="$(vtool -show-build "$MACOS/YuanFTP")"
if ! grep -q "minos 14.0" <<< "$MAIN_BUILD_INFO" || ! grep -q "sdk $SDK_VERSION" <<< "$MAIN_BUILD_INFO"; then
    echo "ERROR: Expected minos 14.0 and sdk $SDK_VERSION on $MACOS/YuanFTP" >&2
    echo "$MAIN_BUILD_INFO" >&2
    exit 1
fi
codesign --verify --deep --strict "$APP_DIR"
du -sh "$APP_DIR"
echo "SUCCESS: $APP_DIR is ready."
