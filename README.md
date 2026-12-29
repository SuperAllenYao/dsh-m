# DSH-m

从 iPhone 远程接入 Mac 上的 [DeepSeek Harness](https://deepseek.com) 桌面。

DSH-m 通过自托管、TLS 证书钉扎的桥接，把 iPhone App **DSH-m** 连接到 Mac 上的 DSH 桌面。你可以在手机上浏览工作区与会话、阅读实时数据流、处理审批与用户提问、接收推送通知，并远程切换会话的权限预设 —— 无论身处同一局域网，还是通过自己在公网部署的 relay。

## 安装（DSH 桌面端插件）

在 DSH 桌面端打开 **插件 → 添加插件**，粘贴本仓库地址即可安装：

```text
https://github.com/SuperAllenYao/dsh-m
```

安装完成后重启 DSH 桌面端，在设置页的「DSH-m 手机连接」里扫码配对 iPhone。插件包由仓库根目录的 `package.json` 声明（入口在 `packages/dsh-m-link`），安装不需要构建步骤；`packages/dsh-m-link/assets/relay` 提供「一键部署自托管中转」所需的 relay 资产。

## 状态

当前版本 **v2.33.0**（2026-12-29）。已交付的能力：

- **本轮（v2.33.0）**：适配 DeepSeek Harness 0.4.0-rc.1——升级桌面端插件后，已配对的手机无需重新配对即可继续连接，会话、模型与权限切换、文件与变更、审批与提问、推送和插件设置都保持可用；同一工作区新建会话复用已有空白会话不再堆积。手机新增会话全文搜索：当前 Mac 支持时，列表标题行出现搜索入口，可按标题、提问、回复、思考、工具调用与工具结果查找未归档会话，结果分批出现并高亮命中片段，点结果直接进入会话；返回保留关键词与滚动位置，支持中英文，索引未完成、无匹配、搜索未启用、连接中断等状态有明确提示与重试，搜索全程只读、不启动会话。同一主目录下的多个工作区折叠、置顶、滚动与刷新互不串组，旧折叠偏好延续，主目录变化后列表随之更新。
- **上一轮（v2.32.1）**：修复 App Store / TestFlight 版 DSHm 收不到推送通知的问题——升级桌面端插件并重启后，锁屏、通知中心与后台的回合结束、失败、审批、提问和测试通知都能正常送达。
- **上一轮（v2.32.0）**：适配 DeepSeek Harness 0.3.0——升级桌面端后手机连接插件可正常加载，配对、连接、会话、模型选择、文件变更与通知继续可用；旧版 App 无需升级即可继续选择模型；新版桌面端仓库检查较慢时文件变更页直接兜底不卡住；桌面端 0.3.0 下插件无法连接、模型列表打不开、部分会话内容显示不完整的问题修复。
- **上一轮（v2.31.0）**：会话详情底部换成一块毛玻璃面板，权限、模型、上下文、后台任务四个入口与输入框收进同一块区域，面板跟随键盘、不再遮挡消息；入口行与输入框的上下间距调匀，切换模型不易误触；设置页按「连接 / 通知 / 数据与诊断 / 语言与关于」四组重排，Mac 详情展开后能看到完整地址与证书；Mac 端插件页重排为七段骨架；修复长消息在底部极限下拉后首行被裁、部分加粗文字露出星号、点输入框偶发卡顿与键盘不出来、发送后输入框残留文字的问题。
- **上一轮（v2.30.0）**：正停在某个会话的聊天页面时，这个会话的新通知不再重复弹出（横幅、声音、通知中心都不会出现）；停在列表、看着别的会话或 App 在后台时照常提醒。首页「···」菜单里的「DSH 插件安装」入口不再显示多余的「新」字。
- **上一轮（v2.29.0）**：会话详情页头部一眼看到这台 Mac 的会话平均输出速度；官方账号登录时同一行还显示账号充值余额（金额与币种跟随账号）。App 与桌面插件全面支持简体中文 / English 切换——界面、推送通知、导出日志、错误提示立即跟随；英文界面不再夹杂中文，术语与桌面端一致；App 内的「DSH 插件安装」指引会按 App 语言展示对应语言的截图。修复手机在后台或已被系统回收时收不到「等待作答 / 等待审批」推送：桌面出现等待事件后约 10 秒内送达，点通知直达对应会话的待处理面板。
- **上一轮（v2.27.1）**：新安装的 Mac 默认就启用最快的连接方式，装好配对即生效、零配置；在第二台 Mac 上装好插件用手机配对后，也不会再被误报「设备已被撤销 / 需要重新配对」——配对完成就能正常连上；升级前已经被误标的 Mac，升级后点一次「重新配对」即可恢复。
- **上一轮（v2.27.0）**：一台手机可以同时连接多台 Mac——点开顶部的名字切换，各 Mac 的会话列表位置与草稿各自保留；同一台服务器只保留一份中转服务，新的 Mac 直接接入；服务器的对外地址变了，在部署页展开「更新对外地址」确认一次即可，手机重新扫码恢复连接；Mac 断开时原地显示「已断开」并自动重连。
- **v2.26.0**：会话历史不再「只显示最新几条」——点开推送通知进入会话、或手机锁屏很久再解锁回到会话时，更早的消息会自动补全，顶部有加载进度；断线重连后在作答面板提交不再报错（审批同样适用）；手机刚从长时间锁屏恢复时打开会话不再闪现「连接未就绪」，改为加载中并自动接续。
- **上一轮（v2.25.0）**：手机上可以直接查看文件与图片——点工具行文件名、变更列表里的路径或正文里的文件链接，底部面板打开带行号、只读的文件内容，长文件自动分页、末尾显示总行数，长行可左右滑动看行尾；点图片全屏预览原图，捏合/双击缩放、缩小自动回弹、左右滑动切换同组图片并显示第几张；子代理与后台任务列表按创建时间倒序；消息里的图片不再显示「图片加载失败」。
- **上一轮（v2.24.1）**：旧版桌面端上手机打开会话历史会失败的问题修复——插件会自动改用旧接口适配，手机端无需重新配对，也不需要升级 App，看历史不再偶发失败。
- **上一轮（v2.24.0）**：桌面端升级到 0.2.2 后，手机端查看历史会话与翻页改用桌面端的新接口，加载更稳；桌面端若退回旧版本，插件会自动回退到旧接口，手机端无需重新配对或升级。会话详情页的 Markdown 表格恢复列对齐显示，单元格不再挤成一行文字，表格比屏幕宽时可在表格内左右滑动查看。
- **v2.23.0**：手机与 Mac 两端一键导出网络日志——手机在设置页「网络日志」段导出并直接分享，Mac 在「DSH-m 手机连接 › 本地数据」卡片下载；连接、切网、重连过程自动记录（无需开关），手机保留最近 72 小时、上限 20MB，Mac 导出完整审计日志；重连超过 2 秒或多个候选全部失败时自动保留前后各 60 秒的异常快照 7 天；同一次连接在两端使用同一标识，便于跨端对账；修复 Mac 端推送服务连接超时时导致桌面端整体退出的问题。
- **v2.22.5**：子代理会话不再产生任何通知——子代理任务结束、等待审批或提问都不会再打扰通知中心与锁屏；从锁屏通知直接进入会话详情，状态条自动显示该会话原本选好的模型；更正 v2.22.4 说明中「子代理通知打开子代理详情」的误实现。
- **v2.22.3**：非同网络不再误判直连——手机与 Mac 不在同一个 Wi-Fi 时，只走服务器中转，Wi-Fi 下连不上与反复重连的问题解决；锁屏通知点进会话详情，历史消息稳定自动补齐；Wi-Fi 与 5G 切换后通常约 1 秒内恢复在线。
- **v2.22.2**：会话列表左滑按钮不再误闪——取消置顶的卡片回到分组位置、展开或收起工作区列表时，「置顶 / 归档」按钮不会先闪出来再被卡片盖住；按钮只在左滑时出现，点完收回即隐藏。
- **v2.22.1**：置顶 / 取消置顶动效重做——卡片沿同一条曲线连续让位，不再整屏弹跳或闪烁；列表底部置顶平滑下移、不留白；取消置顶的卡片回到分组位置；连续操作与动画中的列表刷新会立即让位给最新操作并接着播完。
- **v2.21.1**：Mac 端插件改为 DSH 标准插件安装（插件管理器安装、卸载、升级，重启不丢；安装包内置手机连接所需组件）；修复升级新版 DSH 后插件不可用、手机连不上的问题。
- **v2.21.0 六项**：会话列表左滑重做为系统级手感（跟手、松手停住、右滑收起、点外/点卡片收起、整滑不误触）；点置顶按「按钮先消失 → 卡片轻微回弹飞入并形变」播放、取消置顶立即归位且不再整屏闪烁；新建会话显示桌面端默认模型；运行中会话（含子代理）详情不闪退、滚动更跟手；列表卡片状态实时跟随；Mac 锁屏回来后约 1 秒自动重连。

**导航**

- **iOS 原生导航**：会话页的进入/返回走系统导航栈（`NavigationStack`，底层 `UINavigationController`）——左缘滑动返回与推入/弹出转场均为 Apple 官方动效；返回即时恢复常驻的工作区列表（无重建卡顿）；子代理详情返回直接显示活的父会话。
- 消息列表滚动中也能稳定触发左缘返回（手势仲裁对齐系统原生行为）。
- 历史加载期间页面保持可交互：顶部加载进度条走动时也能自由上下滑动、随时返回，不用等加载结束。

**连接与配对**

- 任意网络扫码配对：同一 Wi-Fi 自动走最快的局域网直连，直连不通或在移动网络下自动走中继（8 位配对码 / 二维码 / 自动配对 payload），带吊销能力的设备注册表。
- 配对体验：桌面二维码可点击放大、不会过期失效；扫码失败可直接重扫，失败提示一句话可操作。
- 配对一次即可长期使用：手机以插件自签 CA 证书为信任锚，插件升级、证书重签（局域网 IP 变化 / 到期续期 / 手动轮换）、桌面端重启、切换网络都不需要重新配对；只有主动吊销设备或显式轮换 CA 才需要。
- 连接稳定：首次启动链路就绪即进入；断线自动恢复（单 WSS 传输与断线恢复 `dsh-m/2`、按 origin 复用的 keep-alive 连接池）；待处理卡片在重连时不清空，重连后按事件 ID 幂等重投。
- 公网访问：在桌面设置页一键部署自托管 relay，部署后进程内激活隧道（无需重载插件）。
- 网络自适应：配对与连接都自动按当前网络选路径（直连优先、2 秒不通切中继）；连接成功后自动学习 Mac 的最新端点；网络环境变化（Wi-Fi / 蜂窝 / 热点 / Mac 局域网 IP 变更）时自动换路并即时重拨，Wi-Fi↔蜂窝双向切换约 1 秒内恢复连接；同一 Wi-Fi 下冷启动约 1.6s 连上。
- 下行内容压缩：蜂窝网络下同样的内容传得更快、更省流量；连接冲突时的等待从 1.5 秒缩短到约 0.8 秒，弱网下自动放宽。

**会话与交互**

- 工作区 / 会话浏览与实时流；会话列表轻量投影，首屏更快。
- 会话卡片左滑快捷操作：置顶、归档（归档带二次确认弹窗；按钮为纯图标，紧凑不占宽）。
- 会话状态一眼看清：列表卡片状态行与详情右上角用同一套状态图标（等待审批 / 等待作答 / 进行中 / 出错 / 未开始 / 空闲 / 离线），等待类状态轻轻呼吸；某一轮开始或结束，列表卡片立刻变化并自动置顶，不需要下拉刷新。
- 分组「+」一键新建会话并直达；未发送输入自动存草稿，回到该工作区继续；新建的草稿会话固定排在列表顶部，创建后立刻可见（与桌面端一致）；新建空白会话布局与有消息会话一致。
- 顶栏品牌与版本信息重排：版本号下沉第二行，两行与 logo 等高。
- 会话详情为一条平铺消息流（对齐 DSH 桌面端）：无 turn 卡片与按轮折叠；推理与工具调用按「过程组」平铺展开——组头显示「N 步 · 运行中 / 已完成」，点一下收起整组，收起/展开时组头停在原位不动；模型思考时思考内容在组内逐字增长（点开可看全文），工具尚未开始先显示「准备运行命令…」；文件变更卡在流尾；每行独立懒加载，下拉加载的新消息立即可见；消息区采用系统级循环复用列表，几千条消息的超长会话也能流畅快速滚动——历史加载进行中快速滑动几乎不掉帧，超长消息整条一次成型，巨型过程组（上百步）展开收起同样顺滑。
- 大会话的历史加载更快：进入会话即取、边取边显示，下一页提前预取；跨网（蜂窝 / 中继）打开大会话，历史加载从约半分钟降到约 1.3 秒，打开后约 0.4 秒内就能看到内容。
- 子代理与工具调用视图；子代理入口常驻数量，只有真实运行中才播放边框流光，运行期间新启动的子代理即时计入。
- 审批与用户提问：底部交互面板强制作答，可向下折叠查看会话输出，右上角状态图标指示这一刻的会话状态（等待审批 / 等待作答 / 进行中 / 出错 / 未开始 / 空闲 / 离线），等待审批或作答时可重新展开底部面板；多题问答一题一页（上一题 / 下一题、进度、单选自动前进、返回保留草稿、跳过与提交校验）；支持锁屏推送直接处理。
- 统一底部弹层（模型 / 权限 / 子代理 / 文件变更 / 思考 / 工具详情）：从屏幕底部全宽弹出、高度随内容自适应并含底部安全区，按住顶部触摸条下滑即可收起。
- 手机上切换会话权限预设（只读 ↔ 工作区可写 ↔ 完全访问）。
- 手机上切换会话的模型与推理等级（下一次请求生效）；面板只列出桌面端真实可切换的模型；桌面端切换模型后手机端会话页实时跟随，无需重新进入会话。
- 状态行与上下文窗口：会话权限 → 上下文容量 · 已用百分比（如 `1M · 53%`，四档颜色）→ 模型切换 → 子代理。

不包含：P2P 直连。公网访问依赖你自己部署的 relay。各版本的变更记录见 [release notes](docs/release-notes/)。

## 仓库结构

| 路径 | 内容 |
|---|---|
| `packages/dsh-m-link/` | macOS DSH 插件：3466 端口上的 TLS 桥接、配对、设备认证、透明远程桥接、APNs 发送、relay 部署引擎、桌面设置页 |
| `packages/dsh-m-relay/` | 用于公网访问的轻量 Go relay（控制通道 + bridge 端口段） |
| `apps/ios/` | SwiftUI iPhone App（`DSHm`）源码 |

## 源码仓库说明

本仓库公开插件源码、安装所需的打包声明（根目录 `package.json`、`packages/dsh-m-link/cordis.patch.yml`、`packages/dsh-m-link/assets/relay`）、README 与 release notes；App 的构建配置（XcodeGen 工程、`go.mod`）、单元/E2E 测试、部署脚本与密钥配置不在公开仓库内，因此 App 不能直接从本仓库构建。

## 安全说明

- 配对后的手机对你的 Mac 拥有**等同 owner 的控制权**（可在会话中执行工具）。请把任何已配对设备视为受信设备；手机丢失后，立即在 *设置 → DSH-m 手机连接 → 已配对设备* 中吊销。
- 优先使用局域网或你自建的 relay。生产 profile 中保持 `debug.enabled` 关闭；不要在公开仓库或提交中放置 APNs 密钥（`.p8`）、隧道密钥或配对 payload。
- 手机以插件自签 CA 证书为信任锚（配对时固定），并校验服务端证书链与有效期；每台配对设备拥有独立密钥；已吊销设备会被以 `auth/revoked` 拒绝。

## 许可

MIT

---

# English

# DSH-m

Remote access to your [DeepSeek Harness](https://deepseek.com) desktop from an iPhone.

DSH-m connects the iOS app **DSH-m** to your Mac's DSH desktop through a self-hosted, TLS-pinned bridge. Browse workspaces and sessions, read live streams, answer approvals and user questions, receive push notifications, and switch a session's permission preset remotely — from your LAN or through your own relay on the public internet.

## Install (DSH Desktop plugin)

In DSH Desktop, open **Plugins → Add plugin** and paste this repository address:

```text
https://github.com/SuperAllenYao/dsh-m
```

Restart DSH Desktop after it installs, then pair your iPhone from the "DSH-m phone connection" settings page. The package is declared by the `package.json` at the repository root (the plugin entry lives in `packages/dsh-m-link`), so installation needs no build step; `packages/dsh-m-link/assets/relay` ships the relay assets used by one-click self-hosted relay deployment.

## Status

Current version **v2.33.0** (2026-12-29). What ships today:

- **This release (v2.33.0)**: Compatibility with DeepSeek Harness 0.4.0-rc.1 — after updating the desktop plugin, previously paired phones keep working without pairing again: sessions, model and permission switching, files and changes, approvals and questions, push notifications, and plugin settings all remain available; creating a session in a workspace reuses an existing blank session instead of piling up duplicates. New full-text session search on iPhone: when the current Mac supports it, a search entry appears in the session list title row to find unarchived sessions by title, prompt, reply, thinking, tool calls, and tool results. Results arrive in batches with highlighted snippets and open the matching session; returning keeps the keyword and scroll position. Chinese and English are supported, and indexing in progress, no matches, search disabled, and connection interruption each have clear guidance and retry. Search is read-only and never starts a session. Workspaces sharing the same directory no longer interfere over collapsing, pinning, scrolling, or refreshing; existing collapse preferences carry over and lists follow workspace directory changes.
- **Previous release (v2.32.1)**: Fixed DSH-m from the App Store / TestFlight not receiving push notifications — after updating the desktop plugin and restarting, turn-end, failure, approval, question, and test notifications arrive normally on the lock screen, in Notification Center, and in the background.
- **Previous release (v2.32.0)**: Compatible with DeepSeek Harness 0.3.0 — after upgrading Desktop, the phone link plugin loads normally, and pairing, connections, sessions, model selection, file changes, and notifications keep working; older App versions can still list and switch models without upgrading; on Desktop 0.3.0 slow repository checks fall back gracefully instead of stalling; and the plugin connection, model list, and partial session content issues on Desktop 0.3.0 are fixed.
- **Previous release (v2.31.0)**: The session screen now has a frosted-glass bottom panel that gathers permissions, model, context, background tasks, and the input field in one place; it follows the keyboard and no longer covers messages. The spacing above and below the entry row is even, so switching models is less prone to accidental taps. Settings are regrouped into Connection / Notifications / Data & Diagnostics / Language & About, and Mac details show the full address and certificate. The Mac plugin page is reordered into its seven-section layout. Fixed: the first line of long messages being clipped after extreme pull-down at the bottom, some bold text showing literal asterisks, occasional lag with the keyboard not appearing when tapping the input, and text remaining in the input after sending.
- **Previous release (v2.30.0)**: while you are already viewing a session's chat, new notifications for that session no longer pop up (no banner, sound, or notification-center entry); notifications still arrive on the list, for other sessions, or when the app is in the background. The "Install DSH plugin" item in the home screen menu no longer shows a stray "new" suffix.
- **Previous release (v2.29.0)**: the session header shows this Mac's average output speed; with an official account signed in, the same line also shows the account's recharge balance (amount and currency follow the account). The app and the desktop plugin now fully support Simplified Chinese and English — the interface, notifications, exported logs, and error messages switch immediately, the English UI no longer mixes in Chinese and matches the desktop wording, and the in-app "Install DSH plugin" guide shows screenshots in the app's language. Fixed pending-answer and pending-approval notifications being missed while the phone was in the background or reclaimed by iOS: they now arrive within about 10 seconds and open the right session's pending panel.
- **Previous release (v2.27.1)**: a newly installed Mac now uses the fastest connection mode by default, with no configuration — it takes effect as soon as pairing completes. A second Mac is no longer falsely reported as "the device was revoked / re-pair required", and a Mac already marked before the update recovers after tapping "Re-pair" once.
- **Previous release (v2.27.0)**: one iPhone can connect to several Macs at once — tap the name at the top to switch, and each Mac keeps its own session-list position and drafts; a server keeps exactly one relay service and new Macs join it directly; if the server's public address changes, expand "Update public address" on the deploy page and confirm once, then rescan on the phone; a dropped Mac is shown as "Disconnected" in place and reconnects automatically.
- **v2.26.0**: session history no longer gets stuck showing only the latest few messages — when you open a session from a push notification or come back after a long lock, earlier messages are filled back in automatically with a progress bar; submitting an answer after a reconnect no longer fails (approvals too); opening a session right as the phone wakes no longer flashes a "connection not ready" error and instead keeps loading and continues on its own.
- **v2.25.0**: read files and preview images on your phone — tap a file name to open it read-only with line numbers and paged loading, tap an image for full-screen zoom and swipe; subagent and background-task lists are newest first; images in messages load reliably.
- **v2.24.1**: opening session history no longer fails when the desktop app is on an older version — the plugin adapts to the earlier interface automatically, so no re-pairing or app update is needed.
- **v2.22.5**: subagent sessions never produce notifications — a subagent finishing, waiting for approval or asking a question no longer interrupts the notification center or the lock screen; opening a session from a lock-screen notification shows its chosen model right away; corrects the wrong "subagent notification opens the subagent detail" claim in the v2.22.4 notes.
- **v2.22.4**: the chosen model now loads automatically when opening a session from a notification; background silent push is allowed again so background/locked refreshes arrive sooner; the system local-network service declaration is in place for same-Wi-Fi Mac discovery.
- **v2.22.3**: no more false LAN attempts when the phone and the Mac are not on the same Wi-Fi — the app uses the relay instead, fixing Wi-Fi "cannot connect" and repeated reconnect loops; opening a session from a lock-screen notification now reliably fills in the history; switching between Wi-Fi and 5G recovers in about a second.

**Connection and pairing**

- LAN pairing (8-digit code / QR / automatic pairing payload) with a device registry that supports revocation.
- Pair once and keep working: the phone anchors trust on the plugin's self-signed CA certificate, so plugin upgrades, certificate re-issues (LAN IP changes / expiry renewal / manual rotation), desktop restarts and network changes no longer require re-pairing; only revoking the device or explicitly rotating the CA does.
- Reliable connection: the app enters as soon as the link is ready on first launch; automatic recovery after disconnects (single-WSS transport with resume `dsh-m/2`, per-origin keep-alive connection pooling); pending cards are not cleared on reconnect and are re-delivered idempotently by event ID.
- Public access: deploy a self-hosted relay with one click from the desktop settings page; the tunnel activates in-process (no plugin reload).
- Network-aware: after every successful connect the app learns the Mac's current endpoints; when the network environment changes (Wi-Fi / cellular / hotspot / Mac LAN IP change) it automatically picks the fastest reachable path and redials immediately — switching between Wi-Fi and cellular recovers the connection in about a second, and a same-Wi-Fi cold start connects in about 1.6s.
- Downstream compression: the same content travels faster and uses less data on cellular; waiting on a connection conflict drops from 1.5s to about 0.8s, relaxing automatically on weak networks.

**Sessions and interaction**

- Workspace / session browsing with live streams; a lite session-list projection makes the first screen faster.
- Swipe a session card left to pin or archive it (archiving confirms first; the actions are icon-only, so they stay compact).
- Session status at a glance: the list's status line and the detail header share one icon set (waiting for approval / waiting for an answer / running / error / not started / idle / offline), and waiting states breathe gently. When a turn starts or ends, the list card changes immediately and moves to the top — no pull-to-refresh needed.
- The「+」on a group header creates a new session and jumps straight in; unsent input is kept as a draft, and a newly created draft session stays at the top of the list (matching the desktop app). A brand-new empty session lays out like one with messages.
- Header redesign: the version number sits on a second line level with the logo.
- The session detail is a single flat message stream (matching the DSH desktop app): no turn cards or per-turn folding; reasoning and tool calls lay out flat inside process groups — the group header shows "N steps · running / done", one tap collapses the group, and collapsing or expanding keeps the header exactly in place. While the model thinks, the thinking text grows word by word inside the group (tap to read it all), and a tool that has not started yet shows "Preparing to run command…". The file-changes card sits at the end of the stream, and every row lazy-loads on its own, so long sessions stay smooth and newly paged-in messages appear immediately.
- Long sessions load their history faster: content is fetched as you enter and shown progressively, with the next page prefetched; opening a long session across networks (cellular / relay) loads its history in about 1.3s instead of about half a minute, and shows content within about 0.4s.
- Subagent and tool-call views; the subagent entry keeps a persistent count, plays the border beam only while subagents are actually running, and counts subagents started while the session is open immediately.
- Approvals and user questions: the bottom interaction panel makes answering mandatory, folds down so you can read the conversation output, and the top-right status icon shows this moment's session state (waiting for approval / waiting for an answer / running / error / not started / idle / offline) while a waiting state re-opens it; multi-question prompts page one question at a time (previous / next, progress, auto-advance for single-select, drafts preserved, skip / submit validation); lock-screen push actions are supported.
- Unified bottom popups (models / permissions / subagents / file changes / reasoning / tool details): full-width sheets rise from the screen edge, size themselves to their content plus the bottom safe area, and dismiss by dragging the top grabber down.
- Phone-switchable session permission presets (read-only ↔ workspace-write ↔ full access).
- Phone-switchable model and reasoning effort for a session (applies from the next request); the panel lists only models the desktop can actually switch to, and model switches made on the desktop are reflected in the app in real time without reopening the session.
- Status row and context window: session permission → context capacity · used percentage (for example `1M · 53%`, four colour bands) → model switch → subagents.

Not included: peer-to-peer (P2P) connectivity. Public access relies on a relay you deploy yourself. Per-release changes are documented in the [release notes](docs/release-notes/).

## Repository layout

| Path | What it is |
|---|---|
| `packages/dsh-m-link/` | macOS DSH plugin: TLS bridge on port 3466, pairing, device auth, transparent remote bridge, APNs sender, relay deploy engine, desktop settings page |
| `packages/dsh-m-relay/` | Small Go relay for public-network access (control channel + bridge port range) |
| `docs/release-notes/` | Release notes |
| `apps/ios/` | SwiftUI iPhone app (`DSHm`) source |

## Source-only repository

This repository publishes the plugin sources together with the packaging the installer needs — the root `package.json`, `packages/dsh-m-link/cordis.patch.yml` and `packages/dsh-m-link/assets/relay` — plus README and release notes. Build configuration for the app (XcodeGen project, `go.mod`), unit/E2E tests, deployment scripts and key configuration are not included, so the iPhone app cannot be built from this repository directly.

## Security notes

- A paired phone has **owner-equivalent control of your Mac** (it can run tools
  in your sessions). Treat any paired device as trusted; revoke a lost phone
  immediately in *Settings → DSH-m phone connection → Paired devices*.
- Prefer LAN or a relay you control. Keep `debug.enabled` off in production
  profiles; never place APNs keys (`.p8`), tunnel secrets or pairing payloads in the
  public repository or in commits.
- The phone anchors trust on the plugin's self-signed CA certificate (pinned at
  pairing time) and validates the server certificate chain and validity period;
  each paired device has its own key; revoked devices are rejected with
  `auth/revoked`.

## License

MIT
