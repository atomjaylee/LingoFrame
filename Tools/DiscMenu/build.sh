#!/bin/bash
# 编译两个架构的菜单进程及动态库。依赖 Xcode、Meson 和 Ninja，JDK 17 与 Ant 会自动下载。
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
patch_source() {
    if ! grep -q "$1" "$src/$2"; then patch -d "$src" -p1 < "$root/Tools/DiscMenu/$3"; fi
}
# 部分 BD-J 菜单在启动正片前只写通用寄存器，标准的换轨事件还没有发出。
patch_source 'Pixon: forward the menu' src/libbluray/bluray.c bdj-selection.patch
# 上游要等菜单停止绘制才刷新画面，持续播放的动画会一直不显示。
patch_source 'Pixon: show continuous drawing' src/libbluray/bdj/java/java/awt/BDRootWindow.java bdj-refresh.patch
# 菜单跳回开头循环背景时，上游只通知一次播放结束，第二轮后背景会停住。
patch_source 'Pixon: menus loop' src/libbluray/bluray.c bdj-loop.patch
fetch_source libdvdnav-7.0.0 pub/videolan/libdvdnav/7.0.0 a2a18f5ad36d133c74bf9106b6445806fa253b09141a46392550394b647b221e
fetch_source libdvdread-7.1.1 pub/videolan/libdvdread/7.1.1 a0d47876548bec806774bbf8dbf20bb19ba139464383156b32eb8e59915b90a9
mkdir -p libdvdnav-7.0.0/subprojects
ln -sfn ../../libdvdread-7.1.1 libdvdnav-7.0.0/subprojects/libdvdread
export MACOSX_DEPLOYMENT_TARGET=15.0
host=$(uname -m)
# 菜单中的 Java 程序用随应用附带的精简运行时，用户不必安装 JDK。两种架构必须是同一版本，jlink 才能交叉生成。
jdk=17.0.21.1
fetch_jdk() {
    local file="OpenJDK17U-jdk_$2_mac_hotspot_${jdk}_2.tar.gz"
    if [[ ! -f "$file" ]]; then
        curl --fail --location --proto '=https' --retry 2 \
            "https://github.com/adoptium/temurin17-binaries/releases/download/jdk-$jdk%2B2/$file" -o "$file.tmp"
        mv "$file.tmp" "$file"
    fi
    echo "$3  $file" | shasum -a 256 -c -
    if [[ ! -d "jdk-$jdk-$1" ]]; then
        rm -rf "jdk-$jdk-$1.tmp"
        mkdir "jdk-$jdk-$1.tmp"
        tar xf "$file" -C "jdk-$jdk-$1.tmp" --strip-components 1
        mv "jdk-$jdk-$1.tmp" "jdk-$jdk-$1"
    fi
}
fetch_jdk x86_64 x64 63a1469b52a8063a9f70e539f815093f3a33ef71e6f901b5f43545dbe4e72858
fetch_jdk arm64 aarch64 2a88ccb044a8fb00957be93245da6357c11b55717511509d147cbcc5d93b2109
export JAVA_HOME="$dir/jdk-$jdk-$host/Contents/Home"
# 固定 Java 菜单的打包工具，避免开发机和 CI 的 ant 版本不同。
ant=apache-ant-1.10.18
ant_archive="$ant-bin.tar.xz"
if [[ ! -f "$ant_archive" ]]; then
    curl --fail --location --proto '=https' --retry 2 "https://dlcdn.apache.org/ant/binaries/$ant_archive" -o "$ant_archive.tmp" ||
        curl --fail --location --proto '=https' --retry 2 "https://archive.apache.org/dist/ant/binaries/$ant_archive" -o "$ant_archive.tmp"
    mv "$ant_archive.tmp" "$ant_archive"
fi
echo "e03e4f4047b51ea0164dfdfa7827dce267b6e033bac1387241731ca037bda7b9  $ant_archive" | shasum -a 256 -c -
if [[ ! -d "$ant" ]]; then tar xf "$ant_archive"; fi
export ANT_HOME="$dir/$ant"
export PATH="$JAVA_HOME/bin:$ANT_HOME/bin:$PATH"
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
    if [[ ! -f "$arch/build.ninja" || "$(cat "$arch/.ant-version" 2>/dev/null)" != "$ant" ]]; then
        meson setup --reconfigure --clearcache "$arch" "$src" ${cross[@]+"${cross[@]}"} "-Dbdj_jar=$jar" --wrap-mode=nodownload --buildtype=release \
            -Ddefault_library=shared -Dfontconfig=disabled -Dfreetype=disabled -Dlibxml2=disabled -Denable_tools=false
    fi
    meson compile -C "$arch"
    echo "$ant" > "$arch/.ant-version"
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
clang -arch arm64 -arch x86_64 -Wall -O2 -I"$host/src/libbluray" -I"$src/src/file" \
    -Ilibdvdnav-7.0.0/src -I"dvd-$host/src" -Ilibdvdread-7.1.1/src -I"dvd-$host/subprojects/libdvdread/src" \
    "$root/Tools/DiscMenu/main.c" libdvdnav.a libdvdread.a \
    -L"$out/Frameworks" -lbluray.4 -Wl,-rpath,@executable_path/../Frameworks -o "$out/Helpers/PixonDisc"
cp "$host"/src/libbluray/bdj/*.jar "$out/Resources/DiscMenu/"
for arch in arm64 x86_64; do
    jre="$out/Resources/DiscMenu/jre-$arch"
    if [[ "$(cat "$jre/.version" 2>/dev/null)" != "$jdk" ]]; then
        rm -rf "$jre"
        jlink --module-path "$dir/jdk-$jdk-$arch/Contents/Home/jmods" --output "$jre" \
            --add-modules java.base,java.desktop,java.logging,java.management,java.naming,java.rmi,java.xml,jdk.crypto.ec,jdk.unsupported,jdk.zipfs \
            --strip-java-debug-attributes --no-header-files --no-man-pages --compress=2
        echo "$jdk" > "$jre/.version"
    fi
done
cp "$src/COPYING" "$out/Resources/DiscMenu/COPYING"
cp "$src/contrib/libudfread/COPYING" "$out/Resources/DiscMenu/COPYING.udfread"
cat > "$out/Resources/DiscMenu/Source.txt" <<EOF
PixonDisc uses VideoLAN libbluray $version (including libudfread), libdvdnav 7.0.0 and libdvdread 7.1.1.
The jre-* folders are Eclipse Temurin $jdk (OpenJDK, GPLv2 with Classpath Exception), reduced with jlink.
Their license terms are in jre-*/legal. Source: https://github.com/adoptium/jdk17u and https://adoptium.net
See COPYING, COPYING.udfread and COPYING.dvdnav for license terms.
The accompanying source archive contains the helper, build script, BD-J patches and original library archives.
To rebuild offline, extract the archive, move the three .tar.xz files into build/DiscMenu/
and run Tools/DiscMenu/build.sh with Xcode, Meson and Ninja installed.
The JDK archives and $ant_archive are downloaded unless they are already in build/DiscMenu/.
EOF
# 菜单进程单独分发，随附构建脚本、完整源码和上游许可证。
cp libdvdnav-7.0.0/COPYING "$out/Resources/DiscMenu/COPYING.dvdnav"
tar czf "$out/Resources/DiscMenu/PixonDisc-source.tar.gz" \
    "$archive" libdvdnav-7.0.0.tar.xz libdvdread-7.1.1.tar.xz \
    -C "$root" Tools/DiscMenu/main.c Tools/DiscMenu/{dvd.h,folder.h,titles.h,build.sh,bdj-selection.patch,bdj-refresh.patch,bdj-loop.patch}
codesign --force --sign - --timestamp=none "$out/Frameworks/libbluray.4.dylib"
codesign --force --sign - --timestamp=none "$out/Helpers/PixonDisc"
