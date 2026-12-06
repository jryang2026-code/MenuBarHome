# ADR-0019：定时任务记录创建时的连接源集合

日期：2026-11-09　状态：**已取代**（2026-11-30，PR #607）

1.5.0 瘦身（PR #607）整套移除了事件自动化、定时指令功能及 `ScheduledCommand` / 定时 `sourceScopes` 持久化分区；连接源标识计算本身保留于 [ADR-0020](0020-backend-descriptor-table.md) 的 `HomeBackendDescriptor` 描述表。原文保留于 git 历史。
