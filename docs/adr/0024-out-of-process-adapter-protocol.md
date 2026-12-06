# ADR-0024：进程外适配器协议 v0（Out-of-Process Adapter Protocol v0）

日期：2026-11-24　状态：**已取代**（2026-11-30，PR #599）

1.5.0 瘦身（PR #599）移除了进程外适配器协议契约、JSON Schema、夹具与静态校验脚本，不再推进进程外第三方适配器。现行连接后端继续维持封闭内置集合（[ADR-0020](0020-backend-descriptor-table.md)），应用包保持单进程交付（见 [ADR-0027](0027-mi-camera-live-in-process.md)）。历史提案原文保留于 git 历史。
