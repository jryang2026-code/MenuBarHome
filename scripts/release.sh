#!/bin/bash
# 打一个别人能直接安装的版本：正式签名 → 生成通用与单架构（arm64 / x86_64）DMG → 苹果公证 → 盖章。
#
# 一次性准备（需要苹果开发者账号，99 美元/年）：
#   1. 在 Xcode → Settings → Accounts 里创建 "Developer ID Application" 证书
#   2. 保存公证凭据：xcrun notarytool store-credentials menubarmijia-notary \
#        --apple-id 你的AppleID --team-id 你的TeamID --password App专用密码
#
# 用法：
#   DEVELOPER_ID="Developer ID Application: 你的名字 (TEAMID)" bash scripts/release.sh
#   可选：NOTARY_PROFILE=menubarmijia-notary（默认值）；SKIP_NOTARIZE=1 只签名不公证
#   可选：MACOS_CERT_SHA1=<40 位十六进制>（不传则从钥匙串按签名身份反查）
#   可选：UPDATE_MIN_FROM=<x.y.z>（仅限本机离线出包时顺带签发 .update.json 与 -macos.update.json；CI 严禁传入）
#   若不传 DEVELOPER_ID，脚本会自动在钥匙串中查找 "Developer ID Application:" 证书。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [ "${GITHUB_ACTIONS:-}" = "true" ] && { [ -n "${MENUBARMIJIA_UPDATE_SIGNING_KEY:-}" ] || [ -n "${UPDATE_MIN_FROM:-}" ]; }; then
    echo "❌ CI 严禁接触 Ed25519 更新签名私钥或在构建阶段生成签名清单（ADR-0005）。" >&2
    exit 1
fi

if [ -z "${DEVELOPER_ID:-}" ]; then
    AUTO_DEV_ID="$(security find-identity -v -p codesigning 2>/dev/null | grep -o '"Developer ID Application: [^"]*"' | head -n 1 | tr -d '"' || true)"
    DEVELOPER_ID="${AUTO_DEV_ID:--}"
fi
NOTARY_PROFILE="${NOTARY_PROFILE:-menubarmijia-notary}"
VERSION="$(tr -d '[:space:]' < VERSION)"
APP="$ROOT/MenuBarHome.app"
DIST="$ROOT/dist"
DMG="$DIST/MenuBarHome-$VERSION.dmg"
DMG_ARM64="$DIST/MenuBarHome-$VERSION-arm64.dmg"
DMG_X86_64="$DIST/MenuBarHome-$VERSION-x86_64.dmg"
ALL_DMGS=("$DMG" "$DMG_ARM64" "$DMG_X86_64")

echo "▶ [0/5] 运行门禁检查与 Release 模式单元测试..."
bash scripts/check.sh --lint-only
# release.yml sets RELEASE_TESTS_PASSED_TREE when ci.yml already ran these exact tests on this git tree.
if [ -n "${RELEASE_TESTS_PASSED_TREE:-}" ] \
    && [ "$RELEASE_TESTS_PASSED_TREE" = "$(git rev-parse 'HEAD^{tree}')" ] \
    && [ -z "$(git status --porcelain --untracked-files=no)" ]; then
    echo "✅ 同一份代码（tree ${RELEASE_TESTS_PASSED_TREE}）已在 CI 通过 Release 单元测试，不再重复编译测试。"
else
    swift build -c release --build-tests -Xswiftc -enable-testing
    bash scripts/ci_swift_test.sh -c release --no-parallel --skip '(^|[./])SnapshotTests(/|$)' --skip-build
fi

if [ "$DEVELOPER_ID" = "-" ]; then
    echo "❌ 未找到代码签名身份：发布包必须用固定证书签名，并钉住证书 SHA-1（更新校验依赖它）。" >&2
    echo "   请用 DEVELOPER_ID=\"Developer ID Application: ...\" 或导入证书后重跑；仅本机自用请直接调用 scripts/build_app.sh。" >&2
    exit 1
fi
MACOS_CERT_SHA1="$(printf '%s' "${MACOS_CERT_SHA1:-}" | tr 'A-F' 'a-f')"
if ! printf '%s' "$MACOS_CERT_SHA1" | grep -Eq '^[0-9a-f]{40}$'; then
    MACOS_CERT_SHA1="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -v id="$DEVELOPER_ID" 'index($0, id) { print $2; exit }' \
        | tr 'A-F' 'a-f' || true)"
    if ! printf '%s' "$MACOS_CERT_SHA1" | grep -Eq '^[0-9a-f]{40}$'; then
        MACOS_CERT_SHA1="$(security find-certificate -c "$DEVELOPER_ID" -p 2>/dev/null \
            | openssl x509 -noout -fingerprint -sha1 2>/dev/null \
            | sed 's/^.*=//' | tr -d ':' | tr 'A-F' 'a-f' || true)"
    fi
fi
if ! printf '%s' "$MACOS_CERT_SHA1" | grep -Eq '^[0-9a-f]{40}$'; then
    echo "❌ 无法确定签名证书 SHA-1（当前：${MACOS_CERT_SHA1:-<空>}）；发布流程不会产出没有 pin 的包。" >&2
    echo "   请显式传入 MACOS_CERT_SHA1=<40 位十六进制>，或确认钥匙串里有可用的开发者证书。" >&2
    exit 1
fi

echo "▶ [1/5] 编译并签名通用版 MenuBarHome $VERSION (SIGN_IDENTITY=$DEVELOPER_ID, CERT_SHA1=$MACOS_CERT_SHA1)"
ARCHS=universal SKIP_RESTART=1 MACOS_CERT_SHA1="$MACOS_CERT_SHA1" SIGN_IDENTITY="$DEVELOPER_ID" bash scripts/build_app.sh
codesign --verify --strict --verbose=2 "$APP"

verify_app_cert_pin() {
    local app_bundle="$1"
    local pinned cert_tmp actual_sha1
    pinned="$(/usr/libexec/PlistBuddy -c "Print :MijiaCodeSignCertSHA1" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)"
    if ! printf '%s' "$pinned" | grep -Eq '^[0-9a-f]{40}$' || [ "$pinned" != "$MACOS_CERT_SHA1" ]; then
        echo "❌ $app_bundle 的 MijiaCodeSignCertSHA1（${pinned:-<空>}）与期望（${MACOS_CERT_SHA1}）不一致。" >&2
        exit 1
    fi
    cert_tmp="$(mktemp -d "${TMPDIR:-/tmp}/mmb-release-cert.XXXXXX")"
    if ! (cd "$cert_tmp" && codesign -d --extract-certificates "$app_bundle" >/dev/null 2>&1) || [ ! -s "$cert_tmp/codesign0" ]; then
        rm -rf "$cert_tmp"
        echo "❌ 无法从 $app_bundle 提取实际签名叶证书（codesign0）。" >&2
        exit 1
    fi
    actual_sha1="$(openssl x509 -inform DER -in "$cert_tmp/codesign0" -noout -fingerprint -sha1 2>/dev/null \
        | sed 's/^.*=//' | tr -d ':' | tr 'A-F' 'a-f' || true)"
    rm -rf "$cert_tmp"
    if [ "$actual_sha1" != "$MACOS_CERT_SHA1" ]; then
        echo "❌ $app_bundle 实际签名叶证书 SHA-1（${actual_sha1:-<空>}）与 MijiaCodeSignCertSHA1（${MACOS_CERT_SHA1}）不一致！" >&2
        exit 1
    fi
}
verify_app_cert_pin "$APP"

APP_CODESIGN_ARGS=(--force --options runtime)
if security find-certificate -c "$DEVELOPER_ID" -p 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null | grep -q "Apple"; then
    APP_CODESIGN_ARGS+=(--timestamp)
fi

build_dmg_variant() {
    local out_dmg="$1"
    local thin_arch="${2:-}"
    local stage_dir="$DIST/stage-${thin_arch:-universal}"
    rm -rf "$stage_dir" && mkdir -p "$stage_dir"
    cp -R "$APP" "$stage_dir/MenuBarHome.app"
    if [ -n "$thin_arch" ]; then
        lipo -thin "$thin_arch" "$APP/Contents/MacOS/MenuBarMijiaApp" -output "$stage_dir/MenuBarHome.app/Contents/MacOS/MenuBarMijiaApp"
        chmod +x "$stage_dir/MenuBarHome.app/Contents/MacOS/MenuBarMijiaApp"
        codesign "${APP_CODESIGN_ARGS[@]}" --sign "$DEVELOPER_ID" "$stage_dir/MenuBarHome.app"
        codesign --verify --strict --verbose=2 "$stage_dir/MenuBarHome.app"
        verify_app_cert_pin "$stage_dir/MenuBarHome.app"
    fi
    ln -s /Applications "$stage_dir/Applications"
    hdiutil create -volname "MenuBarHome $VERSION" -srcfolder "$stage_dir" -ov -format ULMO "$out_dmg" >/dev/null
    rm -rf "$stage_dir"
}

echo "▶ [2/5] 制作通用 DMG（兼容 <=v1.5.0）与 arm64 / x86_64 单架构 DMG"
rm -rf "$DIST" && mkdir -p "$DIST"
build_dmg_variant "$DMG" ""
build_dmg_variant "$DMG_ARM64" "arm64"
build_dmg_variant "$DMG_X86_64" "x86_64"

if [ "${SKIP_NOTARIZE:-0}" = "1" ]; then
    for dmg_file in "${ALL_DMGS[@]}"; do
        codesign --force --sign "$DEVELOPER_ID" "$dmg_file"
    done
    echo "ℹ️  已生成本地签名 DMG（通用 + arm64 + x86_64，SKIP_NOTARIZE=1）。"
else
    for dmg_file in "${ALL_DMGS[@]}"; do
        codesign --force --timestamp --sign "$DEVELOPER_ID" "$dmg_file"
    done
    echo "▶ [3/5] 提交苹果公证（通常 1–5 分钟）"
    for dmg_file in "${ALL_DMGS[@]}"; do
        if [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_PASSWORD:-}" ]; then
            xcrun notarytool submit "$dmg_file" \
                --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait
        else
            xcrun notarytool submit "$dmg_file" --keychain-profile "$NOTARY_PROFILE" --wait
        fi
    done

    echo "▶ [4/5] 盖章（离线也能通过系统检查）"
    for dmg_file in "${ALL_DMGS[@]}"; do
        xcrun stapler staple "$dmg_file"
        spctl -a -t open --context context:primary-signature -v "$dmg_file"
    done
fi

echo "▶ [5/5] 最终检查（挂载核对签名、证书 pin、架构切片与路径脱敏）"
DMG_MNT=""
detach_dmg() {
    if [ -n "${DMG_MNT:-}" ] && [ -d "$DMG_MNT" ]; then
        hdiutil detach "$DMG_MNT" -force >/dev/null 2>&1 || true
        rmdir "$DMG_MNT" >/dev/null 2>&1 || true
        DMG_MNT=""
    fi
}
trap detach_dmg EXIT

verify_mounted_dmg() {
    local dmg_file="$1"
    local expected_archs_sorted="$2"
    DMG_MNT="$(mktemp -d "${TMPDIR:-/tmp}/mmb-release-dmg.XXXXXX")"
    if ! hdiutil attach -readonly -nobrowse -noverify -mountpoint "$DMG_MNT" "$dmg_file" >/dev/null 2>&1; then
        sleep 1
        hdiutil attach -readonly -nobrowse -noverify -mountpoint "$DMG_MNT" "$dmg_file" >/dev/null
    fi
    local mounted_app="$DMG_MNT/MenuBarHome.app"
    [ -d "$mounted_app" ] || { echo "❌ $(basename "$dmg_file") 挂载后未找到 MenuBarHome.app！" >&2; exit 1; }
    codesign --verify --deep --strict "$mounted_app"
    verify_app_cert_pin "$mounted_app"
    local archs_sorted
    archs_sorted="$(lipo -archs "$mounted_app/Contents/MacOS/MenuBarMijiaApp" 2>/dev/null | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ')"
    if [ "$archs_sorted" != "$expected_archs_sorted" ]; then
        echo "❌ $(basename "$dmg_file") 架构不匹配（实际：${archs_sorted:-<空>}，期望：${expected_archs_sorted}）" >&2
        exit 1
    fi
    if grep -aq "/Users/" "$mounted_app/Contents/MacOS/MenuBarMijiaApp"; then
        echo "❌ 检测到 $(basename "$dmg_file") 内二进制残留本机路径 (/Users/)，已中止发布！" >&2
        grep -aob "/Users/" "$mounted_app/Contents/MacOS/MenuBarMijiaApp" | head -n 5 >&2
        exit 1
    fi
    detach_dmg
}

verify_mounted_dmg "$DMG" "arm64 x86_64 "
verify_mounted_dmg "$DMG_ARM64" "arm64 "
verify_mounted_dmg "$DMG_X86_64" "x86_64 "
trap - EXIT

for dmg_file in "${ALL_DMGS[@]}"; do
    (cd "$DIST" && shasum -a 256 "$(basename "$dmg_file")" | tee "$(basename "$dmg_file").sha256")
done

if [ -n "${UPDATE_MIN_FROM:-}" ]; then
    echo "▶ 使用本机离线私钥签发双清单（.update.json + -macos.update.json）"
    swift scripts/sign_update.swift --min-from "$UPDATE_MIN_FROM" "$DMG" --dmg-arm64 "$DMG_ARM64" --dmg-x86-64 "$DMG_X86_64"
fi

echo "✅ 完成：$DMG / $DMG_ARM64 / $DMG_X86_64"
echo "   下一步：先人工创建并推送 tag v${VERSION}；.github/workflows/release.yml 只构建 draft，"
echo "   离线用 scripts/sign_update.swift 签好 .update.json 与 -macos.update.json 后，运行 Finalize Release（finalize.yml）正式发布。"
