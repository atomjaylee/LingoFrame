#!/bin/bash
# 本机和自动打包使用同一个 XcodeGen，不依赖全局安装版本。
set -euo pipefail
cd "$(dirname "$0")/.."
version=2.49.1
tools="$PWD/build/XcodeGen-$version"
zip="$tools/xcodegen.zip"
mkdir -p "$tools"
if [[ ! -f "$zip" ]]; then
    curl --fail --location --proto '=https' --retry 3 -o "$zip.tmp" \
        "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip"
    mv "$zip.tmp" "$zip"
fi
echo "85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b  $zip" | shasum -a 256 -c -
unzip -oq "$zip" -d "$tools"
"$tools/xcodegen/bin/xcodegen" generate
