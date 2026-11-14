# TouchBarPlayer

[English](README.md) | 简体中文

给带 Touch Bar 的 Mac 用的网页视频控制条。它把「上一集 / 后退 10 秒 / 播放暂停 / 前进 10 秒 / 下一集 / 倍速」放到 Touch Bar 上，并提供菜单栏里的媒体面板（封面、标题、可拖动进度条）。

解决的具体问题：浏览器播放网页视频时，非全屏状态下 Touch Bar 只有播放/暂停，没有进度条；只有进入原生全屏（AVKit）才会出现系统进度条。这个应用用系统级 Touch Bar 接口自建了一条常驻控制条。

页面里的倍速、上下集、封面兜底通过 Apple 事件执行 JS 完成。完整支持 Safari、Chrome、Edge；共享 Chromium AppleScript 接口的浏览器（Brave、Vivaldi、Arc 等）走同一通道；操作目标会自动跟随系统「正在播放」所属的浏览器。

## 功能

**Touch Bar**

- 上一集 / 下一集
- 后退 10 秒 / 前进 10 秒
- 播放 / 暂停（点击立即翻转图标，不等系统回传）
- 倍速循环：`1 → 1.25 → 1.5 → 2 → 0.5 → 0.75 → 1`，按钮显示当前倍速；页面里改了倍速，触控栏会在 2 秒内自动跟上
- 直播等没有总时长的媒体照常保留控制条，但后退/前进 10 秒会禁用
- 非浏览器媒体（音乐、播客）自动禁用倍速与上一集/下一集，避免误控后台浏览器
- 整组居中，倍速贴右侧
- 所有按钮带 VoiceOver 可读标签
- 右侧 Control Strip 常驻图标：只要 **Show Control Bar on Touch Bar** 保持勾选，它就一直在；点一下展开完整控制条。点控制条上的关闭箱只做最小化（图标保留、勾选不变），不会等同于取消勾选。取消勾选后，控制条和图标同时从触控栏移除。最小化状态只保留到当前视频结束

**菜单栏面板**

- 左键点菜单栏图标：只开/关媒体面板，不改变触控栏上的任何东西；再点一次关闭，点其他位置也会自动收起
- 右键点图标：菜单（Show Control Bar on Touch Bar / Only When Browser Is Frontmost / Auto-Sync Speed from Page / Playback Speed / Page Control Setup… / Open Log / About / Quit）。Show Control Bar on Touch Bar 是总开关：勾选=启用控制条和常驻图标，取消=两者都移除；状态会记住，下次启动保持
- Playback Speed 子菜单可直接选 0.5x–2.5x，不用反复点倍速按钮循环
- 面板内容：封面、视频标题、可拖动进度条、已播时间与总时长、五个功能按钮、倍速按钮；直播等无时长媒体把总时长位置显示为 `LIVE`
- 点封面：跳到系统「正在播放」对应的应用。浏览器会先按媒体标题匹配标签标题；对不上时再读取各标签页的 `mediaSession` 标题，并按 video 的播放状态（播放中、已开始但暂停）挑出最可能的那一个，切到该标签并前置窗口；全都对不上时只把浏览器带到前台。连续点击只保留最后一次请求，排队中的旧请求直接丢弃
- 面板与 Touch Bar 共用同一套处理方法，任何一侧操作两侧同步

**数据来源**

- 播放状态、时长、进度、封面：macOS 私有框架 `MediaRemote`（系统「正在播放」），并订阅它的 Now Playing 变化通知
- 倍速、上一集/下一集、封面兜底：通过 Apple 事件在当前使用的浏览器里执行 JS，直接操作页面里的 `<video>` 和播放器按钮
- 同源 iframe 会递归查找，因此在 iframe 里嵌入播放器的站点也能工作

已验证的站点：哔哩哔哩、Vidhub、抖音。其他使用标准 `<video>` 的站点一般也能用。

## 系统要求

- macOS 11 及以上；当前版本在 macOS 13.7.8 上实测。需要带 Touch Bar 的 MacBook Pro（14/16 英寸机型没有 Touch Bar）
- Universal 二进制：Intel 与 Apple 芯片（含 13 英寸 M1/M2 MacBook Pro）原生运行
- 浏览器支持：
  - **完整页面控制**（倍速、上下集、封面兜底）：Safari、Chrome、Edge
  - **同通道支持**（使用 Chromium 的 `execute javascript` 接口，未逐一验证）：Brave、Vivaldi、Chromium、Arc
  - **仅系统媒体命令**（播放/暂停、快进/快退、进度跳转）：Firefox、Opera 等没有 AppleScript JS 通道的浏览器

页面控制跟随系统「正在播放」所属的浏览器；如果正在播放的是音乐、播客等非浏览器应用，不会误控后台浏览器（来源查询不可用时才退回最近使用的浏览器）。

## 安装

### 预编译版本

1. 从 [Releases](https://github.com/KBDZequalsCK/TouchBarPlayer/releases/latest) 下载最新的 Universal 版本（Intel + Apple 芯片通用）。
2. 解压后把 `TouchBarPlayer.app` 放到 `/Applications`（或任意目录）。
3. 应用使用 ad-hoc 签名、未经过公证。首次启动请右键点击应用并选择「打开」，或在 系统设置 → 隐私与安全性 中允许。

首次使用需要授权两处：

1. **在你要用的浏览器里允许来自 Apple 事件的 JavaScript**（每个浏览器只需设置一次）
   - **Safari**：Safari → 设置 → 高级 → 勾选「显示网页开发者功能」，再在菜单栏选择 **开发 → 允许来自 Apple 事件的 JavaScript**
   - **Chrome / Edge**：菜单栏 **视图 → 开发者 → 允许 Apple 事件中的 JavaScript**
   - 其他 Chromium 浏览器：菜单路径类似，均为「开发者 → 允许 JavaScript from Apple Events」
2. 首次点倍速或上下集时，系统会弹「TouchBarPlayer 想要控制 …」，点**允许**
   （可在 系统设置 → 隐私与安全性 → 自动化 中查看）

右键菜单里的 **Page Control Setup…** 会按当前浏览器显示对应步骤；如果某项权限没开，点倍速或上下集时也会弹出提示。若该浏览器没有 AppleScript JS 通道，应用会保持系统媒体命令可用，并自动停止再尝试页面控制。

设为登录自启：系统设置 → 通用 → 登录项 → 添加 `TouchBarPlayer.app`。

> 如果移动了应用所在文件夹，登录项里的旧路径会失效，需要重新添加。

## 从源码编译

```bash
git clone https://github.com/KBDZequalsCK/TouchBarPlayer.git
cd TouchBarPlayer
./build.sh            # 编译 + 签名
./build.sh --restart  # 编译、签名并重启应用
```

构建产物是 Universal 二进制（x86_64 + arm64），开启 `-O2` 与 `-Wall -Wextra`，并先输出到临时目录；编译失败不会破坏现有的应用包。

默认使用钥匙串里名为 `TouchBarPlayer Self-Signed` 的证书签名。可以在钥匙串访问里通过「证书助理 → 创建证书…」新建一个「代码签名」证书，名字保持一致；创建后双击证书，在「信任 → 代码签名」里选「始终信任」，否则 `codesign` 不会把它算作有效身份。这样重建后的签名身份不变，自动化的授权不会每次失效。也可以显式指定证书：

```bash
CODESIGN_IDENTITY="Apple Development: you@example.com" ./build.sh
```

找不到证书时会退回 ad-hoc 签名，此时每次重建都可能需要重新确认自动化权限。

## 目录结构

```
TouchBarPlayer/
├── main.m                  # 全部源码（单文件）
├── Info.plist              # 应用配置：LSUIElement、Apple Events 用途说明
├── build.sh                # 编译 + 签名 + 可选重启
├── TouchBarPlayer.icns     # 应用图标
├── AppIcon.iconset/        # 图标源文件
├── make_icon.swift         # 图标生成脚本
├── README.md               # 英文说明
└── README.zh-CN.md         # 本文件
```

`TouchBarPlayer.app` 是构建产物，不纳入仓库；请从 Releases 下载，或用 `./build.sh` 生成。

## 工作方式

- 界面由 Now Playing 通知驱动：信息、来源应用、播放状态任一变化都会触发一次去抖查询（至少间隔 120 ms，且距上次查询至少 500 ms）；通知接口不可用时退回纯轮询
- 轮询间隔自适应：面板打开 1 秒；控制条展开且播放中 2 秒、暂停 4 秒；其余 5 秒，只用来刷新进度和兜底
- MediaRemote 查询带 2 秒超时保护：偶发不回调时会自动重试，过期回调按代次丢弃；来源查询同样有超时与代次保护，连续 5 次查不到才清空来源
- 封面在后台生成最长边 256 px 的缩略图，并按数据长度与首尾字节指纹判断是否变化，不再每次复制整张原图；切换视频立即清掉旧封面，避免显示上一个视频的图
- Touch Bar 通过 `NSTouchBar` 的 system modal 接口挂载，使用 flexible space 让控件组居中
- 所有 `MediaRemote` / `DFRFoundation` 私有接口都在运行时查找；系统升级后框架缺失或改名时，应用仍能启动，只是失去对应媒体功能
- Show Control Bar on Touch Bar 是总开关，也是持久化设置：勾选期间 Control Strip 图标常驻，不管控制条是展开、最小化，还是暂时没有媒体；没有媒体时点图标不会展开空控制条。取消勾选后控制条和图标一起从触控栏移除，下次启动也保持移除状态
- 控制条上的关闭箱只做“最小化”：隐藏控制条、保留常驻图标和勾选状态；点图标即可恢复。只有取消勾选才会连图标一起移除
- 菜单栏左键只控制媒体面板，不改变触控栏；右键勾选、Control Strip 图标、控制条关闭箱各自职责固定，不再互相绕过
- 勾选 Show Control Bar on Touch Bar 后，控制条会等状态菜单关闭再展开，避免菜单占用触控栏时 present 失败
- 手动最小化只在当前视频内有效：媒体结束或换到新视频时自动恢复展开，不会一次最小化后整场会话都不再出现
- 页面控制跟随系统 Now Playing 的来源：Safari 通过 WebKit GPU 进程的 parent bundle 识别，Chromium 系直接取 client bundle；音乐、播客等非浏览器来源会禁用页面控制。打开菜单栏面板时也沿用这个目标。有通知时来源查询降为 20 秒一次兜底，应用切换通知会立即触发
- 倍速优先寻找所有标签页里正在播放的 video，只修改播放中的那个；全都没有播放时才回退当前标签页
- 上一集/下一集：在系统 Now Playing 匹配到的标签页里执行（匹配顺序与点封面相同），而不是浏览器当前标签页；匹配失败回退当前标签页，仍未点到按钮再用系统上一集/下一集命令。页面内先按站点选择器（B 站、YouTube、Netflix、Plyr、ArtPlayer、XGPlayer 等）找播放器按钮，再按 `aria-label`/`title`/文本里的「下一集 / 上一集 / Next Episode」在播放器区域内通用查找，优先点击视口内可见、未被禁用的那个
- 倍速：直接设置 `video.playbackRate`。打开面板时反读一次页面真实倍速，保证显示一致；同一标题与来源的扫描结果缓存 5 秒，反复开关面板不会重复跑脚本
- 点封面：先按系统上报的媒体标题匹配标签页标题（精确优先，再双向包含）；没有命中时逐个标签页读取 `navigator.mediaSession.metadata.title` 再匹配一次，仍没有则按视频状态（播放中 > 已开始但暂停）挑一个，切到该标签并前置窗口；全部失败或没有标签页权限时只激活来源应用。回退扫描会跳过非 http(s) 页面，单页超时 2 秒、总超时 10 秒；日志区分“找不到匹配标签页”和脚本执行失败
- 封面：优先用系统给的艺术图；系统没给时，从页面 `video.poster` 或 `og:image` 下载兜底，下载时带上页面自身的 origin 作 Referer，校验图片类型并限制在 5 MB；下载使用临时会话，不写入应用磁盘缓存，下载后同样只生成缩略图
- 部分站点（如抖音自动播放）系统始终上报 `PlaybackRate = 0`，此时改为读取页面 `video.paused` 判断播放状态；暂停后的探测按 5 → 10 → 20 → 30 秒逐次退避，检测到变化或收到系统通知立即恢复 5 秒
- 直播/无时长媒体：只要有标题就保留控制条，不按 `duration = 0` 清空；进度条右侧显示 `LIVE`，快进/快退按钮禁用
- 非浏览器媒体：倍速、上一集/下一集按钮置灰，播放按钮只跟随有无媒体

## 资源占用

- 内存：启动后约 19 MB，打开过一次菜单栏面板后约 27 MB（面板视图常驻），空闲 CPU 约 0%（本机 Intel Mac / macOS 13.7.8 实测；旧版实测约 29 MB）
- 磁盘：日志写入 `~/Library/Logs/TouchBarPlayer.log`，权限 0600，每次启动清空重写；三个菜单开关保存在 `NSUserDefaults`。封面兜底下载使用临时会话，不写入应用磁盘缓存。日志句柄常驻、逐行 flush，菜单里的 **Open Log** 可直接打开。启动首行记录版本号与构建时间
- 单实例运行：重复启动会直接退出，避免两个进程抢同一个 system modal 控制条和 Control Strip 图标
- 不缓存历史视频，封面只保留当前一张 256 px 缩略图
- AppleScript 只在以下情况执行：打开面板、切换视频取封面、点封面跳转，以及目标浏览器在前台且视频播放中每 2 秒同步一次页面状态；系统恒报 `PlaybackRate = 0` 的站点播放中每 3 秒确认一次，暂停后按 5 → 10 → 20 → 30 秒退避
- 倍速同步只查目标浏览器当前标签页；目标浏览器不在前台、没在播放、或无媒体时完全不发 AppleScript。面板倍速扫描 5 秒内复用同一标题与来源的结果
- 右键菜单的 Auto-Sync Speed from Page 可整体关闭后台倍速同步（关闭后仍可点倍速按钮手动切换）
- 页面控制通道被系统或浏览器拒绝后，后台同步会降低重试频率；用户主动点倍速/上下集时会给出一次对应设置提示

## 已知限制

- **Control Strip 位置有限**：Show Control Bar on Touch Bar 勾选后，右侧 Control Strip 会常驻本应用的图标；但 Control Strip 通常只提供一个第三方图标位置，如果系统「正在播放」已经占用，图标可能暂时不显示，此时可从菜单栏取消再勾选 Show Control Bar on Touch Bar 重试
- **依赖私有 API**（`MediaRemote`、`NSTouchBar` system modal、`DFRFoundation` 的 Control Strip 接口），不能上架 App Store，系统升级后可能失效
- **倍速显示与站点自身 UI 不同步**：抖音等站点不监听外部对 `playbackRate` 的修改，其界面的倍速文案不会刷新，但实际速度已改变
- **Firefox / Opera 等浏览器**：系统媒体命令（播放/暂停、快进/快退、跳转）可用，但倍速和上下集不可用，因为不提供 AppleScript JS 通道
- **多个浏览器同时播放**：系统只暴露一个 Now Playing 来源，应用只能跟随它，另一个浏览器的页面可能不受控制
- **封面跳转依赖页面可执行 JS**：标签页定位靠「标签标题 → 页面 `mediaSession` 标题 → 视频播放状态」三级匹配，需要在浏览器里允许 Apple 事件执行 JavaScript；如果站点既没设置 `mediaSession` 标题、视频也都还没开始播放，只能把浏览器带到前台
- **页面控制需要按浏览器分别授权**：换用另一个浏览器时，需要在那个浏览器里再开启一次「允许 Apple 事件中的 JavaScript」，并确认自动化权限
- **上一集/下一集仍依赖页面里的按钮**：已内置 B 站、YouTube、Netflix、Plyr、ArtPlayer、XGPlayer 等选择器，并会按 `aria-label`/`title`/文本里的「下一集 / 上一集 / Next Episode」在播放器区域内通用查找；纯图标且没有可读标签的播放器仍需在 `switchEpisode:` 里补充选择器
- **仅带 Touch Bar 的机型**：14/16 英寸 MacBook Pro 没有 Touch Bar，应用仍可运行，但没有控制条界面
- **Ad-hoc 签名**：没有稳定签名身份时，每次重建都可能需要重新确认自动化权限；按上文创建自签名证书可避免
