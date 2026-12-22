# Pixon

macOS 上的看剧学英语播放器：片源来自 Emby，底层播放对标 Infuse / SenPlayer，上层做逐句精听、点词查词、影子跟读。

- 竞品调研：[docs/macos-player-research.md](docs/macos-player-research.md)
- 技术选型：[docs/tech-stack.md](docs/tech-stack.md)
- 字幕与学习层设计：[docs/subtitle-learning-design.md](docs/subtitle-learning-design.md)

## 运行

需要 Xcode 26、XcodeGen、Meson、Ninja 和 Ant（`brew install xcodegen meson ninja ant`）。JDK 17 由构建脚本自动下载。Xcode 工程由 `project.yml` 生成，不纳入版本管理。

```bash
Tools/DiscMenu/build.sh
xcodegen generate
```

```bash
open ELEnglish.xcodeproj
```

在 Xcode 里选择 ELEnglish scheme 运行（⌘R），测试用 ⌘U。也可以用命令行：

```bash
xcodebuild -project ELEnglish.xcodeproj -scheme ELEnglish -derivedDataPath build/DerivedData test
```

单个模块可以在它的目录里直接 `swift test`，例如 `Packages/LearningCore`。

## 播放缓存

「设置 → 播放缓存 → 磁盘缓存上限」对普通视频和原盘都生效，默认 512 MB。更改后下次播放生效。播放缓存按需写入本机临时文件，结束播放时释放。远程原盘的读盘数据和可跳转片段分别使用总额度的四分之一和四分之三。

## 蓝光和 DVD 原盘菜单

在「设置 → 蓝光原盘 → 默认进入方式」选择「正片」或「蓝光菜单」。本地和 Emby 蓝光 ISO、本地 BDMV 文件夹默认播放正片。选择蓝光菜单后，如果碟片没有可用菜单，会自动播放正片。DVD 仍默认播放正片。

点控制栏的光碟按钮进入碟片菜单，使用鼠标或方向键和回车操作。按 Esc 返回原播放位置，按删除键回到碟片主菜单，M 调出碟片提供的弹出菜单，S 跳过片头。旁边的标题按钮可以直接选择其他版本、花絮和章节。

Java 交互菜单（BD-J）使用随应用附带的精简 Java 17，无需另外安装。加密盘不支持。修改 `Tools/DiscMenu/` 下的菜单进程代码后需重新运行 `Tools/DiscMenu/build.sh`。菜单测试还需要 ffmpeg，先运行 `python3 Tools/DiscMenu/test/make_discs.py` 生成测试盘，缺少时相关测试会跳过。

## 自动打包与版本

在「关于本机」中查看芯片。Apple M 系列选 `Apple-Silicon-arm64`，Intel 处理器选 `Intel-x86_64`。两种版本都要求 macOS 15 或更高版本。

本地打包从同一份未签名的通用 Release 构建分别提取两种架构，在临时副本中保留对应的程序、解码库和蓝光菜单运行时。脚本会核对架构和导出符号并校验镜像。排查崩溃时请保留原构建和对应的 dSYM。

```bash
app=build/DerivedData/Build/Products/Release/Pixon.app
bash Tools/package-macos.sh "$app" x86_64 build/Pixon-Intel-x86_64.dmg
bash Tools/package-macos.sh "$app" arm64 build/Pixon-Apple-Silicon-arm64.dmg
```

推送 `master`、推送 `v*` 标签或手动运行 `Build unsigned Pixon app`，会并行执行测试、Intel 编译和 Apple Silicon 编译。五个模块的测试和两个安装包的校验全部通过后，才会发布到同一个 [GitHub Release](https://github.com/atomjaylee/LingoFrame/releases)。手动运行时取消勾选「发布到 GitHub Release」可只测试和打包。

构建机按工具链和目标架构缓存蓝光组件、依赖和编译中间文件。每次都会运行测试，重新写入版本号、打包并校验镜像。缓存命中情况可在运行摘要中查看。

- 普通构建：以 `project.yml` 的 `CFBundleShortVersionString` 为基础，补丁号加上本工作流的 `GITHUB_RUN_NUMBER`。例如基础版本 `0.1.0` 的第 12 次运行得到 `0.1.12`。
- 构建号：`运行序号.重试次数`，例如 `12.1`；重跑同一次任务时应用版本不变，构建号成为 `12.2`，新的 DMG 追加到同一个 Release。
- Release 标签例如 `v0.1.12`。DMG 文件名包含应用版本、构建号和 `Intel-x86_64-unsigned` 或 `Apple-Silicon-arm64-unsigned`。
- 版本标签构建：必须使用 `v主版本.次版本.补丁版本`（例如 `v0.2.0`），应用直接采用标签版本。
- 所有构建都没有 Developer ID 签名和 Apple 公证。
- 失败运行也占用序号，版本允许跳号。自动计算只修改 CI 中生成的 Info.plist，不向仓库回写提交。

日常补丁版本不需要手动修改。进入新的版本系列时，将 `project.yml` 的基础版本改为例如 `0.2.0`；仅推送标签不会修改后续普通构建的基础版本。应用设置页、安装包与 Release 读取同一计算结果。

## 结构

| 位置 | 内容 |
|---|---|
| `App/` | App 入口、登录、媒体库、播放窗口、设置 |
| `Packages/LearningCore` | 字幕剧本模型、学习程序、命令与绑定、扩展注册中心（不依赖界面） |
| `Packages/DesignSystem` | Rex 设计令牌（颜色 / 字体 / 圆角 / 间距 / 阴影）、主题存储、Rex 组件、图片加载与取色 |
| `Packages/Workspace` | 面板注册、停靠布局、布局预设与存储 |
| `Packages/MediaServerKit` | Emby 客户端、设备能力描述、凭据存储、片源标签 |
| `Packages/PlaybackCore` | 播放协议、状态、轨道、缓冲区间和诊断模型 |
| `Packages/PlaybackKit` | AetherEngine 适配器、Apple 原生视频图层与软件解码兜底 |
| `Packages/TMDBKit` | TMDB 客户端（搜索、详情、图片与磁盘缓存） |

## 用户数据位置

| 内容 | 位置 |
|---|---|
| 布局和布局预设 | `~/Library/Application Support/ELEnglish/Layouts/` |
| 登录信息 | 默认使用钥匙串，调试版和临时签名版使用 `~/Library/Application Support/ELEnglish/dev-account.json` |
| 本机文件模式 | 启用 `credentials.localOnly` 后，所有构建和本机试播共用 `~/Library/Application Support/ELEnglish/LocalCredentials/` 下的 `accounts.json` 与 `tmdb.txt`。目录权限 700，文件权限 600，内容未加密。切换前需先迁移，文件为空时不会回读钥匙串。 |
| 图片与 TMDB 缓存 | `~/Library/Caches/app.elenglish/` |
| 字幕缓存 | `~/Library/Caches/ELEnglish/Subtitles/` |

## 设计系统

界面遵循设计系统 Rex（claude.ai 上的 Design System「Rex」）。令牌在 `Packages/DesignSystem/Sources/DesignSystem/Theme.swift`，
名称与 Rex 的 tokens.json 一一对应（kebab-case 改成 camelCase）；支持深色、浅色、跟随系统三种外观模式。

## 开发版调试工具

- 启动参数 `-debugRoute` 直接打开某个页面：`detail:<条目ID>`、`library:<媒体库ID>`、`play:<条目ID>`。

开发版收到分布式通知 `app.elenglish.debug.snapshot`（object 为输出目录）时，会把所有窗口渲染成 PNG，用于在没有录屏权限的环境里检查界面。视频画面不会出现在截图里。
