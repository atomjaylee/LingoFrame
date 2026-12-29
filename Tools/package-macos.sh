#!/bin/bash
# 从同一份未签名的通用 Release 构建提取目标架构，保留原构建和 dSYM。
set -euo pipefail

app="${1:?请指定 Pixon.app 路径}"
arch="${2:?请指定 x86_64 或 arm64}"
dmg="${3:?请指定输出 DMG 路径或 --install-local}"
case "$arch" in
    x86_64) other=arm64 ;;
    arm64) other=x86_64 ;;
    *) echo "不支持的处理器架构：$arch" >&2; exit 1 ;;
esac
work="$(mktemp -d "${TMPDIR:-/tmp}/pixon-dmg.XXXXXX")"
trap 'rm -rf "$work"' EXIT
stage="$work/volume"
mkdir "$stage"
ditto --arch "$arch" "$app" "$stage/Pixon.app"
ln -s /Applications "$stage/Applications"

# ditto 会精简通用二进制，但另一个 Java 运行时的资源文件仍在副本里。
contents="$stage/Pixon.app/Contents"
menu="$contents/Resources/DiscMenu"
rm -rf "$menu/jre-$other"
test -x "$menu/jre-$arch/bin/java"
test -s "$menu/jre-$arch/lib/modules"
test -s "$menu/jre-$arch/lib/server/libjvm.dylib"
test -x "$contents/Helpers/PixonDisc"
test -s "$contents/Frameworks/libbluray.4.dylib"

binary="$contents/MacOS/Pixon"
xcrun strip -S -x "$binary"
xcrun nm -arch "$arch" -gjU "$app/Contents/MacOS/Pixon" | LC_ALL=C sort > "$work/before"
xcrun nm -gjU "$binary" | LC_ALL=C sort > "$work/after"
cmp "$work/before" "$work/after"

# 从原构建枚举，避免静默漏掉某个只提供单架构的依赖。
find "$app/Contents" -path "$app/Contents/Resources/DiscMenu/jre-$other" -prune -o \
    -type f \( -perm +111 -o -name '*.dylib' \) -print0 > "$work/binaries"
lipo_tool="$(xcrun --find lipo)"
while IFS= read -r -d '' src; do
    dst="$contents/${src#"$app/Contents/"}"
    if [[ "$("$lipo_tool" -archs "$dst")" != "$arch" ]]; then
        echo "缺少 $arch 组件或架构不符：$dst" >&2
        exit 1
    fi
done < "$work/binaries"

# 裁剪架构和精简符号会破坏原签名。先重签解码框架，再为整个应用生成临时签名。
# 保留 Java 运行时的厂商签名和权限，资源目录中的程序需单独验签。
for framework in "$contents"/Frameworks/*.framework; do
    codesign --force --sign - --timestamp=none "$framework"
done
codesign --force --sign - --timestamp=none "$stage/Pixon.app"
codesign --verify --deep --strict --verbose=2 "$stage/Pixon.app"
find "$menu/jre-$arch" -type f \( -perm +111 -o -name '*.dylib' \) \
    -exec codesign --verify --strict {} +

if [[ "$dmg" == --install-local ]]; then
    target=/Applications/Pixon.app
    [[ "$arch" == "$(uname -m)" ]] || { echo "安装包与本机架构不符" >&2; exit 1; }
    for bundle in "$stage/Pixon.app" "$target"; do
        [[ ! -L "$bundle" ]] || { echo "拒绝替换符号链接：$bundle" >&2; exit 1; }
        [[ -e "$bundle" ]] || continue
        id="$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist")"
        [[ "$id" == app.elenglish.mac ]] || { echo "应用标识不符：$bundle" >&2; exit 1; }
    done
    # 整包交换，失败时原应用保持不变。成功后旧版随临时目录一起清理。
    TMPDIR="$work" xcrun swift - "$stage/Pixon.app" "$target" <<'SWIFT'
import Darwin
let paths = Array(CommandLine.arguments.suffix(2))
let source = paths[0], target = paths[1]
let flags = access(target, F_OK) == 0 ? RENAME_SWAP : RENAME_EXCL
guard renamex_np(source, target, UInt32(flags)) == 0 else {
    perror("安装 Pixon 失败")
    exit(1)
}
SWIFT
    du -sh "$target"
    exit 0
fi

# ULFO 用 LZFSE 快速压缩磁盘映像，不改变安装后的应用。
hdiutil create -volname Pixon -srcfolder "$stage" -format ULFO -ov "$dmg"
hdiutil verify "$dmg"
stat -f '%N (%z bytes)' "$dmg"
