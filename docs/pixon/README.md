# Pixon · Mac 版设计稿

[打开交互原型](./index.html)　点左上角 Pixon 或按 G 打开 33 张设计图的目录。建议从《星际穿越》续播，点「逐句学习」后收藏一句台词，再到「学习空间 → 笔记」回放。

播放用静帧和计时器演示，示例台词集中在《星际穿越》47:48 至 48:34。媒体来源、连接检查、字幕与进度均为示例，刷新会重置。仓库版联网加载 [TMDB](https://www.themoviedb.org/) 和 [TVmaze](https://www.tvmaze.com/) 宣传图及 [Lucide](https://lucide.dev/) 图标，无需登录或构建。

## 先解决三个绕路的地方

| 现在的操作 | 新设计 |
| --- | --- |
| [首页先放推荐](../../App/Sources/Home/HomeView.swift#L64)，没配影视资料时先提示填密钥。[打开本地视频](../../App/Sources/App/AppCommands.swift#L31)藏在菜单里。 | 首次打开就能选文件或连接 Emby。看过片后，最大横幅留给最近没看完的作品。下面用横图接着看，用竖海报逛新入库。 |
| [资源库先列服务器](../../App/Sources/Library/LibraryPage.swift#L34)，[切换分区会清空返回路径](../../App/Sources/Library/MainShell.swift#L125)。 | 进片库就看作品，来源可筛选，添加和维护连接单独放。返回时保留筛选、滚动位置和选中的作品。 |
| [选版本会切换参数](../../App/Sources/Library/ItemDetailView.swift#L267)，但[点播放没带上所选版本](../../App/Sources/Library/MainShell.swift#L485)。 | 播放按钮写清从哪一集、哪个时间点继续。版本放在旁边，选好后实际播放的文件也要跟着换。 |

## 四款播放器各借鉴什么

在 Mac 上查看了 Pixon 和 SenPlayer 的实际入口。其余依据公开资料，未逐款上机测试。Rex 和 Forward 只作交互参考。

| 参考 | 借鉴到 Pixon 的做法 |
| --- | --- |
| [SenPlayer Mac 产品说明](https://apps.apple.com/cn/app/id6443975850?platform=mac) | 保留独立的本地文件入口。播放时能直接选主副字幕，想练听力再展开学习面板。 |
| [Infuse 8.5](https://firecore.com/blog/infuse-85-smarter-streaming) | 点播放直接开始，想换版本再选。搜索结果按电影、剧集分组。 |
| [Rex](https://apps.apple.com/cn/app/id6801583759) | 同一作品的多个版本共用一张海报。追剧时明确显示上次看到第几季、第几集。 |
| [Forward 指南](https://forward-2.gitbook.io/forward)与[布局技巧](https://forward-2.gitbook.io/forward/fu-lu-yi-qi-ta-shi-yong-ji-qiao) | 跨来源展示作品，首页按观看顺序排列内容，减少来回切库。 |

## 从看电影到学台词

```mermaid
flowchart LR
    A[首页] -->|继续观看| P[播放器]
    B[片库或搜索] -->|点海报| D[作品详情]
    D -->|选集或选版本| P
    D -->|暂时不看| W[稍后看]
    W --> D
    P -->|保存进度| H[观看记录]
    H -->|续播| P
    P -->|按需展开| S[学习面板]
    S -->|收藏词句| N[笔记]
    N --> R[复习原句]
```

学习页集中放在学、笔记、日历和复习，普通观影时只保留学习入口。

## 推荐落地顺序与验收

1. **先做首页、片库和返回。** 在 [1000 × 640 的最小窗口](../../App/Sources/App/ELEnglishApp.swift#L44)也能一键续播。点海报进详情，返回仍在原处。鼠标经过卡片不触发播放准备。
2. **再做搜索、版本和记录。** 用两个来源的同一部剧验证选集、换版和续播。一个来源离线时标明缺失范围，其他结果仍能用。移出稍后看不删观看记录。
3. **最后接通学习和复习。** 从字幕收藏一句台词，在笔记里能找到出处。复习只播[原句片段](../../App/Sources/Library/StudyPage.swift#L523)，回首页续播时正片进度不变。
