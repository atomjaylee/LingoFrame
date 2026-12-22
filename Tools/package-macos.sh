#!/bin/bash
# 从未签名的通用 Release 应用生成安装包。原构建和 dSYM 留在构建目录，方便排查崩溃。
set -euo pipefail

app="${1:?请指定 Pixon.app 路径}"
dmg="${2:?请指定输出 DMG 路径}"
work="$(mktemp -d "${TMPDIR:-/tmp}/pixon-dmg.XXXXXX")"
trap 'rm -rf "$work"' EXIT
stage="$work/volume"
mkdir "$stage"
ditto "$app" "$stage/Pixon.app"
ln -s /Applications "$stage/Applications"

# 只移除主程序的调试和局部符号。保留导出符号、解码库和两种架构的蓝光菜单运行时。
binary="$stage/Pixon.app/Contents/MacOS/Pixon"
xcrun strip -S -x "$binary"
lipo "$binary" -verify_arch arm64 x86_64
for arch in arm64 x86_64; do
    test -x "$stage/Pixon.app/Contents/Resources/DiscMenu/jre-$arch/bin/java"
    xcrun nm -arch "$arch" -gjU "$app/Contents/MacOS/Pixon" | LC_ALL=C sort > "$work/before"
    xcrun nm -arch "$arch" -gjU "$binary" | LC_ALL=C sort > "$work/after"
    cmp "$work/before" "$work/after"
done

# ULMO 只压缩磁盘映像，复制到应用程序目录后无需在播放时解压。
hdiutil create -volname Pixon -srcfolder "$stage" -format ULMO -ov "$dmg"
hdiutil verify "$dmg"
