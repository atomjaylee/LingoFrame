# Pixon

Pixon 是用于看电影、追剧和学英语的 macOS 播放器。需要 macOS 15 或更高版本。

[下载安装包](https://github.com/atomjaylee/LingoFrame/releases)时，M 系列芯片选 Apple Silicon，Intel 芯片选 Intel。应用使用临时签名，未经 Apple 公证。

## 选片

- 「首页」汇总各台 Emby 的续播和追剧更新。鼠标移到「继续观看」横图上，点中央播放键接着看，点图上其他位置或片名进入详情。点图下的来源名打开对应的服务器。
- 「全部媒体库」合并同一作品的多个版本，可按服务器、类型和观看进度筛选。影片详情中的片源按钮可以切换服务器，各服的观看记录独立保留。
- 点侧栏中的服务器，查看它自己的媒体库、剧集更新和最新电影。按 ⌘K 在当前范围搜索，扩大搜索范围时保留关键词。
- 「管理服务器」中可调整侧栏顺序和隐藏入口，隐藏后仍能在全部媒体库中找到作品。在影片详情点书签加入「稍后看」，片单保存在本机。
- 「学习空间」集中显示在学影片、生词、台词和日历。回放原句使用独立片段播放器。仍可从访达用 Pixon 打开已有视频。

## 播放

- 在「设置 → 播放 → 音频输出」选择「兼容」（默认）或「无损」，下次播放生效。需要转换音轨时，兼容模式最高输出 5.1 声道，无损模式可保留最多 7.1 声道。无损模式不提供原始音轨直通，设备不支持多声道 PCM 时可能只有立体声。
- 在「设置 → 播放 → 磁盘缓存上限」调整磁盘上限。普通视频和原盘共用这项设置，默认 512 MB，下次播放生效。
- 在「设置 → 播放 → 蓝光原盘」选择默认播放正片或进入菜单。没有可用菜单时自动播放正片。DVD 默认播放正片，不支持加密盘。
- 点控制栏光碟按钮打开菜单，用鼠标或方向键和回车选择。Esc 退出，Delete 回主菜单，M 调出弹出菜单，S 跳过片头。

## 开发与测试

安装 Xcode 26 后，在仓库根目录运行以下命令。菜单脚本会下载 JDK 17 和 Ant 1.10.18，修改菜单进程后需重跑该脚本。

```bash
brew install nasm pkgconf
python3 -m venv build/tools
source build/tools/bin/activate
python3 -m pip install --only-binary=:all: meson==1.13.1 ninja==1.13.2 cmake==4.2.3 imageio-ffmpeg==0.8.2
ln -sf "$(python3 -c 'import imageio_ffmpeg; print(imageio_ffmpeg.get_ffmpeg_exe())')" "$VIRTUAL_ENV/bin/ffmpeg"
Tools/Subtitles/build.sh
Tools/DiscMenu/build.sh
Tools/generate-project.sh
open ELEnglish.xcodeproj
```

在 Xcode 中选择 ELEnglish，按 ⌘R 运行，⌘U 运行模块测试。工程脚本自动校验并使用 XcodeGen 2.49.1。播放会话测试单独运行。菜单测试缺少测试盘时会跳过。

```bash
source build/tools/bin/activate
export PIXON_TEST_FFMPEG="$(command -v ffmpeg)"
python3 Tools/DiscMenu/test/make_discs.py
swift test --package-path Packages/PlaybackKit --no-parallel
swift test --package-path App --scratch-path App/.build --no-parallel --filter PlaybackSessionTests
```

字幕库需要 Meson 1.11 或更高版本。首次编译、清空 build 目录或更新字幕构建脚本后，先运行 `Tools/Subtitles/build.sh`。脚本校验源码并为 Intel 和 Apple 芯片重新编译六个库，生成 `build/swift-libass` 供 Xcode 和 Swift 测试使用。

## 代码与数据

- [播放会话](App/Sources/Player/PlaybackSession.swift)统一管理片源、播放状态和进度。窗口缩放和全屏切换只调整显示，不能重载片源或重建引擎。
- [PlaybackCore](Packages/PlaybackCore) 定义播放协议，[PlaybackKit](Packages/PlaybackKit) 对接引擎和原盘菜单。[LearningCore](Packages/LearningCore) 处理字幕和学习逻辑，不依赖具体引擎。
- 布局和本机凭据位于 `~/Library/Application Support/ELEnglish/`。调试版和临时签名版使用未加密文件，其他构建默认使用钥匙串。启用 `credentials.localOnly` 前需将凭据迁移至 `LocalCredentials/`，启用后不再回读钥匙串。详见[凭据存储规则](Packages/MediaServerKit/Sources/MediaServerKit/CredentialStore.swift)。
- 图片和媒体库缓存位于 `~/Library/Caches/app.elenglish/`，字幕缓存位于 `~/Library/Caches/ELEnglish/Subtitles/`。

## 打包与发布

日常本机安装复用固定的编译目录。脚本在临时目录里打包并验签，整包替换 `/Applications/Pixon.app`，随后清理旧版。账号、设置和学习记录保留，不额外生成 DMG 或备份。运行中的 Pixon 下次启动时使用新版。

```bash
arch="$(uname -m)"
xcodebuild -project ELEnglish.xcodeproj -scheme ELEnglish -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/DerivedData \
  ARCHS="$arch" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build &&
  bash Tools/package-macos.sh build/DerivedData/Build/Products/Release/Pixon.app "$arch" --install-local
```

需要分发时，从通用 Release 构建生成两种安装包。

```bash
xcodebuild -project ELEnglish.xcodeproj -scheme ELEnglish -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build
app=build/DerivedData/Build/Products/Release/Pixon.app
bash Tools/package-macos.sh "$app" x86_64 build/Pixon-Intel-x86_64.dmg
bash Tools/package-macos.sh "$app" arm64 build/Pixon-Apple-Silicon-arm64.dmg
```

推送 `master` 或 `v主版本.次版本.补丁版本` 标签会触发[自动发布](.github/workflows/build-macos.yml)。如果推送到 `master` 的改动仅涉及 `README.md` 和 `docs/`，则跳过打包。Intel 和 Apple Silicon 并行打包，两个安装包均校验通过后发布。打包流程不运行测试。只想生成安装包时，手动运行工作流并取消勾选「发布到 GitHub Release」。日常补丁号[自动计算](.github/scripts/version.sh)，切换版本系列时再改 [project.yml](project.yml)。
