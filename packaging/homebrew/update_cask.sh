#!/usr/bin/env bash
# 生成 / 校验 Homebrew cask（issue #61，支持 on_arm / on_intel 单架构 DMG）。
#
# 用法：
#   packaging/homebrew/update_cask.sh --version 1.6.0                 # 下载已发布双单架构 DMG、校验后写入 Casks/
#   packaging/homebrew/update_cask.sh --version 1.6.0 --check         # 只校验现有 cask 是否与已发布版本一致
#   packaging/homebrew/update_cask.sh --version 1.6.0 --cask-dir out  # 写到别处（CI dry-run 的 artifact）
#   packaging/homebrew/update_cask.sh --version 1.6.0 \
#       --source-arm64 MenuBarHome-1.6.0-arm64.dmg --expected-sha256-arm64 <hex> \
#       --source-intel MenuBarHome-1.6.0-x86_64.dmg --expected-sha256-intel <hex>
set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

SOURCE_REPO="jryang2026-code/MenuBarHome"
SOURCE_HOST="github.com"
CASK_NAME="menubarhome"
APP_NAME="MenuBarHome"
TEMPLATE="$SCRIPT_DIR/${CASK_NAME}.rb.tmpl"
DEFAULT_CASK_DIR="$REPO_ROOT/packaging/homebrew/Casks"

TMP_DIR=""
fail() { echo "❌ $*" >&2; exit 1; }
info() { echo "▶ $*"; }
cleanup() { [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] && rm -rf "$TMP_DIR" || true; }
trap cleanup EXIT

usage() {
    cat >&2 <<'EOF'
用法：packaging/homebrew/update_cask.sh --version <X.Y.Z> [选项]

选项：
  --version <X.Y.Z>               要写进 tap 的 MenuBarHome 版本（不带 v 前缀，例如 1.6.0）
  --cask-dir <目录>               写入目录（默认 packaging/homebrew/Casks）
  --check                         不写文件；生成的 cask 与 --cask-dir 中的不一致时以非零码退出
  --source-arm64 <DMG>            离线 fixture：本地 arm64 DMG（须与其余三个离线参数同时提供）
  --expected-sha256-arm64 <hex>   离线 fixture 的独立期望 arm64 SHA-256（64 位十六进制）
  --source-intel <DMG>            离线 fixture：本地 x86_64 DMG
  --expected-sha256-intel <hex>   离线 fixture 的独立期望 x86_64 SHA-256（64 位十六进制）
  --github-output <文件>          把 version / sha256_arm64 / sha256_intel / mode 追加写入 $GITHUB_OUTPUT
  -h, --help                      显示本帮助
EOF
}

die_usage() { usage; exit 2; }

VERSION=""
CASK_DIR="$DEFAULT_CASK_DIR"
CHECK_ONLY=0
SOURCE_ARM64=""
EXPECTED_SHA_ARM64=""
SOURCE_INTEL=""
EXPECTED_SHA_INTEL=""
GITHUB_OUTPUT_FILE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --version) [ $# -ge 2 ] || die_usage; VERSION="$2"; shift 2 ;;
        --cask-dir) [ $# -ge 2 ] || die_usage; CASK_DIR="$2"; shift 2 ;;
        --check) CHECK_ONLY=1; shift ;;
        --source-arm64) [ $# -ge 2 ] || die_usage; SOURCE_ARM64="$2"; shift 2 ;;
        --expected-sha256-arm64) [ $# -ge 2 ] || die_usage; EXPECTED_SHA_ARM64="$(printf '%s' "$2" | tr 'A-F' 'a-f')"; shift 2 ;;
        --source-intel) [ $# -ge 2 ] || die_usage; SOURCE_INTEL="$2"; shift 2 ;;
        --expected-sha256-intel) [ $# -ge 2 ] || die_usage; EXPECTED_SHA_INTEL="$(printf '%s' "$2" | tr 'A-F' 'a-f')"; shift 2 ;;
        --github-output) [ $# -ge 2 ] || die_usage; GITHUB_OUTPUT_FILE="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "❌ 未知参数：$1" >&2; die_usage ;;
    esac
done

[ -n "$VERSION" ] || die_usage
if ! printf '%s' "$VERSION" | grep -Eq '^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$'; then
    echo "❌ 版本号必须是 X.Y.Z 形式的十进制版本（当前：'$VERSION'）" >&2
    exit 2
fi
if [ "$VERSION" = "0.0.0" ]; then
    echo "❌ 0.0.0 不是有效发布版本" >&2
    exit 2
fi

ARM64_NAME="${APP_NAME}-${VERSION}-arm64.dmg"
INTEL_NAME="${APP_NAME}-${VERSION}-x86_64.dmg"
ARM64_URL="https://${SOURCE_HOST}/${SOURCE_REPO}/releases/download/v${VERSION}/${ARM64_NAME}"
INTEL_URL="https://${SOURCE_HOST}/${SOURCE_REPO}/releases/download/v${VERSION}/${INTEL_NAME}"

[ -f "$TEMPLATE" ] || fail "缺少 cask 模板：$TEMPLATE"

sha256_of() {
    local file="$1"
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 < "$file" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum < "$file" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 < "$file" | awk '{print $NF}'
    else
        fail "缺少 SHA-256 工具（需要 shasum / sha256sum / openssl 之一）"
    fi
}

PYTHON_BIN=""
for cand in python3 python; do
    if command -v "$cand" >/dev/null 2>&1; then PYTHON_BIN="$cand"; break; fi
done
[ -n "$PYTHON_BIN" ] || fail "缺少 python3（用于解析 release JSON）"

http_get() {
    local url="$1" output="$2"
    shift 2
    curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 300 \
        --retry 3 --retry-delay 2 --retry-connrefused \
        "$@" -o "$output" "$url"
}

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/menubarhome-cask.XXXXXX")"
DOWNLOADED_ARM64="$TMP_DIR/$ARM64_NAME"
DOWNLOADED_INTEL="$TMP_DIR/$INTEL_NAME"
SOURCE_MODE="published"

fixture_flags_set=0
for f in "$SOURCE_ARM64" "$EXPECTED_SHA_ARM64" "$SOURCE_INTEL" "$EXPECTED_SHA_INTEL"; do
    [ -n "$f" ] && fixture_flags_set=$((fixture_flags_set + 1))
done
if [ "$fixture_flags_set" -gt 0 ]; then
    SOURCE_MODE="fixture"
    if [ -z "$SOURCE_ARM64" ] || [ -z "$SOURCE_INTEL" ]; then
        fail "离线 fixture 模式必须同时提供 --source-arm64、--expected-sha256-arm64、--source-intel 与 --expected-sha256-intel"
    fi
    [ -f "$SOURCE_ARM64" ] || fail "缺少本地 arm64 fixture：$SOURCE_ARM64"
    [ -f "$SOURCE_INTEL" ] || fail "缺少本地 x86_64 fixture：$SOURCE_INTEL"
    for hex in "$EXPECTED_SHA_ARM64" "$EXPECTED_SHA_INTEL"; do
        printf '%s' "$hex" | grep -Eq '^[0-9a-f]{64}$' \
            || fail "离线 fixture 必须提供合法 64 位十六进制期望 SHA-256"
    done
    cp "$SOURCE_ARM64" "$DOWNLOADED_ARM64"
    cp "$SOURCE_INTEL" "$DOWNLOADED_INTEL"
else
    command -v curl >/dev/null 2>&1 || fail "缺少 curl（下载已发布附件与读取 release 元数据）"
    info "读取已发布 release：${SOURCE_REPO} v${VERSION}"
    api_json="$TMP_DIR/release.json"
    api_headers=(-H "Accept: application/vnd.github+json")
    [ -n "${GH_TOKEN:-}" ] && api_headers+=(-H "Authorization: Bearer ${GH_TOKEN}")
    if ! http_get "https://api.github.com/repos/${SOURCE_REPO}/releases/tags/v${VERSION}" "$api_json" "${api_headers[@]}"; then
        echo "❌ 读不到 ${SOURCE_REPO} 的 v${VERSION} release（tag 必须存在且已正式发布）" >&2
        exit 2
    fi

    metadata="$TMP_DIR/metadata.env"
    "$PYTHON_BIN" - "$api_json" "$VERSION" "$ARM64_NAME" "$ARM64_URL" "$INTEL_NAME" "$INTEL_URL" > "$metadata" <<'PY' || exit 1
import json
import sys

json_path, version, arm_name, arm_url, intel_name, intel_url = sys.argv[1:7]
with open(json_path, encoding="utf-8") as handle:
    data = json.load(handle)

expected_tag = f"v{version}"
if data.get("tag_name") != expected_tag:
    sys.exit(f"❌ release 的 tag 是 {data.get('tag_name')!r}，不是 {expected_tag!r}")
if data.get("draft") is not False:
    sys.exit("❌ 该 release 仍是 draft：draft 附件对外不可下载，不能写进 cask")
if data.get("prerelease") is not False:
    sys.exit("❌ 该 release 标记为 prerelease，不进入默认 tap")

assets = {a.get("name"): a for a in data.get("assets") or [] if isinstance(a, dict)}
for prefix, name, expected_url in (("ARM64", arm_name, arm_url), ("INTEL", intel_name, intel_url)):
    dmg = assets.get(name)
    if dmg is None:
        sys.exit(f"❌ release 里没有名为 {name} 的单架构附件（现有：{sorted(assets)}）")
    if dmg.get("state") not in (None, "uploaded"):
        sys.exit(f"❌ {name} 的 state 是 {dmg.get('state')!r}，附件未上传完成")
    url = dmg.get("browser_download_url") or ""
    if url != expected_url:
        sys.exit(f"❌ 附件下载地址 {url!r} 与推导出的固定地址 {expected_url!r} 不一致")
    size = int(dmg.get("size") or 0)
    if size <= 0:
        sys.exit(f"❌ {name} 的大小是 {dmg.get('size')!r}")
    digest = dmg.get("digest") or ""
    if digest and not digest.startswith("sha256:"):
        sys.exit(f"❌ {name} 的 digest 不是 sha256：{digest!r}")
    sha_name = f"{name}.sha256"
    sha_asset = assets.get(sha_name)
    if sha_asset is not None and sha_asset.get("state") not in (None, "uploaded"):
        sys.exit(f"❌ {sha_name} 的 state 是 {sha_asset.get('state')!r}，附件未上传完成")
    print(f"{prefix}_API_DIGEST={digest[len('sha256:'):] if digest else ''}")
    print(f"{prefix}_SHA_PRESENT={1 if sha_asset else 0}")
    print(f"{prefix}_EXPECTED_SIZE={size}")
PY
    # shellcheck disable=SC1090
    . "$metadata"

    fetch_and_resolve_expected() {
        local label="$1" dmg_name="$2" dmg_url="$3" out_file="$4" api_digest="$5" sha_present="$6" expected_size="$7"
        local sha_name="${dmg_name}.sha256" sha_url="${dmg_url}.sha256" sidecar_digest=""
        if ! printf '%s' "$api_digest" | grep -Eq '^[0-9a-f]{64}$'; then
            [ "$sha_present" = "1" ] || fail "release 既没有 ${dmg_name} 的服务端 digest 也没有 ${sha_name} 附件"
            echo "::warning::${dmg_name} 没有服务端 digest，改用发布的 ${sha_name} 附件作为期望值。" >&2
            api_digest=""
        fi
        info "下载 ${dmg_url}" >&2
        http_get "$dmg_url" "$out_file" || fail "下载失败：$dmg_url"
        local actual_size
        actual_size="$(wc -c < "$out_file" | tr -d '[:space:]')"
        [ "$expected_size" = "$actual_size" ] || fail "${dmg_name} 下载字节数与元数据不一致：元数据 ${expected_size}，实际 ${actual_size}"
        if [ "$sha_present" = "1" ]; then
            local sha_file="$TMP_DIR/$sha_name"
            http_get "$sha_url" "$sha_file" || fail "下载失败：$sha_url"
            sidecar_digest="$(awk 'NR==1 {print tolower($1)}' "$sha_file")"
            printf '%s' "$sidecar_digest" | grep -Eq '^[0-9a-f]{64}$' || fail "${sha_name} 内容不是有效的 SHA-256"
            if [ -n "$api_digest" ] && [ "$sidecar_digest" != "$api_digest" ]; then
                fail "${dmg_name} 服务端 digest ${api_digest} 与 ${sha_name} 内容 ${sidecar_digest} 不一致"
            fi
        fi
        printf '%s\n' "${api_digest:-$sidecar_digest}"
    }

    EXPECTED_SHA_ARM64="$(fetch_and_resolve_expected arm64 "$ARM64_NAME" "$ARM64_URL" "$DOWNLOADED_ARM64" "$ARM64_API_DIGEST" "$ARM64_SHA_PRESENT" "$ARM64_EXPECTED_SIZE")"
    EXPECTED_SHA_INTEL="$(fetch_and_resolve_expected intel "$INTEL_NAME" "$INTEL_URL" "$DOWNLOADED_INTEL" "$INTEL_API_DIGEST" "$INTEL_SHA_PRESENT" "$INTEL_EXPECTED_SIZE")"

    info "核对 v${VERSION} 的 VERSION 文件"
    version_file="$TMP_DIR/VERSION"
    http_get "https://raw.githubusercontent.com/${SOURCE_REPO}/v${VERSION}/VERSION" "$version_file" \
        || fail "读不到 v${VERSION} 的 VERSION 文件（tag 是否存在？）"
    tag_version="$(tr -d '[:space:]' < "$version_file")"
    [ "$tag_version" = "$VERSION" ] || fail "v${VERSION} 的 VERSION 文件内容为 '${tag_version}'，与版本号不一致"
fi

verify_downloaded_dmg() {
    local file="$1" expected="$2" label="$3"
    [ -s "$file" ] || fail "${label} DMG 文件为空：$file"
    local actual
    actual="$(sha256_of "$file" | tr 'A-F' 'a-f')"
    printf '%s' "$actual" | grep -Eq '^[0-9a-f]{64}$' || fail "无法计算 ${label} SHA-256（得到 '${actual}'）"
    [ "$actual" = "$expected" ] || fail "${label} SHA-256 不匹配：期望 ${expected}，实际 ${actual}"
    info "${label} SHA-256 一致：${actual}" >&2
    printf '%s\n' "$actual"
}

actual_arm64_sha="$(verify_downloaded_dmg "$DOWNLOADED_ARM64" "$EXPECTED_SHA_ARM64" "arm64")"
actual_intel_sha="$(verify_downloaded_dmg "$DOWNLOADED_INTEL" "$EXPECTED_SHA_INTEL" "x86_64")"

RENDERED="$TMP_DIR/${CASK_NAME}.rb"
sed -e "s/@VERSION@/${VERSION}/g" \
    -e "s/@SHA256_ARM64@/${actual_arm64_sha}/g" \
    -e "s/@SHA256_INTEL@/${actual_intel_sha}/g" \
    "$TEMPLATE" > "$RENDERED"

if grep -q '@[A-Z0-9_]*@' "$RENDERED"; then
    fail "渲染后的 cask 仍有未替换的占位符：$(grep -o '@[A-Z0-9_]*@' "$RENDERED" | sort -u | tr '\n' ' ')"
fi
grep -qx "  version \"${VERSION}\"" "$RENDERED" || fail "渲染后的 cask 缺少 version \"${VERSION}\""
grep -qx "  on_arm do" "$RENDERED" || fail "渲染后的 cask 缺少 on_arm stanza"
grep -qx "  on_intel do" "$RENDERED" || fail "渲染后的 cask 缺少 on_intel stanza"
grep -qx "    sha256 \"${actual_arm64_sha}\"" "$RENDERED" || fail "渲染后的 cask 的 arm64 sha256 行不正确"
grep -qx "    sha256 \"${actual_intel_sha}\"" "$RENDERED" || fail "渲染后的 cask 的 intel sha256 行不正确"
grep -qF "https://${SOURCE_HOST}/${SOURCE_REPO}/releases/download/v#{version}/${APP_NAME}-#{version}-arm64.dmg" "$RENDERED" \
    || fail "渲染后的 cask 缺少固定的 arm64 DMG 地址"
grep -qF "https://${SOURCE_HOST}/${SOURCE_REPO}/releases/download/v#{version}/${APP_NAME}-#{version}-x86_64.dmg" "$RENDERED" \
    || fail "渲染后的 cask 缺少固定的 x86_64 DMG 地址"
grep -qF 'depends_on macos: :sonoma' "$RENDERED" || fail "cask 缺少 macOS 14 (Sonoma) 最低版本"
grep -qF "  app \"${APP_NAME}.app\"" "$RENDERED" || fail "cask 缺少 app \"${APP_NAME}.app\""
if grep -v '^[[:space:]]*#' "$RENDERED" | grep -Eq 'xattr|spctl|postflight|preflight|com\.apple\.quarantine'; then
    fail "cask 里不允许出现 quarantine 绕过（xattr / spctl / postflight / preflight）"
fi

TARGET_DIR="$CASK_DIR"
TARGET_FILE="$TARGET_DIR/${CASK_NAME}.rb"

if [ "$CHECK_ONLY" = "1" ]; then
    [ -f "$TARGET_FILE" ] || fail "${TARGET_FILE} 不存在：tap 还没有这个 cask"
    if ! diff -u "$TARGET_FILE" "$RENDERED" >&2; then
        echo "❌ ${TARGET_FILE} 与已发布 v${VERSION} 不一致" >&2
        exit 1
    fi
    echo "✅ cask 已与已发布 v${VERSION} 一致"
else
    mkdir -p "$TARGET_DIR" || fail "无法创建目录：$TARGET_DIR"
    tmp_target="$(mktemp "$TARGET_DIR/.${CASK_NAME}.rb.XXXXXX")"
    cp "$RENDERED" "$tmp_target"
    chmod 644 "$tmp_target"
    mv "$tmp_target" "$TARGET_FILE"
    echo "✅ 已写入 ${TARGET_FILE}（v${VERSION}，arm64=${actual_arm64_sha}，x86_64=${actual_intel_sha}）"
fi

if [ -n "$GITHUB_OUTPUT_FILE" ]; then
    {
        echo "version=${VERSION}"
        echo "sha256_arm64=${actual_arm64_sha}"
        echo "sha256_intel=${actual_intel_sha}"
        echo "cask=${CASK_NAME}.rb"
        echo "source_mode=${SOURCE_MODE}"
    } >> "$GITHUB_OUTPUT_FILE"
fi
