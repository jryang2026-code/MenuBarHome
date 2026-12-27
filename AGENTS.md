# MenuBarHome

macOS 菜单栏（Swift/AppKit+SwiftUI）与 Windows 托盘（Tauri+TS）智能家居控制中心，支持 HA 与米家云直连。

## 仓库与交付

- **唯一问题/PR 源**：GitHub `jryang2026-code/MenuBarHome`（`origin`，`gh` CLI）；`gitlab`/`nas` 只读镜像。
- **默认直推 `main`**：文案、文档、图标、局部 UI、测试、重构或脚本改进；推后确认远端 CI 全绿，区分「已推送」与「CI 已通过」。
- **必须走 PR（checks 全绿合入）的 5 类高风险面**：
  1. 登录/凭据/钥匙串与网络边界（`MiSession`、`KeychainHelper`/`CredentialVault`、`secureStore`、HTTP 同意、局域网校验）
  2. 控制写入与安全策略（控制指令、二次确认、`allOffTargets`、锁屏拦截）
  3. 迁移、跨源去重（`DeviceDeduplicator`）与黄金语料语义变更
  4. 自动更新与签名/发版（`Update*.swift`、`release.sh`、Ed25519 验签）
  5. 跨平台契约或打包/发布链（`.github/workflows/`、Windows 安装器）
- **PR 纪律**：代码 ≤~800 行（不计 PNG/夹具/锁文件）；Codex ≤2 轮（`bash scripts/pr-ready.sh --wait --max-codex-rounds 2 <pr>`），之后只修可达安全/丢数/崩溃，余转 issue；跟进 `main` 用 `git merge origin/main`（禁 rebase 强推）；串行合入，`main` 红先修；多行提交用 `git commit -F`。

## 本地验证

- 推/PR 前：`bash scripts/check.sh --changed`（大改/发版跑全量；改脚本加 `--script-tests`）。
- 提速：Windows 单测 `node windows/scripts/test-file.mjs tests/<file>.test.ts`；工作树全量 `bash scripts/shared_windows_deps.sh run npm --prefix windows test`。

## 按需文档

- [`GLOSSARY.md`](GLOSSARY.md) · [`docs/adr/INDEX.md`](docs/adr/INDEX.md) · [`CODING_STANDARDS.md`](CODING_STANDARDS.md) · [`DESIGN.md`](DESIGN.md)（`Classic/` 必读）· [`ACCESSIBILITY.md`](ACCESSIBILITY.md)
- `docs/agents/`：[`issue-tracker.md`](docs/agents/issue-tracker.md) · [`delegation-brief.md`](docs/agents/delegation-brief.md) · [`good-tests.md`](docs/agents/good-tests.md)（删改测试前先看） · [`windows-camera.md`](docs/agents/windows-camera.md) · [`in-app-update.md`](docs/agents/in-app-update.md) · [`release-checklist.md`](docs/agents/release-checklist.md) · [`release-mirrors.md`](docs/agents/release-mirrors.md) · [`cursor-cloud.md`](docs/agents/cursor-cloud.md)

## 安全红线

- **严禁**把含签名私钥的维护者 Mac 注册为自托管 runner。
- `git worktree list` 中他会话工作树仅只读；交付前核对 diff 与 `path:symbol`。
