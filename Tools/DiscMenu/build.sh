#!/bin/bash
# 编译两个架构的菜单进程及动态库。依赖 Xcode、Meson、Ninja、Ant 和 JDK 17。
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$PWD"
dir="$root/build/DiscMenu"
mkdir -p "$dir"
cd "$dir"
version=1.5.0
archive="libbluray-$version.tar.xz"
if [[ ! -f "$archive" ]]; then
    curl --fail --location --proto '=https' --retry 2 "https://download.videolan.org/videolan/libbluray/$version/$archive" -o "$archive.tmp"
    mv "$archive.tmp" "$archive"
fi
echo "f676408e91a5d321abf8b8d4dfdae36205c297dab5c54c3ec519639025f474a2  $archive" | shasum -a 256 -c -
src="libbluray-$version"
if [[ ! -d "$src" ]]; then tar xf "$archive"; fi
export MACOSX_DEPLOYMENT_TARGET=15.0
host=$(uname -m)
for arch in arm64 x86_64; do
    args=("-Dbdj_jar=enabled")
    if [[ "$host" != "$arch" ]]; then
        family=$arch
        if [[ "$arch" == arm64 ]]; then family=aarch64; fi
        cat > "$arch.ini" <<EOF
[binaries]
c = ['clang','-arch','$arch']
ar = 'ar'
strip = 'strip'
[host_machine]
system = 'darwin'
cpu_family = '$family'
cpu = '$family'
endian = 'little'
EOF
        args=("--cross-file=$arch.ini" "-Dbdj_jar=disabled")
    fi
    if [[ ! -f "$arch/build.ninja" ]]; then
        meson setup "$arch" "$src" "${args[@]}" --wrap-mode=nodownload --buildtype=release \
            -Ddefault_library=shared -Dfontconfig=disabled -Dfreetype=disabled -Dlibxml2=disabled -Denable_tools=false
    fi
    meson compile -C "$arch"
done
out="$dir/Contents"
mkdir -p "$out/Helpers" "$out/Resources/DiscMenu" "$out/Frameworks"
lipo -create {arm64,x86_64}/src/libbluray.4.dylib -output "$out/Frameworks/libbluray.4.dylib"
clang -arch arm64 -arch x86_64 -Wall -O2 -I"$host/src/libbluray" "$root/Tools/DiscMenu/main.c" \
    -L"$out/Frameworks" -lbluray.4 -Wl,-rpath,@executable_path/../Frameworks -o "$out/Helpers/PixonDisc"
cp "$host"/src/libbluray/bdj/*.jar "$out/Resources/DiscMenu/"
cp "$src/COPYING" "$out/Resources/DiscMenu/COPYING"
cp "$src/contrib/libudfread/COPYING" "$out/Resources/DiscMenu/COPYING.udfread"
echo "libbluray $version (including libudfread), source: https://download.videolan.org/videolan/libbluray/$version/$archive" >"$out/Resources/DiscMenu/Source.txt"
codesign --force --sign - --timestamp=none "$out/Frameworks/libbluray.4.dylib"
codesign --force --sign - --timestamp=none "$out/Helpers/PixonDisc"
