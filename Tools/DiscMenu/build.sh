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
fetch_source() {
    local file="$1.tar.xz"
    if [[ ! -f "$file" ]]; then
        curl --fail --location --proto '=https' --retry 2 "https://download.videolan.org/$2/$file" -o "$file.tmp"
        mv "$file.tmp" "$file"
    fi
    echo "$3  $file" | shasum -a 256 -c -
    if [[ ! -d "$1" ]]; then tar xf "$file"; fi
}
src="libbluray-$version"
fetch_source "$src" "videolan/libbluray/$version" f676408e91a5d321abf8b8d4dfdae36205c297dab5c54c3ec519639025f474a2
fetch_source libdvdnav-7.0.0 pub/videolan/libdvdnav/7.0.0 a2a18f5ad36d133c74bf9106b6445806fa253b09141a46392550394b647b221e
fetch_source libdvdread-7.1.1 pub/videolan/libdvdread/7.1.1 a0d47876548bec806774bbf8dbf20bb19ba139464383156b32eb8e59915b90a9
mkdir -p libdvdnav-7.0.0/subprojects
ln -sfn ../../libdvdread-7.1.1 libdvdnav-7.0.0/subprojects/libdvdread
export MACOSX_DEPLOYMENT_TARGET=15.0
host=$(uname -m)
for arch in arm64 x86_64; do
    cross=()
    jar=enabled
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
        cross=("--cross-file=$arch.ini")
        jar=disabled
    fi
    if [[ ! -f "$arch/build.ninja" ]]; then
        meson setup "$arch" "$src" ${cross[@]+"${cross[@]}"} "-Dbdj_jar=$jar" --wrap-mode=nodownload --buildtype=release \
            -Ddefault_library=shared -Dfontconfig=disabled -Dfreetype=disabled -Dlibxml2=disabled -Denable_tools=false
    fi
    meson compile -C "$arch"
    if [[ ! -f "dvd-$arch/build.ninja" ]]; then
        meson setup "dvd-$arch" libdvdnav-7.0.0 ${cross[@]+"${cross[@]}"} --buildtype=release \
            --wrap-mode=forcefallback -Ddefault_library=static -Dlibdvdread:libdvdcss=disabled
    fi
    meson compile -C "dvd-$arch"
done
lipo -create dvd-{arm64,x86_64}/src/libdvdnav.a -output libdvdnav.a
lipo -create dvd-{arm64,x86_64}/subprojects/libdvdread/src/libdvdread.a -output libdvdread.a
out="$dir/Contents"
mkdir -p "$out/Helpers" "$out/Resources/DiscMenu" "$out/Frameworks"
lipo -create {arm64,x86_64}/src/libbluray.4.dylib -output "$out/Frameworks/libbluray.4.dylib"
clang -arch arm64 -arch x86_64 -Wall -O2 -I"$host/src/libbluray" \
    -Ilibdvdnav-7.0.0/src -I"dvd-$host/src" -Ilibdvdread-7.1.1/src -I"dvd-$host/subprojects/libdvdread/src" \
    "$root/Tools/DiscMenu/main.c" libdvdnav.a libdvdread.a \
    -L"$out/Frameworks" -lbluray.4 -Wl,-rpath,@executable_path/../Frameworks -o "$out/Helpers/PixonDisc"
cp "$host"/src/libbluray/bdj/*.jar "$out/Resources/DiscMenu/"
cp "$src/COPYING" "$out/Resources/DiscMenu/COPYING"
cp "$src/contrib/libudfread/COPYING" "$out/Resources/DiscMenu/COPYING.udfread"
cat > "$out/Resources/DiscMenu/Source.txt" <<EOF
PixonDisc uses VideoLAN libbluray $version (including libudfread), libdvdnav 7.0.0 and libdvdread 7.1.1.
See COPYING, COPYING.udfread and COPYING.dvdnav for license terms.
The accompanying source archive contains the helper, build script and original library archives.
To rebuild offline, extract the archive, move the three .tar.xz files into build/DiscMenu/
and run Tools/DiscMenu/build.sh with Xcode, Meson, Ninja, Ant and JDK 17 installed.
EOF
# 菜单进程单独分发，随附构建脚本、完整源码和上游许可证。
cp libdvdnav-7.0.0/COPYING "$out/Resources/DiscMenu/COPYING.dvdnav"
tar czf "$out/Resources/DiscMenu/PixonDisc-source.tar.gz" \
    "$archive" libdvdnav-7.0.0.tar.xz libdvdread-7.1.1.tar.xz \
    -C "$root" Tools/DiscMenu/main.c Tools/DiscMenu/dvd.h Tools/DiscMenu/build.sh
codesign --force --sign - --timestamp=none "$out/Frameworks/libbluray.4.dylib"
codesign --force --sign - --timestamp=none "$out/Helpers/PixonDisc"
