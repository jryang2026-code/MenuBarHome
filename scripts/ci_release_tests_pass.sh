#!/usr/bin/env bash
# Did the Intel Release tests (or, with the argument `ci-pass`, a PR's whole CI run) already pass on
# exactly this source tree?
# ci.yml uploads an artifact named after the git tree when they pass. A squash merge of an
# up-to-date PR has the same tree as the PR's merge commit, so main need not repeat them.
# Prints `tree=<sha>`, `artifact=<name>` and `reuse=true|false` for $GITHUB_OUTPUT. Any doubt means false,
# and so does a manual run: someone asked for the tests.
set -euo pipefail

tree="$(git rev-parse 'HEAD^{tree}')"
artifact="${1:-intel-release-tests}-${tree}"
reuse=false

# Anyone can open a PR from a fork and upload an artifact with this name; count only runs whose
# code came from this repository.
trusted='[.artifacts[] | select((.expired | not) and .workflow_run.repository_id != null
    and .workflow_run.head_repository_id == .workflow_run.repository_id)] | length'
if [ "${GITHUB_EVENT_NAME:-}" != "workflow_dispatch" ] \
    && count="$(gh api "repos/${GITHUB_REPOSITORY}/actions/artifacts?name=${artifact}&per_page=100" --jq "$trusted" 2>/dev/null)" \
    && printf '%s' "$count" | grep -Eq '^[1-9][0-9]*$'; then
    reuse=true
fi

printf 'tree=%s\nartifact=%s\nreuse=%s\n' "$tree" "$artifact" "$reuse"
