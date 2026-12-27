# ADR-0022：UI 快照基准改为 GitHub 托管的 macOS

日期：2026-11-17　状态：已接受（已修订；取代 [ADR-0018](0018-back-to-github.md) 第 5 条）

## 背景

ADR-0018 把 UI 快照基准放在维护者的 Mac 上，CI 的 `macos-test` 跳过 `SnapshotTests`。托管机和这台 Mac 的渲染不一致，像素比对不能两边同时当基准。刷新基线也不该依赖这一台私人机器。

## 决定（2026-11-30 修订后的现行规则见下文修订记录）

1. 唯一基准渲染机是 GitHub 托管的 `macos-26-intel`，Xcode 钉在 26.6，区域固定为 `zh_CN`、公制、摄氏（最初由已内联的 `ci_snapshot_locale.sh` 写入，现行写入逻辑位于 `.github/workflows/ci.yml` 的 `Reference locale` 步骤）。
2. 本机 `scripts/check.sh` 默认不把像素差异当失败。`--snapshots` 只额外跑一次本机比对，失败不阻断。
3. 更换 `macos-26-intel` 镜像或 Xcode 钉扎后必须重录。不放宽 `SnapshotAssertion.Tolerance`。

## 代价

- 改界面的 PR 在 `macos-test` 中同时承担单元测试与像素比对。
- 本机看到的像素和 CI 不同是预期结果。

## 修订记录

- 2026-11-30：CI 已将 Swift 单元测试（`--skip SnapshotTests`）与像素比对（`--filter SnapshotTests`）合并为单个 GitHub 托管 `macos-26-intel`（Xcode 26.6，`zh_CN` 公制摄氏，由 `ci.yml` 内联 `Reference locale` 步骤写入）`macos-test` job；不再保留独立的 `macos-snapshots` job、本地隔离 VM runner（`MACOS_CI_RUNNER`）或手动 `Record snapshots` 工作流。像素不匹配时 `macos-test` 通过 `SNAPSHOT_ARTIFACTS` 上传 `snapshot-failures` artifact；现行基线更新流程为：删视图时同步删断言并 `git rm` PNG，像素变动时仅从该 CI `snapshot-failures` artifact 下载 `macos-26-intel` 渲染图、目视核对后再单独提交（严禁提交本机渲染的 PNG 作为基准）。
- 2026-12-27：`macos-test` 拆成 `core`（`MijiaCoreTests`）和 `app`（其余测试目标，含像素比对）两台机器并行，由 `Package.swift` 读取 `TEST_SHARD` 决定。基准机型、Xcode、区域设置和基线更新流程不变。
