[English](README.md) | 简体中文

<p align="center">
  <a href="https://trendshift.io/repositories/309141?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-309141" target="_blank" rel="noopener noreferrer"><img src="https://trendshift.io/api/badge/trendshift/repositories/309141/daily?language=Swift" alt="jryang2026-code%2FMenuBarHome | Trendshift" width="250" height="55"/></a>
  <a href="https://trendshift.io/repositories/309141?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-309141" target="_blank" rel="noopener noreferrer"><img src="https://trendshift.io/api/badge/trendshift/repositories/309141/weekly?language=Swift" alt="jryang2026-code%2FMenuBarHome | Trendshift" width="250" height="55"/></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/logo-light.svg">
    <img src="docs/assets/logo.svg" width="120" alt="MenuBarHome Logo">
  </picture>
</p>

<h1 align="center">MenuBarHome</h1>

<p align="center">
  <b>不用掏手机，在电脑上就能管好整个家。</b><br>
  住在 Mac 菜单栏里的米家控制中心，也有 Windows 11 托盘版。<br>
  用米家 App 扫一下码就能连上，不必先搭 Home Assistant。<br>
  <sub>本项目原名 <b>MenuBarMijia</b>。</sub>
</p>

<p align="center">
  <a href="https://github.com/jryang2026-code/MenuBarHome/stargazers"><img src="https://img.shields.io/github/stars/jryang2026-code/MenuBarHome?style=social" alt="GitHub Stars"></a>
  <a href="https://github.com/jryang2026-code/MenuBarHome/releases/latest"><img src="https://img.shields.io/github/v/release/jryang2026-code/MenuBarHome?color=0A84FF&label=release" alt="Latest Release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Windows_11-Tauri_v2-0078D4?logo=windows11&logoColor=white" alt="Windows 11">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/License-MIT-green" alt="MIT License">
</p>

<p align="center">
  <a href="https://github.com/jryang2026-code/MenuBarHome/releases/latest"><b>下载最新版本</b></a> ·
  <a href="#快速开始">安装与连接</a> ·
  <a href="docs/supported-devices.zh-CN.md">我的设备能用吗？</a> ·
  <a href="docs/platform-matrix.zh-CN.md">双端能力对照</a> ·
  <a href="#安全隐私与限制">安全与隐私</a> ·
  <a href="CHANGELOG.md">更新日志</a>
</p>

<p align="center">
  <img src="docs/assets/readme-v3/keyboard-search.gif" alt="macOS 真机录屏：按 ⌥M 呼出面板，输入 sftd 找到书房台灯，回车开灯" width="420">
</p>

<p align="center"><sub>按 <code>⌥M</code> 呼出面板，敲 <code>sftd</code>（书房台灯的拼音首字母），回车开灯。本页 macOS 画面均为真机录屏，使用演示模式的虚拟设备。</sub></p>

**三步上手：** [安装](#1-安装)（Homebrew、DMG，或 Windows 安装包）→ [连接](#2-连接你的家)（扫一个二维码，或先用不需要账号的演示模式）→ 按 `⌥M`（Windows 是 `Alt+M`）。

> [!NOTE]
> **改名与搬家：** 从 1.2.0 起，MenuBarMijia 改名为 MenuBarHome，仓库迁到 [github.com/jryang2026-code/MenuBarHome](https://github.com/jryang2026-code/MenuBarHome)。1.1.7 及更早版本收不到这次更新，请手动下载安装一次；登录和设置都会保留，装好后删掉旧的 `MenuBarMijia` 即可（Windows 请先卸载旧版）。

> [!IMPORTANT]
> **非小米官方产品，与小米无关联。** MenuBarHome 是独立开源项目，并非小米或米家官方客户端，与小米科技有限责任公司及其关联公司不存在隶属、合作、赞助或背书关系。「小米」「米家」「Xiaomi」「Mijia」「Mi Home」是小米科技有限责任公司及其关联公司的商标。本项目仅在说明与小米 / 米家设备的兼容性时使用这些名称，不暗示任何背书或认可。

---

## 为什么值得装一个

写代码、改稿子、开会的时候，想关个灯还得解锁手机、找 App、翻房间。MenuBarHome 把这件事缩短成一个快捷键。

- **扫码就能用。** 在新手引导或设置里点「米家」，用手机米家 App 扫一下屏幕上的二维码，家里所有房间和设备就同步过来了。不用装 Home Assistant，不用抓 token。已经在用 Home Assistant 的，也能直接连，还可以双源并行自动去重。
- **手不离开键盘。** `⌥M`（Windows 为 `Alt+M`）呼出面板，直接打字找设备，名字、房间、拼音首字母都认。回车开关，方向键调亮度、调温度，`Tab` 切房间，`⌘K` / `Ctrl+K` 展开快捷抽屉。
- **本机一句话口令。** 在顶部搜索框敲一句「关客厅灯」「空调调到 26 度」「现在哪些灯开着」，直接在本机规则引擎解析执行，零云端 AI 依赖、无需 API Key；涉及 2 台及以上设备或高风险设备时先展示变更预览再确认。
- **关错了能撤销。** 「全关」默认放过插座、扫地机、家电与阀门，且窗帘开合类与摄像机永不参与「全关」；批量关闭后出现 10–15 秒「撤销」横幅，点一下就能恢复原样。
- **原生、安静。** macOS 版用纯 Swift 6 写成，不带浏览器内核；后台静置（面板关闭）时实测 CPU 占用约 1.2%，内存约 113 MB（详情见 [FAQ](docs/faq.zh-CN.md)）。Windows 11 版基于 Tauri v2，支持原生 Mica / TransientAcrylic 材质与 WebView2 闲置低内存优化。

---

## 快速开始

### 1. 安装

- **macOS：** macOS 14 (Sonoma) 及以上，Apple Silicon 与 Intel 通用。
- **Windows：** Windows 11（64 位）。

**macOS · Homebrew**

```bash
brew tap jryang2026-code/tap
brew trust --cask jryang2026-code/tap/menubarhome
brew install --cask jryang2026-code/tap/menubarhome
```

**macOS · 下载 DMG**

从 [GitHub Releases](https://github.com/jryang2026-code/MenuBarHome/releases/latest) 下载 `MenuBarHome-<版本>.dmg`（例如 `MenuBarHome-1.5.5.dmg`），打开后将 `MenuBarHome.app` 拖进「应用程序」。

> 本项目没有加入付费的 Apple 开发者计划，安装包未经 Apple 公证。首次打开如果被 macOS Gatekeeper 拦截，按以下步骤放行：
> 1. 双击打开 `/Applications/MenuBarHome.app`，弹出「无法验证开发者」或拦截提示时先点 **「完成」**（或 **「好」**）关闭弹窗。
> 2. 在 macOS 14 及以上系统，打开 **「系统设置 → 隐私与安全性」**，向下滚动到「安全性」区域。
> 3. 找到 `MenuBarHome` 被阻止的提示，点击 **「仍要打开」**，并在确认框中再次点击 **「仍要打开」** 后输入密码或使用触控 ID。
> 4. **备选方式**：若仍无法打开或未看到「仍要打开」按钮，可在终端执行以下命令移除隔离属性：
>    ```bash
>    xattr -dr com.apple.quarantine /Applications/MenuBarHome.app
>    ```
>
> 放行并启动后，顶部菜单栏会出现房子图标，**首次启动会自动弹出新手引导**（之后随时可按 `⌥M` 呼出或隐藏面板）。

校验 DMG 下载完整性（将输出哈希对照 Release 中的 `MenuBarHome-1.5.5.dmg.sha256`）：

```bash
shasum -a 256 MenuBarHome-1.5.5.dmg
# 若同时下载了同名 .sha256 文件到同一目录，也可直接校验：
shasum -a 256 -c MenuBarHome-1.5.5.dmg.sha256
```

**Windows 11**

从 [GitHub Releases](https://github.com/jryang2026-code/MenuBarHome/releases/latest) 下载 `MenuBarHome-<版本>-windows-x64-setup.exe`（例如 `MenuBarHome-1.5.5-windows-x64-setup.exe`）或 `MenuBarHome-<版本>-windows-x64.msi`（例如 `MenuBarHome-1.5.5-windows-x64.msi`）。

> 安装包没有商业代码签名证书。如果触发 Windows SmartScreen 拦截，按以下步骤放行：
> 1. 弹出蓝色 **「Windows 已保护你的电脑」** 提示框时，点击文字下方的 **「更多信息」**。
> 2. 在展开的窗口底部点击 **「仍要运行」** 继续安装。
>
> 安装并启动后，托盘图标会出现在任务栏右下角（通常收纳在 `^` 箭头里），**首次启动会自动弹出新手引导**（之后可点托盘图标或按快捷键呼出面板）。

校验 Windows 安装包完整性（在 PowerShell 中运行，并将输出哈希与 Release 中的 `.sha256` 文件对照）：

```powershell
# 核对 EXE（对应 MenuBarHome-1.5.5-windows-x64-setup.exe.sha256）
Get-FileHash -Algorithm SHA256 .\MenuBarHome-1.5.5-windows-x64-setup.exe

# 若下载的是 MSI（对应 MenuBarHome-1.5.5-windows-x64.msi.sha256）
Get-FileHash -Algorithm SHA256 .\MenuBarHome-1.5.5-windows-x64.msi
```

### 2. 连接你的家

首次启动会自动弹出 **新手引导**（如果跳过了，随时可在面板空态直接选择平台，或在 **设置 → 关于与诊断** 中重新打开引导），三种方式任选：

- **米家（推荐，无需自建服务器）：** 在引导里选「米家」，页面会自动生成登录二维码；用手机打开「米家 App → 我的 → 右上角扫一扫」确认登录，全屋的家庭、房间和设备就会自动同步。支持中国大陆、新加坡、德国、美国、俄罗斯服务器（可在扫码前切换地区）；macOS 与 Windows 都可以继续添加多个小米账号合到一个面板里。登录快过期时会提前 3 天提醒，在面板里重新扫一次码就能续上。
- **Home Assistant（聚合多生态）：** 在引导里选「Home Assistant」，可点击 **「查找家中的 Home Assistant」** 主动扫描局域网（不点击不会在后台静默扫描），或手动输入实例地址（如 `http://192.168.1.100:8123`，支持反向代理子路径），再按页内步骤创建并粘贴 **HA 访问令牌（长期访问令牌）**，验证连通后保存。令牌存进 macOS 钥匙串或 Windows 凭据管理器。**生态边界**：MenuBarHome 内置直连**米家**与 **Home Assistant**；**Google Home、Apple HomeKit（HomeKit Device）、涂鸦、Aqara/Matter/Zigbee** 及其他品牌局域网电视等生态均通过 Home Assistant 聚合接入。<br>
  macOS 如果提示「本地网络访问受阻」，可直接点报错卡片里的按钮打开 **「系统设置 → 隐私与安全性 → 本地网络」** 允许 MenuBarHome。
- **先逛逛（演示模式）：** 不登录任何账号、完全离线、零网络请求，用一套内置示例设备先把界面玩一遍；随时可点顶部「演示预览」切回连接向导。

---

## 看一圈

### 双端统一的经典控制中心面板

macOS 与 Windows 11 统一采用扁平、克制的经典双列分体磁贴面板。顶部搜索框兼顾查找设备、查状态和执行本地一句话口令；「我家现在」摘要行一目了然展示开启设备、室温与功率；所有卡片遵循「点图标开关、点名称展开控制」的统一规则，右键可切换半行 / 整行尺寸，编辑模式支持拖拽排序。内置快捷动作、Home Assistant / 米家手动场景与按频次排序的 **「最近常用」（最多 4 项）** 统一折叠在 **快捷** 胶囊里（`⌘K` / `Ctrl+K` 展开），保持首屏清爽。

<table align="center">
  <tr>
    <td align="center"><img src="docs/assets/readme-v3/one-line-command.gif" alt="macOS 真机录屏：输入「客厅空调调到24度」立即执行，再输入「关掉所有灯」，先预览 3 项变更，点确认后执行" width="380"><br><sub>一句话口令：单台直接执行，多台先预览再确认</sub></td>
    <td align="center"><img src="docs/assets/readme-v3/tile-controls.gif" alt="macOS 真机录屏：点床头灯图标开灯，点客厅吸顶灯名称展开抽屉，拖动亮度与色温滑块" width="380"><br><sub>点图标开关，点名称展开，拖滑块调亮度和色温</sub></td>
  </tr>
</table>

<p align="center">
  <img src="docs/assets/readme-v3/panel-appearance.png" alt="macOS 面板的浅色与深色外观" width="760">
</p>

两端均支持浅色 / 深色 / 自动外观。macOS 面板打开时不抢占当前工作应用焦点，提供四档面板高度与「共享屏幕时隐藏面板与摄像机窗口」；Windows 11 22H2+ 支持主面板原生 `TransientAcrylic` 与设置窗口 `Mica` 背景。

<p align="center">
  <img src="docs/assets/readme-v3/windows-panel.png" alt="Windows 11 托盘面板的浅色与深色外观" width="760">
</p>

<p align="center"><sub>Windows 11 面板的浅色与深色外观（1.5.0 前端在演示模式下的渲染图，不含系统 Acrylic 材质）。</sub></p>

### 四栏式设置窗口

macOS 与 Windows 共享清晰一致的四栏侧边设置结构：**常规**、**家居连接**、**安全与提醒**、**关于与诊断**，常用选项一目了然，含未保存更改离开保护与一键复制本机脱敏诊断摘要。

<p align="center">
  <img src="docs/assets/readme-v3/settings.gif" alt="macOS 真机录屏：设置窗口切换到深色外观，依次浏览家居连接、安全与提醒、关于与诊断，再切回浅色" width="760">
</p>

### 一键全关，随时撤销

出门或睡前，按住「全关」0.6 秒，当前视图里允许关闭且处于开启状态的设备会一起关掉。插座、扫地机、家电与阀门默认不参与（可在设置中按设备调整），窗帘开合类与摄像机永不参与「全关」。关完后底部出现 10–15 秒「撤销」横幅，点一下就能恢复原样。

<p align="center">
  <img src="docs/assets/readme-v3/all-off-undo.gif" alt="macOS 真机录屏：按住全关 0.6 秒关掉 3 盏灯，插座等 4 台保持开启，再点撤销全部恢复" width="420">
</p>

---

## 还能做什么

- **能认的设备很多。** 灯、空调、风扇、插座、电视（含 MIoT 电视与机顶盒）、窗帘、开窗器、晾衣架、净化器、加湿器、冰箱、热水器、洗烘洗碗设备、浴霸、油烟机、扫地机、音箱（双端支持正在播放及小爱「播报 / 指令」文本控制）、摄像机、门锁、阀门和各类传感器；没有专属卡片的米家设备，只要有可控项或读数，也会生成一张通用卡。[查一查你家的设备。](docs/supported-devices.zh-CN.md)
- **本地灯组。** 把 2–12 盏灯（含已标为灯的墙壁开关）跨房间、跨小米账号、跨 Home Assistant 合并为一张本机虚拟灯组卡，支持齐开齐关与单次撤销、仅调已开启成员的亮度与色温滑块、可选折叠成员卡以及抽屉内单灯快捷开关。
- **电视与音箱「正在播放」和方向键遥控板。** Home Assistant `media_player.*` / `remote.*`、米家 MIoT 电视/机顶盒与音箱在双端共享**正在播放**界面（播放态、媒体元数据、同源鉴权 HA 封面代理与 SHA-256 LRU 缓存；协议同时上报 `canSeek` + `duration` + `position` 时显示带 2 秒防回跳的可拖拽进度条）以及可折叠方向键遥控板（HA 按 Apple TV / Android TV / Sony Bravia / Roku / 通用生态自适应映射按键，米家走经校验的 MIoT 遥控动作）。
- **Home Assistant 摄像机实时画面与门铃提醒。** 点击 Home Assistant 摄像机卡片即可查看实时画面：macOS 弹出置顶实况小窗（HLS 回环中继与 MJPEG / 抓拍兜底），Windows 在面板内打开实时画面模态框，经纯 Rust 本地 `127.0.0.1` 回环代理播放 MJPEG 流与抓拍兜底（支持 90° 旋转、自定义流地址与 HA 多机位切换），无需捆绑 `go2rtc` 或 `ffmpeg`。米家云端摄像机不提供实时画面，保留电源开关（开/关均需二次确认）、夜视模式与移动侦测控制。双端支持门铃响铃提示音与系统通知（macOS 带抓拍缩略图）。
- **温湿度曲线与插座实时功率 / 累计电量。** 传感器卡片悬停可直接看 24 小时迷你曲线，展开看完整 24 小时 / 7 天趋势（本地分桶 + 米家 / HA 历史回填）；插座卡片与抽屉展示实时功率与硬件上报的累计电量。
- **多账号、双数据源与局域网优先。** 可以同时登录多个米家账号，也可以让米家和 Home Assistant 一起工作，同一物理设备自动去重合并（在线优先、有实况的 HA 摄像机优先、可控能力分高优先、同分 HA 优先）。符合条件的 Wi-Fi 米家设备优先走局域网 miIO UDP 54321 直连并要求明确写回执，旧款非 MIoT 局域网设备自动回退云端。
- **主动守护与交互式安全通知。** 本地监测漏水、烟雾、燃气、插座高功率/空调长开、低电量与常用设备离线，按 `alert` / `warning` 两级投递系统通知，并支持受锁屏保护的「立即关闭」「查看」交互按钮。
- **URL Scheme 控制。** 双端支持 `menumijia://`（及等价别名 `menubarhome://`）链接执行开关、精确值调节（亮度、色温、温度、风速、窗帘位置、音量、静音、播放暂停）、场景与聚焦设备；默认需弹窗确认，可在设置中按需开启「允许外部链接直控（跳过确认）」，携带旧版 `token=` 参数的链接一律拒绝。

两端各支持哪些能力，见[双端能力对照](docs/platform-matrix.zh-CN.md)。

---

## 常用操作与口令参考

### 键盘快捷操作

macOS 默认按 `⌥M` 呼出面板，Windows 默认按 `Alt+M`（双端均可在设置中自定义呼出快捷键）。打字盲搜、`↑`/`↓` 选择、`Return`/`Space` 开关或展开、`→`/`←` 调节参数、`Tab` 轮转房间标签、`⌘K` / `Ctrl+K` 展开或收起快捷抽屉与 `Esc` 返回双端通用。

| 按键 | 功能 |
| :--- | :--- |
| `⌥M` / `Alt+M` | 全局呼出 / 收起控制面板（macOS / Windows） |
| `⌘K` / `Ctrl+K` | 展开或收起「快捷」抽屉（快捷动作、场景与最近常用） |
| 直接输入字母 | 搜索设备名称、房间或拼音首字母（如 `sftd` 匹配书房台灯） |
| `↑` / `↓` | 在搜索结果或设备卡片列表中切换光标 |
| `Return` / `Space` | 开关当前选中的设备；对不可直接开关的设备展开详情控制抽屉 |
| `→` / `←` | 右方向键展开详情；展开后用左右方向键调节灯光亮度、本地灯组亮度、空调温度或音量（macOS 另可调窗帘位置；Windows 另可调风速与目标湿度） |
| `Tab` | 在不同房间标签之间快速轮转切换（macOS 与 Windows） |
| `Esc` | 退出搜索输入、收起控制抽屉，或关闭面板 |

### 本地支持的常用自然语言口令

以下口令完全由本机规则引擎解析执行，**不需要配置任何 AI 服务**，不联网外发（支持拼音 / 首字母 / 同音字兜底匹配）：

- **开关设备：** 「关客厅灯」「打开书房空调」「turn off all lights」
- **调节情景模式：** 「书房吸顶灯月光模式」「日光模式」「daylight mode」
- **微调亮度与色温：** 「再暗一点」「主卧灯调到 40%」「brighter」
- **温度、风速与窗帘控制：** 「空调调到 26 度」「调高两度」「风扇开自然风」「客厅风扇调到 60%」「客厅窗帘开到 50%」（车库门、开窗器与晾衣架始终要求高风险确认）
- **只读状态查询：** 「现在哪些灯开着」「书房台灯开着吗」「客厅室温是多少」（直接读取当前状态在本地回答）

涉及 2 台及以上设备或任意高风险设备的口令，执行前会在命令栏内联展示「当前状态 → 目标状态」变更预览供确认；可逆执行完成后提供 10–15 秒撤销横幅。

---

## 双端能力对照

macOS 版是 Swift 6 原生应用，Windows 11 版是另一套 Tauri v2 实现。两端共用黄金测试集，但系统级细节略有差异：

| 维度 | macOS 14+ | Windows 11 |
| :--- | :---: | :---: |
| 米家扫码直连与局域网优先 miIO | ✅ | ✅ |
| Home Assistant（聚合 HomeKit / Google Home / 涂鸦 / Matter） | ✅ | ✅ |
| 键盘搜索与全局热键 | ✅ `⌥M` | ✅ `Alt+M` |
| 本地一句话口令与变更预览 | ✅ | ✅ |
| 一键全关与 10–15 秒撤销横幅 | ✅ | ✅ |
| 电视与音箱正在播放、进度条与遥控板 | ✅ | ✅ |
| Home Assistant 摄像机实时画面 | ✅（置顶小窗） | ✅（面板内模态框） |
| 同时登录多个小米账号 | ✅ | ✅ |
| 米家 + Home Assistant 双源自动合并 | ✅ | ✅ |
| 传感器 24h / 7d 曲线与主动守护提醒 | ✅ | ✅ |
| URL Scheme（`menumijia://` / `menubarhome://`） | ✅ | ✅ |
| 本地灯组 | ✅ | ✅ |
| 签名安装包 | ⚠️ 自签名 | ⚠️ 未签名 |

逐项、逐设备品类的完整对照表见 [docs/platform-matrix.zh-CN.md](docs/platform-matrix.zh-CN.md)。

---

## 安全、隐私与限制

### 连接之前请先知道

- **米家云端直连用的是非官方接口。** 它不是小米官方集成，小米随时可能限制请求频率或对账号做风控，本项目无法保证不会发生。面板关闭、锁屏时应用会降低轮询频率来减少请求量，并会为手动控制写入预留限流配额、在触发限流时指数退避；符合条件的 Wi-Fi 设备也会优先走局域网 miIO 直连（旧款非 MIoT 局域网设备自动回退云端）。如果你不想承担这个风险，请改用 Home Assistant，并接入小米官方的 [xiaomi_home](https://github.com/XiaoMi/ha_xiaomi_home) 集成。
- **会过期，需要重新扫码。** 应用不保存长期凭证 `passToken`，也不做静默续期（见 [ADR-0004](docs/adr/0004-no-pass-token-storage.md)）。登录能撑多久由小米服务器决定，拿到到期时间时会显示在设置里；到期前 3 天面板会提醒你，重新扫码只要几秒。
- **摄像机实时画面范围。** Home Assistant 摄像机在双端支持实时画面；米家云端摄像机仅提供电源开关（开/关均需二次确认）、夜视模式与移动侦测控制，不提供实时视频流。如需查看米家摄像机画面，请将其接入 Home Assistant 后再通过 MenuBarHome 观看。
- **生态边界。** 内置直连来源为**米家**与 **Home Assistant**；**Google Home、Apple HomeKit（HomeKit Device）、涂鸦、Aqara/Matter/Zigbee** 及其他品牌局域网电视等平台统一通过 **Home Assistant** 聚合接入。
- **安装包没有商业代码签名。** macOS 首次启动需要点「仍要打开」，Windows 会弹 SmartScreen 提示（见[安装](#1-安装)）。
- **Windows 平台差异。** 仅支持 Windows 11（64 位）；Home Assistant 摄像机实况在面板内模态框展示（而非独立置顶窗口）；「更多设置」里的次要控件写入即时生效但不提供撤销；无 macOS 专属的「共享屏幕时隐藏」和指针长按/右滑确认手势（仍保留显式确认弹窗/横幅）。详见[双端能力对照](docs/platform-matrix.zh-CN.md)。

### 安全与隐私

- 账号凭据只存在 macOS 钥匙串或 Windows 凭据管理器里，不写进明文配置，也不进日志。
- 打开电暖器、启动扫地机或打开/调高热水器前会先确认，把它们关掉则直接执行；插座在面板手动打开或通过口令开关时会先确认（面板手动关闭直接执行）；**摄像机电源开关与车库门开合在两个方向上都要求确认**。
- 电脑锁屏期间，macOS 与 Windows 均默认拒绝手动控制，离开座位也不怕被人乱点。
- 所有口令解析、设备合成与「最近常用」频次记录全部在本机完成，没有任何遥测、崩溃上报或云端 AI 数据外发。
- 应用内更新用 Ed25519 签名校验，签名私钥离线保存。

<details>
<summary><b>凭据存放、高风险确认、锁屏与吊销的完整说明</b></summary>

MenuBarHome 是独立开源项目，并非小米官方客户端。米家云直连需要联网；已有 Home Assistant 时，可在 macOS 或 Windows 上连接自己的实例。

### 凭据存放在哪

| 凭据 | 保存的内容 | 位置 |
| :--- | :--- | :--- |
| 米家 / Xiaomi Home | 已登录账号的 `userId`、`cUserId`、`ssecurity`、`serviceToken`、云端地区与声明的到期时间（登录时即丢弃 `passToken`；macOS 与 Windows 均支持多账号） | macOS 钥匙串（单条通用密码项 `CredentialVault`）或 Windows 凭据管理器（`mi_session` 与 `mi_session_<slotId>`） |
| Home Assistant | 长期访问令牌（实例地址不属于机密） | macOS 钥匙串（`CredentialVault`）或 Windows 凭据管理器（`ha_token`） |

macOS 会将这些钥匙串项加密保存，并由登录钥匙串保护；MenuBarHome 写入时使用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，首次解锁后可用，但不会同步到 iCloud 或另一台 Mac。双端都不会把这些机密写进明文 `UserDefaults`、WebView `localStorage` 或日志。macOS 更新后可能询问一次钥匙串授权（构建签名发生变化）；选择「始终允许」即可覆盖之后的读写。

macOS 上 1.0.6 及更早版本曾把凭据镜像到明文 `UserDefaults`；升级后首次启动时，每个旧明文值都会先写入钥匙串，写入成功后才删除对应明文键，钥匙串不可用时保留旧副本以便下次重试。Windows 上从早期 `localStorage` 版本升级时，会先剥离机密字段并重写 `localStorage`，再异步持久化到 Windows 凭据管理器，确保凭据管理器写入失败时也不会在 WebView 存储中残留明文令牌（当前进程内存会话继续保持可用）。从 1.4.x 升级到 1.5.0 时，双端还会一次性自动清理已移除功能的残留密钥、辅助目录与孤儿进程，不影响米家与 Home Assistant 凭据。

### 高风险控制、锁屏与吊销

高风险设备的确认策略以代码为准：打开电暖器、启动扫地机，或打开热水器 / 调高热水器温度前均须二次确认（macOS 面板指针操作提供长按 0.65 秒或右滑确认手势，键盘与旁白保留显式确认弹窗），而关闭这些设备保持直接执行，避免「想让家里更安全却先被弹窗拦住」；插座在面板手动打开前会先确认、手动关闭直接执行，通过一句话口令开关插座在两个方向上都会先确认（防止误断常开设备电源）；**摄像机电源（开与关）以及车库门（开与关）在两个方向上都要求确认**，打开开窗器或放下晾衣架同样要求确认。门窗、门锁与燃气报警在本应用中为只读状态卡片，无法在这里被操作。确认规则在双端通过共享基线对齐（`Tests/Fixtures/confirmation_golden.json`、`Sources/MijiaCore/ManualControlPolicy.swift`、`Sources/MijiaCore/ModelActionPolicy.swift`）。

macOS 与 Windows 的 **设置 → 安全与提醒** 中均有 **「锁屏时禁止控制设备」**（默认开启）；macOS 同页还提供 **「共享屏幕时隐藏面板与摄像机窗口」**（`NSWindow.sharingType = .none`）。系统锁屏期间，卡片与详情控制、本地口令、`menumijia://` / `menubarhome://` 链接以及安全通知的「立即关闭」操作都会被拒绝并提示。开关保存在本机，锁屏状态来自系统通知。

双端在 **设置 → 关于与诊断** 提供一键吊销与清除入口（macOS 为 **「退出米家并清除 HA 密钥」**，Windows 为 **「退出并清除全部」**），均须经破坏性确认后退出全部米家账号并删除 Home Assistant 令牌，同时保留设备重命名与本地布局偏好；也可在 **设置 → 家居连接** 按账号或连接逐项停用或移除。

macOS 上，Home Assistant 令牌只会直接发往 `https` 地址或局域网端点；其他明文 `http` 地址（例如公网 DDNS 域名）在连接前会先说明「令牌会以明文传输」，点击「仍然连接」后才会连接（按地址记住，可由清除凭据一并清空）。Windows 上，每个新增的 Home Assistant 来源都需在系统原生对话框中确认授权（写入 `authorized-http-origins.json`）；若非局域网地址使用明文 `http`，原生确认框会显式附带明文传输警告。双端还会在建立连接前校验 DNS 解析结果（macOS `HAPlaintextConsent.validateConnectionAddress`，Windows `PolicyAwareResolver`），拒绝受禁地址并防范局域网明文端点遭遇 DNS 重绑定攻击。

「最近常用」仅在本机记录操作频次与最近使用时间，不会上传；对应记录开关可随时关闭，已记录内容可一键清空，点击撤销横幅会同步回滚当次计数。外部 URL 控制默认也会先弹窗确认，可在设置中按需开启直控；任何携带已停用 `token=` 参数的旧链接都会被直接拒绝。

macOS 安装包尚未经过 Apple 公证，首次打开时可能需要在系统设置中允许；Windows 安装包可能触发 SmartScreen。双端应用内更新均使用离线保管私钥的 Ed25519 签名清单进行验签。更多局域网直连边界说明见 [ADR-0021](docs/adr/0021-lan-first-hybrid-miio.md)。

GitHub Actions 构建的正式发布产物附带构建溯源证明（build provenance）与 SPDX SBOM 清单，校验方式见 [SECURITY.md](SECURITY.md#verifying-release-artifacts)。

私下报告漏洞的步骤写在英文的 [Security policy](SECURITY.md)；键盘导航、读屏器支持与无障碍障碍反馈见 [Accessibility statement](ACCESSIBILITY.md)。

</details>

---

## 参与开发与技术架构

- **架构理念：** macOS 端为纯 Swift 6 开发，**运行时代码无第三方 Swift 依赖**，开启严格并发检查；核心协议解析与状态合成抽象为独立模块 `MijiaCore`（可脱离 UI 单独运行全量单元测试）。Windows 端基于 Tauri v2 (Rust + TypeScript + Vite) 构建独立托盘程序。
- **跨平台一致性保证：** 双端使用 `Tests/Fixtures/` 目录下的共享 Golden 语料（口令、MIoT 规格、高风险确认、URL 命令、区域等）进行各自断言，确保核心规则不分叉（详见 [ADR-0006](docs/adr/0006-dual-platform-implementation.md)）。

### 本地构建与验证

```bash
# macOS 本地全量测试与代码门禁检查
bash scripts/check.sh

# 本地编译并打包签名 MenuBarHome.app（仅当应用已在运行时自动重启，否则手动执行 `open MenuBarHome.app`）
bash scripts/build_app.sh

# Windows 托盘版本地构建与测试
cd windows
npm install
npm test
npm run build
```

在提交 Pull Request 前，请先阅读 [CODING_STANDARDS.md](CODING_STANDARDS.md) 了解代码规范；项目领域概念见 [GLOSSARY.md](GLOSSARY.md)。

---

## 贡献者与致谢

感谢为 MenuBarHome 提交代码、修补协议细节与打磨交互体验的贡献者：

- [@jryang2026-code](https://github.com/jryang2026-code)（一群小羊说）— 项目发起与维护
- [@almightyYantao](https://github.com/almightyYantao)（Alimighty.Yantao）— 多键 Mesh 开关分键设备识别与合成（GitHub #6、GitHub #7）、米家多家庭切换与灯组情景过滤（GitHub #8）、多主题面板皮肤、空调/温湿度计独立模块、长按拖拽自由布局与自定义分组（GitHub #9）、macOS 应用图标打包集成（GitHub #10）、面板下落动画、本地设备重命名与房间栏细节打磨（GitHub #11）、Windows 功能对齐与跨端界面修复（GitHub #12），以及连接源快照的冗余写入优化（GitHub #66）
- [@htx996](https://github.com/htx996)（han）— macOS 菜单栏状态项右键菜单：实时连接 / 演示模式切换、双源连接状态展示，以及与键盘操作互不干扰的点击处理（GitHub #250）

## 协议与致谢

- **开源协议：** 本项目采用 [MIT License](LICENSE) 开源。
- **第三方集成说明：** 本仓库不分发任何第三方官方组件。涉及 Home Assistant 模式下的 [xiaomi_home](https://github.com/XiaoMi/ha_xiaomi_home) 与 [midea_ac_lan](https://github.com/wuwentao/midea_ac_lan) 分别来自小米及其各自维护者，版权归各自作者所有。
- **商标声明：** 「小米」「米家」「Xiaomi」「Mijia」等为小米科技有限责任公司注册商标；「美的」为美的集团股份有限公司注册商标。本文档与本项目仅用于描述设备兼容性。

感谢所有为 MenuBarHome 提交代码、报告缺陷与改进建议的贡献者！如果这个小工具让你在工作时少掏了几次手机，欢迎在 GitHub 上点一个 ⭐ Star。

> **作者动态与更多开源/AI 实战复盘**：少数派专栏 **「一群小羊说」** · 小红书 **「赛博一只羊」**。本项目现已进入稳定维护阶段（优先修复稳定性与协议兼容性问题）。

---

## 常见问题（FAQ）

- [首次打开被 macOS Gatekeeper 或 Windows SmartScreen 拦截怎么办？怎么校验安装包？](docs/faq.zh-CN.md#首次打开被-macos-gatekeeper-或-windows-smartscreen-拦截怎么办怎么校验安装包)
- [占用多少内存和 CPU，怎么自己测？](docs/faq.zh-CN.md)
- [Windows 11 端占用如何？](docs/faq.zh-CN.md#windows-11-端占用如何)
