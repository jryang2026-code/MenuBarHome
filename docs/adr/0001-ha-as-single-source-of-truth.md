# 0001. 以 Home Assistant 为唯一事实源并采用本地设备合成投影

日期：2026-10-15　状态：**已被 [ADR-0002](0002-xiaomi-cloud-direct-backend.md) 取代**（2026-10-27 标注）

本决策早期的单 HA 事实源假设已由双后端 `HomeProvider`（[ADR-0002](0002-xiaomi-cloud-direct-backend.md)）、双端原生实现分工（[ADR-0006](0006-dual-platform-implementation.md)）与双源并行去重合并（[ADR-0008](0008-dual-source-device-deduplication.md)）取代；门锁保持只读的安全边界延续至今并由 `Tests/Fixtures/confirmation_golden.json`、`windows/src-tauri/src/home_assistant.rs` 与双端单测守卫。原文保留于 git 历史。
