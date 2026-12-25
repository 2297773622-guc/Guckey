#!/bin/bash
# 构建 universal(arm64 + x86_64) release → .app bundle → 签名 → 压缩 DMG
#
# 用法：
#   BETA_SUFFIX=beta.1 ./Scripts/package_dmg.sh
#   SIGN_IDENTITY="Developer ID Application: 顾初 (TEAMID)" HARDENED_RUNTIME=1 RELEASE_MODE=1 ./Scripts/package_dmg.sh
#   OUTPUT_DIR=/path/to/output ./Scripts/package_dmg.sh
#
# Beta 默认允许 Apple Development / ad-hoc；RELEASE_MODE=1 时强制 Developer ID、
# hardened runtime、trusted timestamp、notarization 与 staple，任何一步失败都会终止。

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-$(cd "$PROJECT_DIR/.." && pwd)}"
APP_NAME="Guckey.app"
STAGING="$OUTPUT_DIR/dist"
APP="$STAGING/$APP_NAME"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PROJECT_DIR/Resources/Info.plist")"
BETA_SUFFIX="${BETA_SUFFIX:-}"
RELEASE_MODE="${RELEASE_MODE:-0}"
HARDENED_RUNTIME="${HARDENED_RUNTIME:-0}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Apple Development: 2297773622@qq.com (BYLFLH4V4P)}"

if [[ -n "$BETA_SUFFIX" ]]; then
    if [[ ! "$BETA_SUFFIX" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "❌ BETA_SUFFIX 只能包含字母、数字、点、下划线和连字符" >&2
        exit 1
    fi
    [[ "$BETA_SUFFIX" == -* ]] || BETA_SUFFIX="-$BETA_SUFFIX"
fi
DMG="$OUTPUT_DIR/Guckey-${VERSION}${BETA_SUFFIX}.dmg"

TIMESTAMP_FLAG="--timestamp=none"
if [[ "$RELEASE_MODE" == "1" ]]; then
    TIMESTAMP_FLAG="--timestamp"
    [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]] || {
        echo "❌ RELEASE_MODE=1 必须使用 Developer ID Application 证书" >&2
        exit 1
    }
    [[ "$HARDENED_RUNTIME" == "1" ]] || {
        echo "❌ RELEASE_MODE=1 必须设置 HARDENED_RUNTIME=1" >&2
        exit 1
    }
    if [[ -z "${NOTARYTOOL_PROFILE:-}" ]]; then
        [[ -n "${APPLE_ID:-}" && -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" && -n "${APPLE_TEAM_ID:-}" ]] || {
            echo "❌ RELEASE_MODE=1 需要 NOTARYTOOL_PROFILE，或 APPLE_ID / APPLE_APP_SPECIFIC_PASSWORD / APPLE_TEAM_ID" >&2
            exit 1
        }
    fi
fi

verify_universal() {
    local binary="$1"
    lipo "$binary" -verify_arch arm64 x86_64
}

verify_signature() {
    local target="$1"
    codesign --verify --deep --strict "$target"
}

sign_shallow() {
    codesign --force --sign "$IDENTITY" "$TIMESTAMP_FLAG" "$1"
}

sign_deep() {
    if [[ "$HARDENED_RUNTIME" == "1" ]]; then
        codesign --force --deep --sign "$IDENTITY" "$TIMESTAMP_FLAG" --options runtime "$1"
    else
        codesign --force --deep --sign "$IDENTITY" "$TIMESTAMP_FLAG" "$1"
    fi
}

echo "==> 1/6 构建 universal release"
swift build --package-path "$PROJECT_DIR" -c release --arch arm64 --arch x86_64 --disable-sandbox
BIN="$PROJECT_DIR/.build/apple/Products/Release/Guckey"
verify_universal "$BIN"
lipo -info "$BIN"

echo "==> 2/6 组装 .app bundle"
rm -rf "$STAGING"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Legal"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$PROJECT_DIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$PROJECT_DIR/ThirdParty/mediaremote-adapter/LICENSE" "$APP/Contents/Resources/Legal/MediaRemoteAdapter-LICENSE.txt"
cp "$PROJECT_DIR/ThirdParty/mediaremote-adapter/NOTICE.md" "$APP/Contents/Resources/Legal/MediaRemoteAdapter-NOTICE.md"

# 云端连接参数：本地有就打进包（该文件在 .gitignore 里，不入库）。
if [[ -f "$PROJECT_DIR/Resources/CloudConfig.json" ]]; then
    cp "$PROJECT_DIR/Resources/CloudConfig.json" "$APP/Contents/Resources/CloudConfig.json"
    chmod 600 "$APP/Contents/Resources/CloudConfig.json"
    echo "已打入 CloudConfig.json（权限 600）"
else
    echo "⚠️ 未找到 Resources/CloudConfig.json，包内云端库将显示「未配置」"
fi

# 随附的 VST3（伴奏消音）。必须与主 App 一样是 universal。
VOXMINUS_BUNDLE="$PROJECT_DIR/Resources/VoxMinus/Guckey VoxMinus.vst3"
if [[ -d "$VOXMINUS_BUNDLE" ]]; then
    VOXMINUS_BINARY="$VOXMINUS_BUNDLE/Contents/MacOS/Guckey VoxMinus"
    verify_universal "$VOXMINUS_BINARY"
    mkdir -p "$APP/Contents/Resources/VoxMinus"
    cp -R "$PROJECT_DIR/Resources/VoxMinus/." "$APP/Contents/Resources/VoxMinus/"
    echo "    随附插件：Guckey VoxMinus.vst3（universal）"
else
    echo "⚠️ 未找到 Resources/VoxMinus，包内将不含伴奏消音插件（见 VoxMinus/）"
fi

# 随附的 MediaRemote 适配器（v1.3.4 起读「正在播放」的主链路）。
ADAPTER_DIR="$PROJECT_DIR/Resources/MediaRemoteAdapter"
if [[ -d "$ADAPTER_DIR/MediaRemoteAdapter.framework" && -f "$ADAPTER_DIR/mediaremote-adapter.pl" ]]; then
    verify_universal "$ADAPTER_DIR/MediaRemoteAdapter.framework/MediaRemoteAdapter"
    mkdir -p "$APP/Contents/Frameworks"
    cp -R "$ADAPTER_DIR/MediaRemoteAdapter.framework" "$APP/Contents/Frameworks/"
    cp "$ADAPTER_DIR/mediaremote-adapter.pl" "$APP/Contents/Resources/"
    chmod 755 "$APP/Contents/Resources/mediaremote-adapter.pl"
    if [[ -f "$ADAPTER_DIR/MediaRemoteAdapterTestClient" ]]; then
        verify_universal "$ADAPTER_DIR/MediaRemoteAdapterTestClient"
        cp "$ADAPTER_DIR/MediaRemoteAdapterTestClient" "$APP/Contents/Resources/"
        chmod 755 "$APP/Contents/Resources/MediaRemoteAdapterTestClient"
    fi
    echo "    随附适配器：MediaRemoteAdapter.framework / mediaremote-adapter.pl"
else
    echo "⚠️ 未找到 Resources/MediaRemoteAdapter，包内不含流媒体适配器（先跑 ./Scripts/build_adapter.sh）"
fi

cp "$BIN" "$APP/Contents/MacOS/Guckey"
chmod 755 "$APP/Contents/MacOS/Guckey"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> 3/6 代码签名"
IDENTITIES="$(security find-identity -v -p codesigning || true)"
if grep -Fq "$SIGN_IDENTITY" <<< "$IDENTITIES"; then
    IDENTITY="$SIGN_IDENTITY"
    echo "使用证书：$IDENTITY"
else
    if [[ "$RELEASE_MODE" == "1" ]]; then
        echo "❌ 钥匙串未找到发布证书「$SIGN_IDENTITY」" >&2
        exit 1
    fi
    IDENTITY="-"
    echo "⚠️ 钥匙串未找到证书「$SIGN_IDENTITY」，Beta 降级为 ad-hoc 签名"
fi

xattr -cr "$APP"
if [[ "$HARDENED_RUNTIME" == "1" ]]; then
    echo "启用 hardened runtime"
fi

# 先单独签嵌套可执行文件，再签 App；--deep 之后再做一次严格校验。
if [[ -f "$APP/Contents/Resources/MediaRemoteAdapterTestClient" ]]; then
    sign_shallow "$APP/Contents/Resources/MediaRemoteAdapterTestClient"
fi
if [[ -d "$APP/Contents/Resources/VoxMinus/Guckey VoxMinus.vst3" ]]; then
    sign_deep "$APP/Contents/Resources/VoxMinus/Guckey VoxMinus.vst3"
fi
if [[ -d "$APP/Contents/Frameworks/MediaRemoteAdapter.framework" ]]; then
    sign_deep "$APP/Contents/Frameworks/MediaRemoteAdapter.framework"
fi
sign_deep "$APP"

verify_signature "$APP/Contents/MacOS/Guckey"
if [[ -d "$APP/Contents/Resources/VoxMinus/Guckey VoxMinus.vst3" ]]; then
    verify_signature "$APP/Contents/Resources/VoxMinus/Guckey VoxMinus.vst3"
fi
if [[ -d "$APP/Contents/Frameworks/MediaRemoteAdapter.framework" ]]; then
    verify_signature "$APP/Contents/Frameworks/MediaRemoteAdapter.framework"
fi
if [[ -f "$APP/Contents/Resources/MediaRemoteAdapterTestClient" ]]; then
    verify_signature "$APP/Contents/Resources/MediaRemoteAdapterTestClient"
fi
verify_signature "$APP"

echo "==> 4/6 生成 DMG"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "Guckey" -srcfolder "$STAGING" -ov \
        -format UDZO -fs HFS+ "$DMG"
codesign --force --sign "$IDENTITY" "$TIMESTAMP_FLAG" "$DMG"

echo "==> 5/6 校验"
hdiutil verify "$DMG"
codesign --verify --verbose=1 "$DMG"

if [[ "$RELEASE_MODE" == "1" ]]; then
    echo "==> 6/6 Apple 公证与 staple"
    if [[ -n "${NOTARYTOOL_PROFILE:-}" ]]; then
        xcrun notarytool submit "$DMG" --keychain-profile "$NOTARYTOOL_PROFILE" --wait
    else
        xcrun notarytool submit "$DMG" \
            --apple-id "$APPLE_ID" \
            --password "$APPLE_APP_SPECIFIC_PASSWORD" \
            --team-id "$APPLE_TEAM_ID" \
            --wait
    fi
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    spctl --assess --type open --context context:primary-signature "$APP"
else
    echo "==> 6/6 Beta 打包完成（未公证）"
fi

ls -lh "$DMG"
shasum -a 256 "$DMG"
echo "完成：$DMG"
