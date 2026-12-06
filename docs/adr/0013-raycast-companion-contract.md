# ADR-0013：伴生端（Raycast / CLI / MCP）契约与 URL Scheme 边界

日期：2026-11-06　状态：**已取代**（2026-11-30，PR #600）

1.5.0 瘦身（PR #600）移除了 Raycast 扩展、本地 CLI、MCP 服务、伴生快照与 `bridgeToken`。以下 URL Scheme 核心契约继续有效并由双端黄金语料 `Tests/Fixtures/app_url_command_golden.json` 守卫：

- **等价 Scheme 与令牌拒收**：双端接受 `menumijia://` 及其完全等价别名 `menubarhome://`；任何携带已停用 `token=` 参数的链接一律 fail-closed 拒绝。
- **默认确认与安全守卫**：外部链接控制默认弹窗确认，用户可在设置中显式开启直控开关；无论是否直控，锁屏拦截与 `ManualControlPolicy` 高风险设备二次确认均强制执行。
- **解析与执行边界**：`Sources/MijiaCore/AppURLCommand.swift` 与 `windows/src/core/appUrlCommand.ts` 先做协议外边界校验（亮度 `0…100%`、色温 `1000…20000 K`、温度 `−30…100 °C`、风速 `1…100%`），落地时按设备能力区间夹紧与步长对齐；`brightness=0` 映射为关灯；窗帘/开窗器/晾衣架的 `power` 显式走 100%/0% 而非暂停；`fan` 的 `percent`/`preset` 互斥且只接受设备声明的档位；`focus` 为只读定位不弹外部链接确认但仍受锁屏拦截。

历史伴生快照与 MCP 原文保留于 git 历史。
