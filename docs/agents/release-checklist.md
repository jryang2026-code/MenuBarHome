# 发版前检查清单（Release Checklist）

> 打 `vX.Y.Z` tag 前逐项核对以下人工门禁；`scripts/release.sh` 仅做本地 macOS 打包/签名/公证，不包含交互式 preflight 确认。

## 1. 文档与首屏素材同步（打 tag 前）

对照上一正式 tag 以来合入改动（`git log <last-tag>..HEAD --oneline`）：

- [ ] **双端文档与词表**：核对 [`README.md`](../../README.md)、[`README.zh-CN.md`](../../README.zh-CN.md)、[`docs/platform-matrix.md`](../platform-matrix.md)、[`docs/platform-matrix.zh-CN.md`](../platform-matrix.zh-CN.md) 与 [`GLOSSARY.md`](../../GLOSSARY.md)；所有平台能力声明必须有真实代码依据并同步 `docs/capabilities.json`。
- [ ] **首屏素材**：检查 `docs/assets/readme-v3/` 下动图与截图是否匹配当前发布界面与交互，重大 UI 变更须先重录再打 tag。
- [ ] **版本、变更日志与全量门禁**：
  - 将 [`CHANGELOG.md`](../../CHANGELOG.md) 中「未发布」整理入新版本段（已打 tag 的历史段严禁改写，已由 `check.sh` 拦截）。
  - 执行 `bash scripts/check.sh` 与 `bash scripts/check.sh --lint-only --script-tests`（自动校验六处版本元数据同步、文档链接、能力矩阵、支持设备表与脚本自检），确认无非预期跳过项。

- [ ] **Windows 安装版自测**（没有 Windows 真机时必跑）：先对待发分支跑 `gh workflow run ci.yml --ref <分支>`，再用该次运行编号跑 `gh workflow run windows-real-smoke.yml -f run_id=<编号> -f previous=<上一正式 tag>`；它在 Windows 上升级安装、连真实 Home Assistant 演示设备并核对收到的指令。不覆盖米家云设备和实体灯。

## 2. 两阶段发布与签名/镜像顺序

1. **阶段一（Draft）**：确认 `main` 远端 CI 全绿后，人工打并推送 `v<VERSION>` tag；`.github/workflows/release.yml` 构建双端安装包（含通用及 arm64/x86_64 单架构 DMG）与 SPDX SBOM 并写入未发布草稿（12 个待签附件）。需本地 Apple 公证 DMG 时见 [`scripts/release.sh`](../../scripts/release.sh) 顶部说明。
2. **阶段二（离线 Ed25519 签名）**：在可信本机下载草稿附件，按 [`docs/agents/in-app-update.md`](in-app-update.md) 与 `.github/workflows/finalize.yml` 提示使用离线私钥运行 `scripts/sign_update.swift`，上传 `.update.json`、`-macos.update.json` 及各自 `.ed25519.sig` 到该草稿（私钥永不进 GitHub）。
3. **阶段三（Finalize 与镜像）**：手动触发 `.github/workflows/finalize.yml`，经 `scripts/check_release.sh` 校验全部 16 个附件与签名后公开 Release，随后 `mirror-mainland` 按 [`docs/agents/release-mirrors.md`](release-mirrors.md) 同步大陆镜像。严禁对已公开发布的 Release 使用 `--clobber` 覆盖附件。
