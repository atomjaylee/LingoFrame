#!/bin/bash
# 保留 SwiftLibass 的 Swift 接口，用校验过的源码替换它自带的旧版 macOS 静态库。
set -euo pipefail
# 自动打包只需要目标架构，本地不传参数仍生成通用库。
case "${1:-universal}" in
    universal) arches=(x86_64 arm64) ;;
    x86_64|arm64) arches=("$1") ;;
    *) echo "不支持的处理器架构：$1" >&2; exit 1 ;;
esac
cd "$(dirname "$0")/../.."
root="$PWD"
work="$root/build/Subtitles"
src="$work/sources"
mkdir -p "$src"
# 从发行包编译，不把 Pixon 仓库的提交号误写成 libass 版本。
export GIT_CEILING_DIRECTORIES="$work"
export MACOSX_DEPLOYMENT_TARGET=15.0
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"

fetch() {
    local file="$src/$1"
    if [[ ! -f "$file" ]]; then
        curl --fail --location --proto '=https' --retry 3 "$3" -o "$file.tmp"
        echo "$2  $file.tmp" | shasum -a 256 -c -
        mv "$file.tmp" "$file"
    fi
    echo "$2  $file" | shasum -a 256 -c -
    local dir="${file%.tar.*}"
    if [[ ! -d "$dir" ]]; then
        mkdir -p "$dir.tmp"
        tar -xf "$file" --strip-components 1 -C "$dir.tmp"
        mv "$dir.tmp" "$dir"
    fi
}

fetch swift-libass-1.5.0.tar.gz 03bde47626c4320f67cc2243bd154c3532508ce236216a04867c9db1a716cb8d \
    https://codeload.github.com/mihai8804858/swift-libass/tar.gz/refs/tags/1.5.0
fetch libpng-1.6.59.tar.xz d80dd2a38a37f803cb9b6ac7b14bd6e74ddc3b654780a8380bdf93523fdb4389 \
    https://downloads.sourceforge.net/project/libpng/libpng16/1.6.59/libpng-1.6.59.tar.xz
fetch freetype-2.15.0.tar.xz 93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5 \
    https://downloads.sourceforge.net/project/freetype/freetype2/2.15.0/freetype-2.15.0.tar.xz
fetch fribidi-1.0.18.tar.xz 1de5e8073d035388b71d0b2d452b1da1f8caeea8a7702997b401fe1b6250727f \
    https://github.com/fribidi/fribidi/releases/download/v1.0.18/fribidi-1.0.18.tar.xz
fetch fontconfig-2.18.4.tar.gz cecf4125622ed674d5630b6deaeff43e3695afe197bdcc560363a1820d858112 \
    https://gitlab.freedesktop.org/fontconfig/fontconfig/-/archive/2.18.4/fontconfig-2.18.4.tar.gz
fetch harfbuzz-15.2.0.tar.xz e2ec49090744383cdbe7df808c1cedaafba06a97be8dc4211fe546ba585f12cb \
    https://github.com/harfbuzz/harfbuzz/releases/download/15.2.0/harfbuzz-15.2.0.tar.xz
fetch libass-0.17.5.tar.xz 2dca25c0e0c837ddf00b52011b3f82cac1e4ddd3ad018227806b0c2288864acc \
    https://github.com/libass/libass/releases/download/0.17.5/libass-0.17.5.tar.xz

# 每个架构只使用当前前缀和系统 SDK，避免误连本机 Homebrew 的库。
build_meson() {
    local name="$1"
    shift
    meson setup "$out/$name" "$src/$name" --cross-file "$out/target.ini" \
        --prefix "$prefix" --libdir lib --default-library static --buildtype release \
        --wrap-mode=nofallback -Dauto_features=disabled "$@"
    meson compile -C "$out/$name" -j 5
    meson install -C "$out/$name" --no-rebuild
}

for arch in "${arches[@]}"; do
    out="$work/$arch"
    prefix="$out/install"
    export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" PKG_CONFIG_PATH=""
    mkdir -p "$PKG_CONFIG_LIBDIR"
    # macOS SDK 有 zlib 头文件和链接桩，但没有 libpng 的静态依赖检查需要的 zlib.pc。
    cat > "$PKG_CONFIG_LIBDIR/zlib.pc" <<EOF
Name: zlib
Description: macOS SDK zlib
Version: $(awk '/^#define ZLIB_VERSION / {gsub(/"/,"",$3); print $3}' "$SDKROOT/usr/include/zlib.h")
Libs: -lz
EOF
    cat > "$out/target.ini" <<EOF
[binaries]
c = ['clang', '-arch', '$arch']
cpp = ['clang++', '-arch', '$arch']
ar = 'ar'
strip = 'strip'
pkg-config = 'pkg-config'
nasm = ['nasm', '--pragma', 'macho build_version macos,15,0']
[host_machine]
system = 'darwin'
cpu_family = '${arch/arm64/aarch64}'
cpu = '$arch'
endian = 'little'
EOF
    cmake -S "$src/libpng-1.6.59" -B "$out/png" -G Ninja -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_BUILD_TYPE=Release -DPNG_SHARED=OFF \
        -DPNG_FRAMEWORK=OFF -DPNG_TESTS=OFF -DPNG_TOOLS=OFF
    cmake --build "$out/png" --parallel 5 --target install
    build_meson freetype-2.15.0 -Dzlib=system -Dpng=enabled -Dharfbuzz=disabled
    build_meson fribidi-1.0.18 -Ddocs=false -Dtests=false -Dbin=false
    build_meson fontconfig-2.18.4 -Dcache-build=disabled -Dxml-backend=expat -Dtests-external-fonts=disabled
    build_meson harfbuzz-15.2.0 -Dfreetype=enabled -Dtests=disabled -Dutilities=disabled \
        -Draster=disabled -Dvector=disabled -Dgpu=disabled -Dsubset=disabled
    build_meson libass-0.17.5 -Dcoretext=enabled -Dfontconfig=enabled -Dasm=enabled
done

# 沿用 SwiftLibass 的包定义和模块名称。
package="$root/build/swift-libass"
wrapper="$src/swift-libass-1.5.0"
mkdir -p "$package/Libraries/XCFrameworks"
cp -R "$wrapper"/{Package.swift,Sources,Tests,LICENSE} "$package/"
bundle() {
    local target="$1" name="$2" headers="$3" module="$4"
    local dir="$work/universal/$target"
    local xc="$package/Libraries/XCFrameworks/$target.xcframework"
    rm -rf "$dir/Headers"
    mkdir -p "$dir/Headers/$module"
    if [[ ${#arches[@]} == 1 ]]; then
        cp "$prefix/lib/$name.a" "$dir/$name.a"
    else
        lipo -create "$work"/{x86_64,arm64}/install/lib/"$name.a" -output "$dir/$name.a"
    fi
    lipo "$dir/$name.a" -verify_arch "${arches[@]}"
    cp -R "$prefix/include/$headers" "$dir/Headers/$module/"
    cp "$wrapper/Libraries/ModuleMaps/$module/module.modulemap" "$dir/Headers/$module/"
    rm -rf "$xc"
    xcodebuild -create-xcframework -library "$dir/$name.a" -headers "$dir/Headers" -output "$xc"
}
bundle libpng libpng16 libpng16 libpng
bundle freetype libfreetype freetype2 freetype2
bundle fribidi libfribidi fribidi fribidi
bundle fontconfig libfontconfig fontconfig fontconfig
bundle harfbuzz libharfbuzz harfbuzz harfbuzz
bundle libass libass ass libass
