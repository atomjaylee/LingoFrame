#!/bin/bash
# 只为当前构建实际用到的版本生成缓存，不修改 Xcode 正在使用的依赖。
set -euo pipefail
src="$PWD/build/DerivedData/SourcePackages"
dst="$PWD/build/SwiftCache"
mkdir "$dst"
mkdir "$dst/repositories" "$dst/checkouts"
cp "$src/workspace-state.json" "$dst/"
if [[ -d "$src/artifacts" ]]; then cp -R "$src/artifacts" "$dst/"; fi

for checkout in "$src"/checkouts/*; do
  name="$(basename "$checkout")"
  mirrors=("$src/repositories/$name"-*)
  [[ ${#mirrors[@]} == 1 && -d "${mirrors[0]}" ]] || { echo "缺少唯一的 $name 镜像"; exit 1; }
  mirror="${mirrors[0]}"
  revision="$(git -C "$checkout" rev-parse HEAD)"
  tag="$(git -C "$mirror" tag --points-at "$revision" | head -1)"
  [[ -n "$tag" ]] || { echo "$name 当前提交没有版本标签"; exit 1; }
  repo="$dst/repositories/$(basename "$mirror")"
  git clone -q --bare --no-local --depth 1 --branch "$tag" "$mirror" "$repo"
  git -C "$repo" remote set-url origin "$(git -C "$mirror" remote get-url origin)"
  git -c advice.detachedHead=false clone -q --no-local "$repo" "$dst/checkouts/$name"
  git -C "$dst/checkouts/$name" remote set-url origin "$mirror"
  test "$(git -C "$dst/checkouts/$name" rev-parse HEAD)" = "$revision"
done
du -sh "$src" "$dst"
