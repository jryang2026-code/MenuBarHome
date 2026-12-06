# Issue Tracker & PR Workflow

All issues and PRs live on GitHub (`jryang2026-code/MenuBarHome`, `gh` CLI). Issues and PRs share one sequence.

## Triage Labels

- `needs-triage` — Maintainer evaluation needed
- `needs-info` — Waiting on reporter
- `ready-for-agent` — Fully specified for autonomous implementation
- `ready-for-human` — Requires human implementation
- `wontfix` — Out of scope / will not implement

## CI & PR Helper Scripts

- **Triage red CI first**: `bash scripts/ci-failures.sh <run-id|pr>` (summarizes failed jobs, Swift/Node test failures, build errors, crashes, snapshot mismatches, and matches known open flaky issues). Full logs & check-run annotations: `bash scripts/ci_errors.sh <run-id>`.
- **Wait for PR readiness**: `bash scripts/pr-ready.sh --wait --max-codex-rounds 2 <pr>` returns `0` when checks + Codex are ready, `1` on blockers, and `3` immediately when CI is green without a Codex review on a subsequent push (trigger `@codex review` or run local `codex review` instead of waiting idle).
- **Push batching**: Run `git merge origin/main` only on conflict or required base-behind check; batch fixes into one push so running macOS CI jobs are not repeatedly cancelled.
- **Merge**: `bash scripts/merge-pr.sh <pr> <head-sha>` (squashes and watches `main` CI; if merging via plain `gh pr merge --squash --delete-branch`, watch `main` CI manually).

## Historical Migration Note (Pre-2026-11 Issues)

- Issues `#1`–`#31` migrated from GitLab; titles starting with `[GH#<old>]` migrated from the suspended `jryang1997` account (translate old numbers via title prefix, and prefer the top `> 原 GitHub Issue … 前置：Blocked by GH#…` banner over broken `#$(cat n9)` placeholders in migrated bodies). Commit refs `!1`–`!54` point to historical GitLab MRs.

## Skill & Wayfinder Conventions

- **PRs as a request surface**: `no`.
- **Publish / fetch ticket**: `gh issue create --label ready-for-agent` / `gh issue view <n> --comments`.
- **Wayfinder maps**: Map issue uses label `wayfinder:map`; child tickets list `Part of #<map>`, label `wayfinder:<research|prototype|grilling|task>`, and `Blocked by: #<n>`. Frontier: `gh issue list --label ready-for-agent --state open` (skip issues with open blockers, assignee, `claimed:*`, or open PR). Claim first via `gh issue edit <n> --add-assignee @me`.
