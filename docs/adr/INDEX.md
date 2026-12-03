# Architecture Decision Records (INDEX)

改动架构边界或公共契约前先核对相关 ADR；与「已接受」ADR 冲突时须在 PR/交付中显式说明原因。

| ADR | 日期 | 状态 | 核心结论 |
| --- | --- | --- | --- |
| [0001](0001-ha-as-single-source-of-truth.md) | 2026-10-27 | 已被 ADR-0002 取代 | 早期的单 HA 事实源 + 本地设备合成投影决策。 |
| [0002](0002-xiaomi-cloud-direct-backend.md) | 2026-10-27 | 已接受 | 统一 `HomeProvider` 协议接入 HA WebSocket 与米家云端直连。 |
| [0003](0003-core-builds-on-linux.md) | 2026-10-27 | 已接受（已修订） | `MijiaCore` 保持仅依赖 Foundation，支持脱离 macOS 在 Linux 编译单测。 |
| [0004](0004-no-pass-token-storage.md) | 2026-10-27 | 已接受 | 不持久保存未使用的 `passToken`，会话过期重新扫码登录。 |
| [0005](0005-update-signing-trust-chain.md) | 2026-10-27 | 已接受 | 应用内自更新改用 Ed25519 清单签名 + 固定代码签名证书校验。 |
| [0006](0006-dual-platform-implementation.md) | 2026-10-27 | 已接受 | macOS Swift 与 Windows TypeScript/Rust 各自原生实现，靠共享黄金语料与双端 CI 守住一致。 |
| [0007](0007-lan-direct-deferred.md) | 2026-10-27 | 已取代（由 ADR-0021 取代） | 早期暂缓通用 miIO 局域网控制直连的记录（已由 ADR-0021 取代）。 |
| [0008](0008-dual-source-device-deduplication.md) | 2026-10-31 | 已接受（已修订） | 支持 HA 与米家云端并行双源连接，并在整卡层级纯函数去重合并（PR #605 后实况优先级仅适用于 HA 摄像机）。 |
| [0009](0009-habit-ranking-algorithm.md) | 2026-11-01 | 已取代（PR #617） | 1.5.0 移除衰减/日型/序列预测，收敛为纯频次 + 最近使用时间的「最近常用」≤4 项。 |
| [0010](0010-multi-account-xiaomi-sessions.md) | 2026-11-03 | 已接受 | 支持保存多个独立米家账号会话、合并设备并按账号分组展示。 |
| [0011](0011-full-device-coverage.md) | 2026-11-05 | 已接受 | 按控制形状建模、`MiotFacet` 通用兜底与双端共享 `deviceProfiles.json` 覆盖层。 |
| [0012](0012-releases-on-gitlab.md) | 2026-11-06 | 已被 ADR-0018 取代 | 过渡期将仓库、CI 与发布迁往 GitLab 的记录。 |
| [0013](0013-raycast-companion-contract.md) | 2026-11-06 | 已取代（PR #600） | 1.5.0 移除 Raycast/CLI/MCP 伴生生态、快照与 `bridgeToken`，仅保留无令牌 URL Scheme 控制。 |
| [0014](0014-xiaomi-oauth2-mqtt-evaluation.md) | 2026-11-07 | 已接受（已修订） | 保留扫码 HTTP 直连 + HA 双后端，不迁往 `ha_xiaomi_home` 私有 OAuth2/MQTT；轮询档位扩充见修订记录。 |
| [0015](0015-local-first-privacy-and-diagnostics.md) | 2026-11-07 | 已接受（已修订） | 不收集远端遥测；PR #610 将本机诊断收敛为无持久化的纯文本「复制诊断信息」。 |
| [0016](0016-central-hub-lan-readonly-verification.md) | 2026-11-07 | 已接受 | 实测确认脱离 HA 无法局域网直连覆盖 BLE/Mesh 网关子设备。 |
| [0017](0017-homekit-third-backend-evaluation.md) | 2026-11-07 | 已接受 | 不引入原生 HomeKit 后端，HomeKit 配件通过 HA HomeKit Device 集成接入。 |
| [0018](0018-back-to-github.md) | 2026-11-08 | 已接受 | 仓库、CI 与发布正式迁回 GitHub（`MenuBarHome`）。 |
| [0019](0019-scheduled-command-source-scope.md) | 2026-11-09 | 已取代（PR #607） | 1.5.0 移除事件自动化与定时指令功能及 `ScheduledCommand` / `sourceScopes` 分区。 |
| [0020](0020-backend-descriptor-table.md) | 2026-11-13 | 已接受 | 连接后端保持封闭枚举，散落分支收进穷尽描述表；Windows 补齐 `HomeProvider` 接口层。 |
| [0021](0021-lan-first-hybrid-miio.md) | 2026-11-15 | 已接受（已修订） | 双端落地 miIO UDP 54321 局域网优先混合读写与云端自动回退（取代 ADR-0007；1.5.0 移除 LG/go2rtc 桥接）。 |
| [0022](0022-github-hosted-snapshot-baselines.md) | 2026-11-17 | 已接受（已修订） | UI 快照基准固定在 GitHub 托管 `macos-26-intel` 单个 `macos-test` job，基线更新走 `snapshot-failures` artifact 核对提交。 |
| [0023](0023-host-owned-builtin-capabilities.md) | 2026-11-18 | 已取代（PR #618） | 1.5.0 拆除能力清单、功能总开关、设备类型裁剪与引用判决，仅保留 B4 启动身份与连接启停层。 |
| [0024](0024-out-of-process-adapter-protocol.md) | 2026-11-24 | 已取代（PR #599） | 1.5.0 移除进程外适配器协议契约、Schema 与门禁，不再推进进程外适配器。 |
| [0025](0025-mi-lan-push.md) | 2026-11-24 | Proposed | 仅记录 `miIO.sub` 局域网推送的发现与待确认问题，本阶段不实现。 |
| [0026](0026-tv-and-display-plugin-architecture.md) | 2026-11-26 | 已取代（PR #599） | 1.5.0 移除 `mbh-tv-bridge` 与外接显示器 DDC/CI，仅保留内置 HA / 米家电视正在播放与遥控板。 |
| [0027](0027-mi-camera-live-in-process.md) | 2026-12-03 | Proposed | 调研米家摄像机局域网实况，建议按机型分阶段启用进程内 MISS/CS2 和系统解码。 |
