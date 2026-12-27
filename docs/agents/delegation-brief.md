# Delegation Brief Template

Paste these lines below the task-specific goal whenever handing a coding task to another model/worker:

- Start from a fresh `origin/main` in your own worktree; follow `main` later with `git merge origin/main` (never rebase or force-push).
- Quote specs instead of paraphrasing; if the brief conflicts with current code or an accepted ADR, verify against code and call it out in the PR.
- Run verification (`bash scripts/check.sh --changed`) in the foreground and wait for completion before ending your turn.
- Commit and push after each finished group of fixes so nothing is lost if a long thread hits a provider error (e.g. HTTP 400).
- In T3 Code, stop after opening the PR (the orchestrator watches checks via `watch_pull_request` and merges); otherwise follow [`docs/agents/issue-tracker.md`](issue-tracker.md) (`pr-ready.sh --wait --max-codex-rounds 2 <pr>`, merge `origin/main` on overlapping files, max 2 Codex rounds).
- Final line format: `PR <full URL>, head <SHA>, checks <state>`.

## Orchestrator Notes

- Keep delegation scoped to one PR per task; long multi-PR threads trigger recurring provider errors.
- If a worker dies mid-edit, commit and push its WIP worktree state before handing the branch and path to a replacement worker.
- `pr-ready.sh --wait` automatically dispatches `ci.yml` if GitHub drops the push event for >240 s (`--ci-kick-after`).
- A manual `gh workflow run ci.yml --ref <branch>` runs only the jobs the branch diff needs, like a PR. Add `-f full=true` for release builds and Intel Release tests (~50 min on macOS). Do not dispatch when the PR run for the same head already started.
