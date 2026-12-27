#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v jq >/dev/null 2>&1 || { echo "⏭️  跳过 ci_release_tests_pass 自测：未找到 jq"; exit 0; }

workdir="$(mktemp -d "${TMPDIR:-/tmp}/release-tests-pass.XXXXXX")"
trap 'rm -rf "$workdir"' EXIT
# A stand-in gh that applies the real --jq filter to a canned response.
cat >"$workdir/gh" <<'GH'
#!/usr/bin/env bash
[ -n "${FAKE_RESPONSE:-}" ] || exit 1
printf '%s' "$FAKE_RESPONSE" | jq -r "${@: -1}"
GH
chmod +x "$workdir/gh"

failures=0
expect() {
    local label="$1" want="$2" response="$3" output
    output="$(PATH="$workdir:$PATH" GITHUB_REPOSITORY=owner/repo FAKE_RESPONSE="$response" bash scripts/ci_release_tests_pass.sh)"
    if printf '%s\n' "$output" | grep -Fxq "reuse=$want"; then
        printf 'PASS %s\n' "$label"
    else
        printf 'FAIL %s (expected reuse=%s)\n%s\n' "$label" "$want" "$output"
        failures=$((failures + 1))
    fi
}

expect "a pass from this repository is reused" true \
    '{"artifacts":[{"expired":false,"workflow_run":{"repository_id":1,"head_repository_id":1}}]}'
expect "a fork cannot vouch for a tree" false \
    '{"artifacts":[{"expired":false,"workflow_run":{"repository_id":1,"head_repository_id":2}}]}'
expect "an expired pass is ignored" false \
    '{"artifacts":[{"expired":true,"workflow_run":{"repository_id":1,"head_repository_id":1}}]}'
expect "missing run details are not trusted" false '{"artifacts":[{"expired":false,"workflow_run":null}]}'
expect "no earlier pass" false '{"artifacts":[]}'
GITHUB_EVENT_NAME=workflow_dispatch expect "a manual run always tests" false \
    '{"artifacts":[{"expired":false,"workflow_run":{"repository_id":1,"head_repository_id":1}}]}'
expect "an API failure runs the tests" false ''

tree="$(git rev-parse 'HEAD^{tree}')"
for args in "" "ci-pass"; do
    # shellcheck disable=SC2086
    if PATH="$workdir:$PATH" GITHUB_REPOSITORY=owner/repo FAKE_RESPONSE='' bash scripts/ci_release_tests_pass.sh $args \
        | grep -Fxq "artifact=${args:-intel-release-tests}-${tree}"; then
        printf 'PASS %s passes are kept apart\n' "${args:-intel-release-tests}"
    else
        printf 'FAIL %s passes are kept apart\n' "${args:-intel-release-tests}"
        failures=$((failures + 1))
    fi
done

[ "$failures" -eq 0 ] || exit 1
echo "✅ ci_release_tests_pass 自测通过"
