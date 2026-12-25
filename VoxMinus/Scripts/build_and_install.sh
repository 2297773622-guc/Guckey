#!/bin/bash
# 构建 Guckey VoxMinus（VST3 + Standalone），并同步到两个位置：
#   1) ~/Library/Audio/Plug-Ins/VST3/   —— 供 Studio One 使用
#   2) ../Resources/VoxMinus/           —— 随 Guckey 打包，供「伴奏消音」面板一键安装
#
# 用法：./Scripts/build_and_install.sh [--no-install]

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$PROJECT_DIR/build"
VST3_NAME="Guckey VoxMinus.vst3"
USER_VST3="$HOME/Library/Audio/Plug-Ins/VST3"
BUNDLE_VST3="$PROJECT_DIR/../Resources/VoxMinus"

echo "==> 1/3 配置 CMake"
cmake -S "$PROJECT_DIR" -B "$BUILD_DIR" -DCMAKE_BUILD_TYPE=Release >/dev/null

echo "==> 2/3 编译"
cmake --build "$BUILD_DIR" --config Release -j "$(sysctl -n hw.ncpu)"

BUILT="$(find "$BUILD_DIR" -name "$VST3_NAME" -maxdepth 6 -print -quit)"
if [ ! -d "$BUILT" ]; then
    echo "找不到构建产物：$VST3_NAME" >&2
    exit 1
fi
echo "    产物：$BUILT"

BINARY="$BUILT/Contents/MacOS/$(basename "$VST3_NAME" .vst3)"
lipo "$BINARY" -verify_arch arm64 x86_64
codesign --force --deep --sign - "$BUILT"
codesign --verify --deep --strict "$BUILT"

if [ "${1:-}" = "--no-install" ]; then
    echo "==> 3/3 跳过安装"
    exit 0
fi

echo "==> 3/3 安装"
mkdir -p "$USER_VST3"
rm -rf "$USER_VST3/$VST3_NAME"
cp -R "$BUILT" "$USER_VST3/$VST3_NAME"
codesign --verify --deep --strict "$USER_VST3/$VST3_NAME"
echo "    → $USER_VST3/$VST3_NAME"

mkdir -p "$BUNDLE_VST3"
rm -rf "$BUNDLE_VST3/$VST3_NAME"
cp -R "$BUILT" "$BUNDLE_VST3/$VST3_NAME"
codesign --verify --deep --strict "$BUNDLE_VST3/$VST3_NAME"
echo "    → $BUNDLE_VST3/$VST3_NAME"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUILT/Contents/Info.plist")"
echo "完成：Guckey VoxMinus $VERSION"
