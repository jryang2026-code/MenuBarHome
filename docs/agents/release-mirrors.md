# 大陆镜像 Release（Gitee / GitCode）

用于把公开 GitHub Release 的已校验附件同步到大陆可稳定访问的官方镜像，避免用户转向非官方第三方重构建包。

## 架构与约束

- **触发时机**：挂在 `.github/workflows/finalize.yml` 的独立 job `mirror-mainland`（`needs: finalize`、`continue-on-error: true`、20 分钟超时），调用 `scripts/mirror_release.sh`。**不放在 `release.yml`**，确保只有在 `finalize.yml` 校验完全部 16 个附件（含离线签名的 `.update.json`、`-macos.update.json` 及各自 `.ed25519.sig`）并公开后才同步镜像（「GitHub 上没有的版本，镜像上也不会有」）。
- **脚本边界**：仅复用/创建同 tag release 并补传缺失附件，不重编译、不改签名、不覆盖已有同名附件；单文件超 `MIRROR_MAX_ASSET_BYTES`（默认 100 MiB）跳过并警告；受 `MIRROR_BUDGET_SECONDS`（默认 300 s）预算保护，超时前主动收尾，重跑幂等补齐。
- **平台 API 差异**：Gitee 用表单创建 release 拿 `id` 并 multipart 上传 `releases/{id}/attach_files`（返回 200 且体为 `null` 按缺 release 处理）；GitCode 用 JSON 创建 release 并以 `GET releases/{tag}/upload_url` 预签名 `PUT` 上传；两者缺 tag 时均按镜像仓库自身 `default_branch` 落位（不假设 `main`）。

## 维护者一次性配置

1. 在 Gitee / GitCode 新建纯 Release 分发仓库（建议路径 `jryang2026-code/MenuBarHome`，**不要**镜像源码推送）。
2. 生成仅含 release 权限的访问令牌（Gitee：`projects`；GitCode：`access_token`），写入 GitHub Repository Secrets：
   - `GITEE_TOKEN`、`GITCODE_TOKEN`（未配时对应步骤自动跳过；删除 secret 即可停用）。
3. 若仓库路径不同于默认 `jryang2026-code/MenuBarHome`，配置 Repository Variables（`owner/repo` 格式）：
   - `GITEE_MIRROR_REPO`、`GITCODE_MIRROR_REPO`。

## 验证与排障

```bash
# 离线自检（无需 token）
bash scripts/test_mirror_release.sh

# 手动补传（token 仅走环境变量，不写入命令历史）
GITEE_TOKEN=*** GITEE_MIRROR_REPO=owner/repo MIRROR_BUDGET_SECONDS=300 \
  bash scripts/mirror_release.sh gitee v1.5.1 1.5.1 /path/to/dist
```

- **HTTP 401**：token 过期或缺少 release 权限。
- **建 release 报 HTTP 404**：镜像仓不存在或 `*_MIRROR_REPO` 格式错（须为 `owner/repo`）。
- **建 release 报分支不存在**：显式设 `MIRROR_TARGET_BRANCH=<分支或 commit SHA>`。
- **时间预算用尽 / 单文件跳过**：直接重跑补齐剩余附件，或调大 `MIRROR_BUDGET_SECONDS`；超过 100 MiB 受站点附件上限限制。
- **安全边界**：脚本严禁 `set -x` 或打印含 token 的 URL；镜像仅承载公开产物，应用内更新仍只认 `UpdateChecker.swift` 内置 Ed25519 公钥。
