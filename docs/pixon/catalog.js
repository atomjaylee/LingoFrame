// 只使用公开的影视宣传图和演示数据。片源、播放进度、字幕与学习记录均为设计示意。
const art = {
  "sherlock": "w1280/8rvLEmdI4gLrMO1rLqbNdnNcPFE",
  "friends": "w1280/l0qVZIpXtIo7km9u5Yqh0nKPOr5",
  "office": "w1280/bY2J2Jq8rSrKm5xCFtzYzqFh44o",
  "crown": "w1280/8VXhcrl5z2I1zEU9X3pkkNrZlD",
  "young": "w1280/nlDBlCtorM7nx130wYnfR5ZmyLX",
  "hero": "original/rAiYTfKGqDCRIIqo664sY9XZIvQ",
  "inter-p": "w500/gEU2QniE6E77NI6lCU6MxlNBvIx",
  "is3": "w1280/xJHokMbljvjADYdit5fK5VQsXEG",
  "is4": "w1280/pbrkL804c8yAv3zBZR4QPEafpAR",
  "is9": "w1280/8sNiAPPYU14PUepFNeSNGUTiHW",
  "br": "w1280/ilRyazdMJwN05exqhwK4tMKBYZs",
  "br-p": "w500/gajva2L0rPYkEWjzgFlBXCAVBE5",
  "incept": "w1280/s3TBrRGB1iav7gFOCNx3H31MoES",
  "incept-p": "w500/oYuLEt3zVCKq57qu2F8dT7NIa6f",
  "robot": "w1280/v9acaWVVFdZT5yAU7J2QjwfhXyD",
  "robot-p": "w500/wTnV3PCVW5O92JMrFvvrRcV39RU",
  "opp": "w1280/fm6KqXpk3M2HVveHwCrBSSBaO0V",
  "opp-p": "w500/8Gxv8gSFCU0XGDykEGv7zR1n2ua",
  "mars": "w1280/lzMS0CI3FLQYC5EgJoWeIaEt0lm",
  "mars-p": "w500/4N94tiD7fLRHEl9z0OgruTBDorz",
  "dune1": "w1280/jYEW5xZkZk2WTrdbMGAPFuBqbDc",
  "dune1-p": "w500/d5NXSklXo0qyIYkgV94XAgMIckC",
  "nemo": "w1280/eCynaAOgYYiw5yN5lBwz3IxqvaW",
  "nemo-p": "w500/7nXuxfAyDwPrqSlqogLuNqGJJZ",
  "hunting": "w1280/xj1Sv1xm4Y0ydBueGuf10Y9qM0O",
  "hunting-p": "w500/oAZXx2Zt8Ikrm3BpLMsXYHRabWM",
  "sev-p": "https://static.tvmaze.com/uploads/images/original_untouched/548/1371406.jpg",
  "bear-p": "https://static.tvmaze.com/uploads/images/original_untouched/629/1574642.jpg",
  "ted-p": "w500/uPtfFJmTKHCfYW2NTIND8SBeZBa",
  "ted": "w1280/nE94ejEbzNCU48bW1oju0dqBONz",
  "is6": "w1280/3h1JZGDhZ8nzxdgvkxha0qBqi05",
  "gump-p": "w500/arw2vcBveWOVZr6pxd9XTd1TdQa",
  "is2": "w1280/bGksau9GGu0uJ8DJQ8DYc9JW5LM",
  "untouch-p": "w500/1QU7HKgsQbGpzsJbJK4pAVQV9F5",
  "sev11": "https://static.tvmaze.com/uploads/images/original_untouched/396/991497.jpg",
  "sev12": "https://static.tvmaze.com/uploads/images/original_untouched/396/991498.jpg",
  "sev13": "https://static.tvmaze.com/uploads/images/original_untouched/396/991499.jpg",
  "sev14": "https://static.tvmaze.com/uploads/images/original_untouched/398/996068.jpg",
  "sev15": "https://static.tvmaze.com/uploads/images/original_untouched/398/996070.jpg",
  "sev21": "https://static.tvmaze.com/uploads/images/original_untouched/552/1381306.jpg",
  "sev22": "https://static.tvmaze.com/uploads/images/original_untouched/552/1381307.jpg",
  "sev23": "https://static.tvmaze.com/uploads/images/original_untouched/553/1384260.jpg",
  "sev24": "https://static.tvmaze.com/uploads/images/original_untouched/555/1387724.jpg",
  "sev25": "https://static.tvmaze.com/uploads/images/original_untouched/555/1387573.jpg",
  "bear11": "https://static.tvmaze.com/uploads/images/original_untouched/413/1034362.jpg",
  "bear12": "https://static.tvmaze.com/uploads/images/original_untouched/465/1164943.jpg",
  "bear13": "https://static.tvmaze.com/uploads/images/original_untouched/465/1164944.jpg",
  "bear14": "https://static.tvmaze.com/uploads/images/original_untouched/465/1164945.jpg",
  "bear15": "https://static.tvmaze.com/uploads/images/original_untouched/465/1164946.jpg",
  "bear21": "https://static.tvmaze.com/uploads/images/original_untouched/465/1164933.jpg",
  "bear22": "https://static.tvmaze.com/uploads/images/original_untouched/465/1162969.jpg",
  "bear23": "https://static.tvmaze.com/uploads/images/original_untouched/465/1164935.jpg",
  "bear24": "https://static.tvmaze.com/uploads/images/original_untouched/465/1164936.jpg",
  "bear25": "https://static.tvmaze.com/uploads/images/original_untouched/465/1164937.jpg",
  "ted11": "https://static.tvmaze.com/uploads/images/original_untouched/342/856397.jpg",
  "ted12": "https://static.tvmaze.com/uploads/images/original_untouched/342/856398.jpg",
  "ted13": "https://static.tvmaze.com/uploads/images/original_untouched/342/856399.jpg",
  "ted14": "https://static.tvmaze.com/uploads/images/original_untouched/268/670419.jpg",
  "ted15": "https://static.tvmaze.com/uploads/images/original_untouched/269/672741.jpg",
  "ted21": "https://static.tvmaze.com/uploads/images/original_untouched/341/852868.jpg",
  "ted22": "https://static.tvmaze.com/uploads/images/original_untouched/341/852869.jpg",
  "ted23": "https://static.tvmaze.com/uploads/images/original_untouched/344/862256.jpg",
  "ted24": "https://static.tvmaze.com/uploads/images/original_untouched/346/866045.jpg",
  "ted25": "https://static.tvmaze.com/uploads/images/original_untouched/348/871312.jpg"
}
for (const [id, path] of Object.entries(art)) {
  if (!path.startsWith('https:')) art[id] = 'https://image.tmdb.org/t/p/' + path + '.jpg'
}
art.brand = '../../App/Resources/Assets.xcassets/AppIcon.appiconset/icon_128x128.png'

const episodes = {
  sev: [
    [['关于地狱的好消息',57],['半个循环',53],['永垂不朽',56],['真正的你',46],['光学与设计部的暴行',43]],
    [['你好，科贝尔女士',48],['再见，塞尔维格女士',46],['谁还活着',53],['荒野之行',50],['特洛伊木马',46]]
  ],
  ted: [
    [['初来乍到',31],['饼干',29],['独立报记者',30],['为了孩子',34],['晒痕',31]],
    [['再见，厄尔',34],['薰衣草',33],['做个正确的选择',36],['圣诞钟声',30],['彩虹',38]]
  ],
  bear: [
    [['规矩',28],['人手',31],['分工',29],['热狗',30],['谢里丹',25]],
    [['牛肉',29],['意面',30],['圣代',26],['蜜月',30],['汽水',33]]
  ]
}

const titles = {
  inter: ['星际穿越','Interstellar',2014,'科幻 · 冒险',169,'hero','地球逐渐失去生机。前飞行员库珀告别女儿，穿过土星附近的虫洞，寻找人类可以安家的下一颗星球。'],
  sev: ['人生切割术','Severance',2022,'悬疑 · 科幻',0,'sev11','马克在卢蒙公司带领一支小队。他们接受了切割手术，工作和生活的记忆彼此隔绝，直到一位老同事突然出现。'],
  br: ['银翼杀手 2049','Blade Runner 2049',2017,'科幻 · 悬疑',164,'br','一名新一代银翼杀手发现了一个埋藏已久的秘密。他走进荒废的城市，寻找失踪多年的前辈。'],
  ted: ['足球教练','Ted Lasso',2020,'喜剧 · 运动',0,'ted','一名美国橄榄球教练来到英国，接手一支英超球队。面对陌生的规则和怀疑的目光，他有自己的办法。'],
  robot: ['荒野机器人','The Wild Robot',2024,'动画 · 冒险',102,'robot','一场风暴将机器人萝斯送到一座荒岛。一次意外，让它开始学习如何在森林中照顾一只小雁。'],
  opp: ['奥本海默','Oppenheimer',2023,'剧情 · 历史',180,'opp','在沙漠深处的实验室里，一群科学家改变了世界。多年后，奥本海默不得不再次面对自己的选择。'],
  dune1: ['沙丘','Dune',2021,'科幻 · 冒险',155,'dune1','保罗跟随家族来到沙漠星球厄拉科斯。风暴之中，他必须在命运和选择之间找到自己的路。'],
  bear: ['熊家餐馆','The Bear',2022,'剧情 · 美食',0,'bear11','年轻主厨卡米回到芝加哥，接手哥哥留下的小餐馆。在嘈杂的厨房里，他试图重新建立秩序。'],
  incept: ['盗梦空间','Inception',2010,'科幻 · 悬疑',148,'incept','柯布能在梦中窃取信息。这一次，任务却要求他将一个想法植入别人的梦境。'],
  gump: ['阿甘正传','Forrest Gump',1994,'剧情 · 爱情',142,'is6','在等车的长椅上，阿甘向身旁的陌生人讲起自己一路奔跑的人生。'],
  hunting: ['心灵捕手','Good Will Hunting',1997,'剧情',126,'hunting','一位年轻的清洁工解开了走廊黑板上的数学难题。与心理学家肖恩的谈话，让他重新审视自己的未来。'],
  mars: ['火星救援','The Martian',2015,'科幻 · 冒险',144,'mars','马克被独自留在了火星。他得靠手里的工具和植物学知识，撑到下一次救援。'],
  nemo: ['海底总动员','Finding Nemo',2003,'动画 · 冒险',100,'nemo','小丑鱼马林离开熟悉的珊瑚礁，与健忘的多莉一起穿越大海，寻找儿子尼莫。'],
  untouch: ['触不可及','The Intouchables',2011,'剧情 · 喜剧',112,'is2','一次看似不合常理的招聘，让生活截然不同的两个人成为挚友。']
}
const ids = Object.keys(titles)
const recent = ['opp','bear','dune1','robot','incept','gump','mars','ted','hunting','nemo','br','sev','inter','untouch']
const sources = ['家庭影院','客厅媒体库']
const alternate = ['inter','br','dune1']
const secondary = ['robot','gump','hunting','ted','nemo']
const timeline = { inter:2892, sev:1125, br:6444, ted:752, robot:2190, incept:3780, bear:670 }
const currentEp = { sev:13, ted:12, bear:11 }
const levels = ['全部','A2 入门','B1 进阶','B2 高阶','C1 熟练']
const picks = {
  nemo:['海底总动员',1,'跟读简单的问答'],
  ted:['足球教练',2,'对比英美口音'],
  mars:['火星救援',3,'科技词汇与独白'],
  inter:['星际穿越',3,'理解时间与空间的表达'],
  friends:['老友记',1,'朋友之间的日常口语'],
  young:['小谢尔顿',1,'清晰的旁白与完整的句子'],
  office:['办公室',2,'同事之间的口语表达'],
  crown:['王冠',4,'正式场合的英式表达'],
  sherlock:['神探夏洛克',4,'练习快节奏的推理对白']
}
const dialogue = [
  [2868,'Look at the horizon.','看看地平线。','horizon','地平线'],
  [2875,'The light is fading.','光线越来越暗了。','fading','逐渐消失'],
  [2882,'How much time do we have?','我们还有多少时间？','time','时间'],
  [2887,'We have to move now.','我们得马上出发。','move','行动'],
  [2892,'Every second counts out here.','在这里，每一秒都至关重要。','counts','有重要性，起作用'],
  [2897,'Can you make it back to the ship?','你能赶回飞船吗？','make it','成功到达'],
  [2903,'Stay close to me.','跟紧我。','close','靠近'],
  [2909,'The current is getting stronger.','水流越来越急了。','current','水流'],
  [2914,'I can see the lights.','我能看见灯光了。','lights','灯光']
]

// 每张设计图都可以从目录单独进入。最后一列同时用作图册的图注。
const boards = [
  ['home','首页','首页主图留给上次没看完的片子。继续播放回到原位，点影片详情才展开介绍。'],
  ['library','媒体库','先看作品。电影和剧集可以一起浏览，也可以按类型、来源、观看状态筛选。'],
  ['filter','筛选片库','选择条件后立即预览结果，清空筛选即可恢复。返回时保留筛选和滚动位置。'],
  ['search','全局搜索','按 ⌘ K 搜片名、英文名或收藏的台词。结果按用途分组。'],
  ['empty','未找到影片','保留搜索词，区分片库没有收录和部分来源离线。'],
  ['detail','电影详情','整个页面只保留一个主播放动作。其他版本与原盘入口紧邻播放键。'],
  ['versions','选择片源','先选来源和画质，再按相同时间点续播。只有已确认时间轴一致的版本才共用进度。'],
  ['series','剧集详情','直接接上上次看的那一集，也可以切季后点任意一集播放。'],
  ['later','稍后看','保存的是整部作品。取消稍后看不会清空观看记录。'],
  ['history','观看记录','同一部作品只留最近的观看位置。点横图回到正片，点片名看详情。'],
  ['player','沉浸播放','观看时收起应用导航。进度条、播放键和字幕控制留在画面下方。'],
  ['tracks','音轨与字幕','音轨、主字幕和副字幕同时可见。普通播放字幕和学习用的字幕分开设置。'],
  ['chapters','原盘与章节','原盘才显示光碟入口。按章节跳转和打开原盘菜单分开，菜单内容由光碟提供。'],
  ['next','片尾接播','倒计时在片尾出现，允许立即播放下一集或留在当前集看完片尾。'],
  ['learn','逐句学习','打开学习面板时保持播放位置。点一句跳到原声，单句可以循环或在句末暂停。'],
  ['word','查词与收藏','点高亮词看释义。单词与整句分别收藏，都会保留出处和原声位置。'],
  ['study','学习空间','继续学习回到上次那句话。待复习的内容独立显示，不打断日常观影。'],
  ['discover','按难度选片','先列出现在能看的作品。没有片源的推荐单独列出，保留适合学习的理由。'],
  ['missing','暂未入库','看得到介绍但没有片源时，提供打开本地文件或连接媒体库的入口。'],
  ['notes','学习笔记','在生词和台词之间切换，按原片时间回放。复习片段单独计时。'],
  ['clip','原声片段','从笔记回到这句话，单独回放几秒。关闭后停在笔记列表原来的位置。'],
  ['review','原句复习','先听原句、回想空缺的单词，再揭晓答案并自己判断是否记得。'],
  ['answer','复习答案','忘记的词本轮再见。记得的词退出本轮，回放片段不覆盖正片进度。'],
  ['calendar','学习日历','选择一天查看当日学习的影片和时长，点记录回到学习位置。'],
  ['welcome','首次打开','可以直接打开本地文件、原盘，或连接 Emby。影视资料配置不挡住首次播放。'],
  ['local','本地播放','文件和蓝光目录从同一入口打开。示例只预览选择后的流程，不读取真实文件。'],
  ['sources','媒体来源','在这里连接、检查和重试。常用浏览路径无需先选服务器。'],
  ['add','连接 Emby','用示例连接演示检查与添加，不收集账号密码，失败时保留填写内容。'],
  ['offline','断线与恢复','明确指出哪一个来源断开，其他来源与本地播放仍可使用。'],
  ['settings','播放设置','把播放默认值放在一处，并标注哪些选项下次播放生效。'],
  ['light','浅色片库','浅色模式保留相同的导航和卡片尺寸。沉浸观看仍使用深色背景。'],
  ['compact','小窗口','宽度收窄后折叠侧栏，减少横向卡片数量，保留标题和播放动作。'],
  ['system','视觉与操作规范','用同一套字体、间距、颜色和组件状态组织各页。']
]
