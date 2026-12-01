#!/usr/bin/env bash
# check.sh 无 rg（grep 兜底）下的 return 元组内联 await 规则自检（#629）。
set -euo pipefail
cd "$(dirname "$0")/.."

ROOT_DIR="$(pwd)"
workdir="$(mktemp -d "${TMPDIR:-/tmp}/check-lint-test.XXXXXX")"
trap 'rm -rf "$workdir"' EXIT

load_check_lib() { CHECK_SH_LIB_ONLY=1 source "$ROOT_DIR/scripts/check.sh"; }
load_check_lib

failures=0
expect_check() {
    local disable_rg="$1" expected="$2" label="$3" body="$4"
    local dir="$workdir/case" actual=0
    rm -rf "$dir" && mkdir -p "$dir"
    printf '%b\n' "$body" > "$dir/Sample.swift"
    if CHECK_SH_DISABLE_RG="$disable_rg" check_return_tuple_await "$dir" >"$workdir/out.log" 2>&1; then
        actual=0
    else
        actual=1
    fi
    if [ "$actual" = "$expected" ]; then
        printf 'PASS %s\n' "$label"
    else
        printf 'FAIL %s (expected=%s actual=%s)\n' "$label" "$expected" "$actual" >&2
        sed 's/^/    /' "$workdir/out.log" >&2
        failures=$((failures + 1))
    fi
}

expect_check 1 1 "grep fallback allows closure await inside returned tuple" \
    'return (stream, { await self.attach(continuation, token: token) })'
expect_check 1 1 "grep fallback ignores identifier containing await" \
    'return (state, awaitingChoice)'
expect_check 1 0 "grep fallback blocks single-line inline await in returned tuple" \
    'return (stream, await self.attach(continuation, token: token))'
expect_check 1 0 "grep fallback blocks tuple inline await after inner call parens" \
    'return (makeItem(), await fetchRelay())'

if command -v rg >/dev/null 2>&1; then
    expect_check 0 1 "rg allows closure await inside returned tuple" \
        'return (stream, { await self.attach(continuation, token: token) })'
    expect_check 0 0 "rg blocks multiline inline await in returned tuple" \
        'return (\n    stream,\n    await fetchRelay()\n)'
fi

if CHECK_SH_DISABLE_RG=1 bash "$ROOT_DIR/scripts/check.sh" --lint-only >"$workdir/lint.log" 2>&1; then
    printf 'PASS check.sh --lint-only passes on repo with CHECK_SH_DISABLE_RG=1\n'
else
    printf 'FAIL check.sh --lint-only failed with CHECK_SH_DISABLE_RG=1\n' >&2
    sed 's/^/    /' "$workdir/lint.log" >&2
    failures=$((failures + 1))
fi

[ "$failures" -eq 0 ] || { printf '❌ %d 项自检失败\n' "$failures" >&2; exit 1; }
printf '✅ check.sh lint 兜底自检通过\n'
