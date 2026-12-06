#!/usr/bin/env bash
# update_cask.sh 的离线自检（issue #61，覆盖 on_arm / on_intel 单架构 DMG）。
#
# 用法：bash packaging/homebrew/self_test.sh
set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK=""
cleanup() { [ -n "$WORK" ] && [ -d "$WORK" ] && rm -rf "$WORK" || true; }
trap cleanup EXIT

passed=0
failed=0
ok() { passed=$((passed + 1)); echo "  ✅ $*"; }
bad() { failed=$((failed + 1)); echo "  ❌ $*" >&2; }

expect_fail() {
    local label="$1" want="$2"
    shift 2
    local status=0
    "$@" >"$WORK/out.log" 2>&1 || status=$?
    if [ "$status" -eq 0 ]; then
        bad "$label（命令意外成功）"
        sed 's/^/     /' "$WORK/out.log" >&2
        return
    fi
    if [ -n "$want" ] && [ "$status" != "$want" ]; then
        bad "$label（期望退出码 $want，实际 $status）"
        sed 's/^/     /' "$WORK/out.log" >&2
        return
    fi
    ok "$label（exit=$status）"
}

expect_ok() {
    local label="$1"
    shift
    if "$@" >"$WORK/out.log" 2>&1; then
        ok "$label"
    else
        bad "$label"
        sed 's/^/     /' "$WORK/out.log" >&2
    fi
}

sha256_of() {
    local file="$1"
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 < "$file" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum < "$file" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 < "$file" | awk '{print $NF}'
    else
        echo "缺少 SHA-256 工具" >&2; exit 1
    fi
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/menubarhome-cask-selftest.XXXXXX")"

prepare_copy() {
    local name="$1"
    local dir="$WORK/$name"
    mkdir -p "$dir"
    cp "$SCRIPT_DIR/update_cask.sh" "$dir/update_cask.sh"
    cp "$SCRIPT_DIR/menubarhome.rb.tmpl" "$dir/menubarhome.rb.tmpl"
    printf '%s\n' "$dir"
}

FIXTURE_ARM64="$WORK/MenuBarHome-1.6.0-arm64.dmg"
FIXTURE_INTEL="$WORK/MenuBarHome-1.6.0-x86_64.dmg"
printf 'synthetic arm64 dmg payload for self test\n' > "$FIXTURE_ARM64"
printf 'synthetic intel dmg payload for self test\n' > "$FIXTURE_INTEL"
SHA_ARM64="$(sha256_of "$FIXTURE_ARM64")"
SHA_INTEL="$(sha256_of "$FIXTURE_INTEL")"
FIXTURE_ARGS=(
    --source-arm64 "$FIXTURE_ARM64" --expected-sha256-arm64 "$SHA_ARM64"
    --source-intel "$FIXTURE_INTEL" --expected-sha256-intel "$SHA_INTEL"
)

echo "▶ [1/5] 正常路径（on_arm / on_intel）"
base="$(prepare_copy base)"
out="$WORK/out"
expect_ok "双架构 fixture 生成成功" \
    bash "$base/update_cask.sh" --version 1.6.0 "${FIXTURE_ARGS[@]}" \
        --cask-dir "$out" --github-output "$WORK/gh-out.txt"
generated="$out/menubarhome.rb"
[ -f "$generated" ] && ok "生成了 menubarhome.rb" || bad "没有生成 menubarhome.rb"
grep -qx '  version "1.6.0"' "$generated" && ok "version 行正确" || bad "version 行不正确"
grep -qx '  on_arm do' "$generated" && grep -qx '  on_intel do' "$generated" \
    && ok "包含 on_arm / on_intel stanza" || bad "缺少 on_arm / on_intel stanza"
grep -qx "    sha256 \"$SHA_ARM64\"" "$generated" && grep -qx "    sha256 \"$SHA_INTEL\"" "$generated" \
    && ok "双架构 sha256 行均正确" || bad "sha256 行不正确"
grep -qF 'MenuBarHome-#{version}-arm64.dmg' "$generated" \
    && grep -qF 'MenuBarHome-#{version}-x86_64.dmg' "$generated" \
    && ok "双架构 URL 正确" || bad "双架构 URL 不正确"
grep -qF 'depends_on macos: :sonoma' "$generated" && grep -qF 'app "MenuBarHome.app"' "$generated" \
    && ok "保留最低系统版本与 app artifact" || bad "关键 stanza 缺失"
if ! grep -v '^[[:space:]]*#' "$generated" | grep -Eq 'xattr|spctl|postflight|preflight'; then
    ok "生成结果不含 quarantine 绕过"
else
    bad "生成结果出现了 quarantine 绕过"
fi
if grep -qx "version=1.6.0" "$WORK/gh-out.txt" \
    && grep -qx "sha256_arm64=$SHA_ARM64" "$WORK/gh-out.txt" \
    && grep -qx "sha256_intel=$SHA_INTEL" "$WORK/gh-out.txt" \
    && grep -qx 'source_mode=fixture' "$WORK/gh-out.txt"; then
    ok "GITHUB_OUTPUT 风格输出正确"
else
    bad "GITHUB_OUTPUT 风格输出不正确"
fi
if command -v ruby >/dev/null 2>&1; then
    ruby -c "$generated" >/dev/null 2>&1 && ok "生成的 cask 通过 ruby -c 语法检查" || bad "生成的 cask 语法错误"
else
    echo "  ⏭ 跳过 ruby -c（本机没有 ruby；CI 的 ubuntu-latest 自带）"
fi

echo "▶ [2/5] SHA-256 与双架构 fixture 前置条件"
expect_fail "arm64 SHA-256 不符必须失败" 1 \
    bash "$base/update_cask.sh" --version 1.6.0 \
        --source-arm64 "$FIXTURE_ARM64" --expected-sha256-arm64 "0000000000000000000000000000000000000000000000000000000000000000" \
        --source-intel "$FIXTURE_INTEL" --expected-sha256-intel "$SHA_INTEL" \
        --cask-dir "$WORK/neg-sha-arm"
expect_fail "intel SHA-256 不符（含交叉填反）必须失败" 1 \
    bash "$base/update_cask.sh" --version 1.6.0 \
        --source-arm64 "$FIXTURE_ARM64" --expected-sha256-arm64 "$SHA_ARM64" \
        --source-intel "$FIXTURE_INTEL" --expected-sha256-intel "$SHA_ARM64" \
        --cask-dir "$WORK/neg-sha-intel"
expect_fail "只给单侧 fixture 必须失败" 1 \
    bash "$base/update_cask.sh" --version 1.6.0 \
        --source-arm64 "$FIXTURE_ARM64" --expected-sha256-arm64 "$SHA_ARM64" \
        --cask-dir "$WORK/neg-half"
expect_fail "fixture 的期望 SHA 格式错误必须失败" 1 \
    bash "$base/update_cask.sh" --version 1.6.0 \
        --source-arm64 "$FIXTURE_ARM64" --expected-sha256-arm64 "nothex" \
        --source-intel "$FIXTURE_INTEL" --expected-sha256-intel "$SHA_INTEL" \
        --cask-dir "$WORK/neg-badsha"
if [ -e "$WORK/neg-sha-arm" ] || [ -e "$WORK/neg-sha-intel" ] || [ -e "$WORK/neg-half" ] || [ -e "$WORK/neg-badsha" ]; then
    bad "失败的运行不应写出任何 cask 目录"
else
    ok "失败路径没有留下输出"
fi

echo "▶ [3/5] 版本号与参数把关"
for bad_version in "v1.6.0" "1.6" "1.6.0.1" "1.6.x" "0.0.0" "1.6.0/../x" "1.6.0; rm -rf /" ""; do
    expect_fail "版本 '$bad_version' 必须被拒绝" 2 \
        bash "$base/update_cask.sh" --version "$bad_version" "${FIXTURE_ARGS[@]}" --cask-dir "$WORK/neg-version"
done
expect_fail "未知参数必须被拒绝" 2 bash "$base/update_cask.sh" --version 1.6.0 --repo evil/fork --tag v9.9.9
expect_fail "缺少 --version 必须被拒绝" 2 bash "$base/update_cask.sh"

echo "▶ [4/5] 模板被改坏时必须拒绝"
postflight="$(prepare_copy postflight)"
printf '\n  postflight do\n    system_command "/usr/bin/xattr", args: ["-cr", "#{appdir}/MenuBarHome.app"]\n  end\n' \
    >> "$postflight/menubarhome.rb.tmpl"
expect_fail "模板带 xattr postflight 必须被拒绝" 1 \
    bash "$postflight/update_cask.sh" --version 1.6.0 "${FIXTURE_ARGS[@]}" --cask-dir "$WORK/neg-hook"

noapp="$(prepare_copy noapp)"
sed -i.bak 's|^  app "MenuBarHome.app"$|  # app stanza removed|' "$noapp/menubarhome.rb.tmpl"
expect_fail "模板缺 app stanza 必须被拒绝" 1 \
    bash "$noapp/update_cask.sh" --version 1.6.0 "${FIXTURE_ARGS[@]}" --cask-dir "$WORK/neg-noapp"

nosonoma="$(prepare_copy nosonoma)"
sed -i.bak 's|^  depends_on macos: :sonoma$||' "$nosonoma/menubarhome.rb.tmpl"
expect_fail "模板缺最低系统版本必须被拒绝" 1 \
    bash "$nosonoma/update_cask.sh" --version 1.6.0 "${FIXTURE_ARGS[@]}" --cask-dir "$WORK/neg-nosonoma"

echo "▶ [5/5] --check 漂移检测"
expect_ok "--check 对刚生成的内容通过" \
    bash "$base/update_cask.sh" --version 1.6.0 "${FIXTURE_ARGS[@]}" --cask-dir "$out" --check
drift="$WORK/drift"
mkdir -p "$drift"
sed "s/${SHA_INTEL}/deadbeef/" "$generated" > "$drift/menubarhome.rb"
expect_fail "--check 能发现被手改的 cask" 1 \
    bash "$base/update_cask.sh" --version 1.6.0 "${FIXTURE_ARGS[@]}" --cask-dir "$drift" --check
if cmp -s "$drift/menubarhome.rb" <(sed "s/${SHA_INTEL}/deadbeef/" "$generated"); then
    ok "--check 不修改已有文件"
else
    bad "--check 修改了已有文件"
fi
expect_fail "--check 在目录缺少 cask 时失败" 1 \
    bash "$base/update_cask.sh" --version 1.6.0 "${FIXTURE_ARGS[@]}" --cask-dir "$WORK/neg-check-missing" --check

echo
if [ "$failed" -ne 0 ]; then
    echo "❌ 自检失败：$failed 项（通过 $passed 项）" >&2
    exit 1
fi
echo "✅ 自检通过：$passed 项"
