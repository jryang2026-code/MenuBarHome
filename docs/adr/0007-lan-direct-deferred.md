# ADR-0007：局域网直连（miIO）暂不推进，先做只读 spike

日期：2026-10-27　状态：**已取代**（由 [ADR-0021](0021-lan-first-hybrid-miio.md) 取代，2026-11-15）

早期审计修复阶段曾暂缓通用 miIO 局域网直连，仅先落地中枢网关只读探测（[ADR-0016](0016-central-hub-lan-readonly-verification.md)）。现双端均已落地 miIO UDP 54321 局域网优先混合读写与云端回退，现行边界与回退契约见 [ADR-0021](0021-lan-first-hybrid-miio.md)。原文保留于 git 历史。
