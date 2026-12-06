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

expect_fn() {
    local disable_rg="$1" expected="$2" label="$3"
    shift 3
    local actual=0
    if CHECK_SH_DISABLE_RG="$disable_rg" "$@" >"$workdir/out.log" 2>&1; then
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

# 1. MijiaCore UI-import guard
ui_dir="$workdir/mijiacore"
mkdir -p "$ui_dir"
printf 'import Foundation\n' > "$ui_dir/Clean.swift"
expect_fn 1 1 "MijiaCore UI-import guard allows Foundation" check_mijiacore_ui_imports "$ui_dir"
printf 'import SwiftUI\n' > "$ui_dir/Bad.swift"
expect_fn 1 0 "MijiaCore UI-import guard catches SwiftUI (grep fallback)" check_mijiacore_ui_imports "$ui_dir"
printf '  import AppKit\n' > "$ui_dir/Bad.swift"
expect_fn 0 0 "MijiaCore UI-import guard catches AppKit" check_mijiacore_ui_imports "$ui_dir"

# 2. macOS 26 glass API guard
glass_dir="$workdir/app"
mkdir -p "$glass_dir"
printf 'Text("ok").background(.regularMaterial)\n' > "$glass_dir/View.swift"
expect_fn 0 1 "macOS 26 glass guard allows native Material" check_macos26_glass_apis "$glass_dir"
printf 'Text("bad").glassEffect(.regular)\n' > "$glass_dir/View.swift"
expect_fn 0 0 "macOS 26 glass guard catches .glassEffect(" check_macos26_glass_apis "$glass_dir"
printf 'if #available(macOS 26, *) {}\n' > "$glass_dir/View.swift"
expect_fn 1 0 "macOS 26 glass guard catches #available(macOS 26" check_macos26_glass_apis "$glass_dir"

# 3. Settings/Onboarding .secondary guard
sec_file="$workdir/SettingsSample.swift"
printf 'Text("ok").foregroundStyle(DesignTokens.secondaryText)\n' > "$sec_file"
expect_fn 0 1 "Settings .secondary guard allows DesignTokens.secondaryText" check_settings_secondary_text "$sec_file"
printf 'Text("bad").foregroundStyle(.secondary)\n' > "$sec_file"
expect_fn 0 0 "Settings .secondary guard catches .foregroundStyle(.secondary)" check_settings_secondary_text "$sec_file"
printf 'Text("bad").foregroundColor(.secondary)\n' > "$sec_file"
expect_fn 1 0 "Settings .secondary guard catches .foregroundColor(.secondary)" check_settings_secondary_text "$sec_file"

# 4. Task.sleep ratchet in Tests/
sleep_root="$workdir/sleep_case/Tests"
mkdir -p "$sleep_root/MijiaCoreTests" "$sleep_root/StateTestSupport"
printf 'try await Task.sleep(for: .milliseconds(5))\n' > "$sleep_root/StateTestSupport/Wait.swift"
printf 'try await Task.sleep(for: .milliseconds(5))\n' > "$sleep_root/MijiaCoreTests/SnapshotWait.swift"
printf '// try await Task.sleep(for: .milliseconds(5))\ntry await Task.sleep(for: .milliseconds(10))\n' > "$sleep_root/MijiaCoreTests/FooTests.swift"
expect_fn 0 0 "Task.sleep ratchet ignores helpers & comments and passes at budget" check_test_task_sleep_ratchet "$sleep_root" 1
printf 'try await Task.sleep(for: .milliseconds(10))\ntry await Task.sleep(for: .milliseconds(20))\n' > "$sleep_root/MijiaCoreTests/FooTests.swift"
expect_fn 1 1 "Task.sleep ratchet fails when exceeding budget" check_test_task_sleep_ratchet "$sleep_root" 1

# 5. Snapshot PNG cap
snap_dir="$workdir/snaps"
mkdir -p "$snap_dir/sub"
: > "$snap_dir/sub/a.png"
: > "$snap_dir/sub/b.png"
expect_fn 0 0 "Snapshot PNG cap passes at limit" check_snapshot_png_cap "$snap_dir" 2
: > "$snap_dir/sub/c.png"
expect_fn 0 1 "Snapshot PNG cap fails above limit" check_snapshot_png_cap "$snap_dir" 2

# 6. Contract fixture RFC1918 IP guard
contract_dir="$workdir/contracts"
mkdir -p "$contract_dir"
printf '{"ip": "192.0.2.10"}\n' > "$contract_dir/sample.json"
expect_fn 0 1 "Contract RFC1918 guard allows TEST-NET 192.0.2.x" check_contract_rfc1918_ips "$contract_dir"
printf '{"ip": "192.168.1.10"}\n' > "$contract_dir/sample.json"
expect_fn 0 0 "Contract RFC1918 guard catches 192.168.x.x" check_contract_rfc1918_ips "$contract_dir"
printf '{"ip": "172.20.0.5"}\n' > "$contract_dir/sample.json"
expect_fn 1 0 "Contract RFC1918 guard catches 172.16-31.x.x" check_contract_rfc1918_ips "$contract_dir"

# 7. Classic/ 4pt-grid spacing/padding ratchet
classic_grid_dir="$workdir/classic_grid"
mkdir -p "$classic_grid_dir"
cat > "$classic_grid_dir/Sample.swift" <<'EOF'
// HStack(spacing: 3) { .padding(.vertical, 2) }
VStack(spacing: ClassicDesign.Space.s) { // old spacing: 6
    HStack(spacing: 8) {
        Text("ok")
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .padding(.leading, v2)
    }
    HStack(spacing: 2) {
        Text("legacy")
    }
}
EOF
expect_fn 0 0 "Classic 4pt-grid ratchet ignores comments/4pt-grid/identifiers and passes at budget (rg)" check_classic_off_grid_spacing_ratchet "$classic_grid_dir" 1
expect_fn 1 0 "Classic 4pt-grid ratchet passes at budget (grep fallback)" check_classic_off_grid_spacing_ratchet "$classic_grid_dir" 1
printf 'Text("extra").padding(.leading, 10)\n' >> "$classic_grid_dir/Sample.swift"
expect_fn 0 1 "Classic 4pt-grid ratchet fails above budget on .padding(.leading, 10) (rg)" check_classic_off_grid_spacing_ratchet "$classic_grid_dir" 1
expect_fn 1 1 "Classic 4pt-grid ratchet fails above budget on .padding(.leading, 10) (grep fallback)" check_classic_off_grid_spacing_ratchet "$classic_grid_dir" 1

# 8. Classic/ Divider() ratchet
classic_div_dir="$workdir/classic_div"
mkdir -p "$classic_div_dir"
cat > "$classic_div_dir/Sample.swift" <<'EOF'
// Divider()
CustomDivider() // Divider()
Divider()
EOF
expect_fn 0 0 "Classic Divider ratchet ignores comments & CustomDivider and passes at budget (rg)" check_classic_divider_ratchet "$classic_div_dir" 1
expect_fn 1 0 "Classic Divider ratchet passes at budget (grep fallback)" check_classic_divider_ratchet "$classic_div_dir" 1
printf 'Divider().frame(height: 1)\n' >> "$classic_div_dir/Sample.swift"
expect_fn 0 1 "Classic Divider ratchet fails above budget (rg)" check_classic_divider_ratchet "$classic_div_dir" 1
expect_fn 1 1 "Classic Divider ratchet fails above budget (grep fallback)" check_classic_divider_ratchet "$classic_div_dir" 1

if CHECK_SH_DISABLE_RG=1 bash "$ROOT_DIR/scripts/check.sh" --lint-only >"$workdir/lint.log" 2>&1; then
    printf 'PASS check.sh --lint-only passes on repo with CHECK_SH_DISABLE_RG=1\n'
else
    printf 'FAIL check.sh --lint-only failed with CHECK_SH_DISABLE_RG=1\n' >&2
    sed 's/^/    /' "$workdir/lint.log" >&2
    failures=$((failures + 1))
fi

[ "$failures" -eq 0 ] || { printf '❌ %d 项自检失败\n' "$failures" >&2; exit 1; }
printf '✅ check.sh lint 兜底自检通过\n'
