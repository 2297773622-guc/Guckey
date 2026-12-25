#!/bin/bash
# 编译 ThirdParty/mediaremote-adapter → Resources/MediaRemoteAdapter/
#
# 产物（三者都随 App 包分发）：
#   MediaRemoteAdapter.framework/        由 /usr/bin/perl dlopen 的读取器（universal）
#   mediaremote-adapter.pl               上游脚本，Guckey 原样调用，不修改
#   MediaRemoteAdapterTestClient         自检用客户端，启动时验证权限是否仍然有效
#
# 用法：
#   ./Scripts/build_adapter.sh              # 只编译到 Resources/MediaRemoteAdapter/
#   ./Scripts/build_adapter.sh --install    # 顺带装到 ~/Library/Application Support/Guckey/
#                                           # （swift build 直接跑时从这里找）
#
# 产物不入库（.gitignore），源码在 ThirdParty/ 里，随时可重建。

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$PROJECT_DIR/ThirdParty/mediaremote-adapter"
BUILD="$PROJECT_DIR/.build/mediaremote-adapter"
OUT="$PROJECT_DIR/Resources/MediaRemoteAdapter"
APP_SUPPORT="$HOME/Library/Application Support/Guckey/MediaRemoteAdapter"

if [[ ! -f "$SRC/CMakeLists.txt" ]]; then
    echo "❌ 缺少源码：$SRC/CMakeLists.txt" >&2
    exit 1
fi

echo "==> 1/4 配置（universal: arm64 + x86_64）"
cmake -S "$SRC" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release >/dev/null

echo "==> 2/4 编译"
cmake --build "$BUILD" >/dev/null

echo "==> 3/4 收集产物"
rm -rf "$OUT"
mkdir -p "$OUT"
cp -R "$BUILD/MediaRemoteAdapter.framework" "$OUT/"
cp "$SRC/bin/mediaremote-adapter.pl" "$OUT/"
cp "$BUILD/MediaRemoteAdapterTestClient" "$OUT/"
chmod +x "$OUT/mediaremote-adapter.pl" "$OUT/MediaRemoteAdapterTestClient"
# 脚本与测试客户端单独 ad-hoc 签名：包进 .app 后还要被统一重签，但未签名文件
# 在 hardened runtime 下连 exec 都会被拦，先签一遍省事。
codesign --force --sign - "$OUT/MediaRemoteAdapterTestClient" >/dev/null 2>&1 || true
codesign --force --sign - "$OUT/MediaRemoteAdapter.framework" >/dev/null 2>&1 || true

lipo "$OUT/MediaRemoteAdapter.framework/MediaRemoteAdapter" -verify_arch arm64 x86_64
lipo "$OUT/MediaRemoteAdapterTestClient" -verify_arch arm64 x86_64
codesign --verify --deep --strict "$OUT/MediaRemoteAdapter.framework"
codesign --verify --deep --strict "$OUT/MediaRemoteAdapterTestClient"

echo "==> 4/4 汇总"
du -sh "$OUT"
if [[ "${1:-}" == "--install" ]]; then
    rm -rf "$APP_SUPPORT"
    mkdir -p "$(dirname "$APP_SUPPORT")"
    cp -R "$OUT" "$APP_SUPPORT"
    echo "已安装到：${APP_SUPPORT}（swift build / swift run 直接跑时使用）"
else
    echo "未安装到 Application Support（需要时加 --install）"
fi
