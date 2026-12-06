# ADR-0023：宿主拥有内置能力选择、生命周期、引用判决与执行权限

日期：2026-11-18　状态：**已取代**（2026-11-30，PR #618）

1.5.0 瘦身（PR #618）拆除了内置能力清单、功能总开关、设备类型裁剪与引用判决引擎。以下三条核心不变量在瘦身后继续生效，并在多处代码与测试中引用：

- **B4 启动身份与连接停用层**：`Sources/MijiaCore/LaunchIdentityStore.swift`（`ConnectionDisableStore`）与 `windows/src/core/miAccountControl.ts` / `windows/src/core/haTransportGate.ts` 保留钥匙串或停用记录损坏时的 fail-closed 启动护栏、1.4.x 停用连接单向兼容读取、以及停用连接的运行态回收与写入闸门。
- **§2 纯数据封闭规则（Closed-Data Rule）**：`Shared/` 下双端共享规则表（`Shared/deviceLabels.json`、`Shared/deviceClaims.json`、`Shared/specPatches.json`）仅存声明式纯数据，严禁存入持久化状态、凭据或代码逻辑指针（见 `Sources/MijiaCore/MiCloud/DeviceClaims.swift` 与 `scripts/check_device_rules.py`）。
- **§4 安全告警轮询保底**：任意已开启的安全告警需要通过轮询读取传感器时，关闭面板后的空闲轮询衰减不得低于 60 秒保底（见 `Sources/MijiaCore/PollingPolicy.swift`、`windows/src/core/pollingPolicy.ts`、`windows/src/ui/pollingSchedule.ts` 与 [ADR-0014](0014-xiaomi-oauth2-mqtt-evaluation.md) 修订记录）。

历史能力清单与引用判决原文保留于 git 历史。
