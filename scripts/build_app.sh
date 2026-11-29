#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# scripts/check.sh installs the shared pre-commit hook; keeping one owner avoids a stale link.

VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION" 2>/dev/null || echo 1.0.0)"
BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
# 留空 =优先使用本机钥匙串中的 "MenuBarMijia Release Signing" 固定签名证书（支持应用内自更新），
# 找不到时退回本机临时 ad-hoc 签名；发布或 CI 可显式传入：
#   MACOS_SIGNING_IDENTITY  codesign 身份名称（CI secret 导入后自动填）
#   MACOS_CERT_SHA1         该证书的 SHA-1（40 位十六进制），会写进 Info.plist 供更新校验钉住
# SIGN_IDENTITY 为旧调用方式（scripts/release.sh）保留。
DEFAULT_RELEASE_SIGN_IDENTITY="MenuBarMijia Release Signing"
if [ -z "${MACOS_SIGNING_IDENTITY:-}" ] && [ -z "${SIGN_IDENTITY:-}" ]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$DEFAULT_RELEASE_SIGN_IDENTITY\""; then
        SIGN_IDENTITY="$DEFAULT_RELEASE_SIGN_IDENTITY"
    else
        SIGN_IDENTITY="-"
    fi
else
    SIGN_IDENTITY="${MACOS_SIGNING_IDENTITY:-${SIGN_IDENTITY:--}}"
fi
MACOS_CERT_SHA1="$(printf '%s' "${MACOS_CERT_SHA1:-}" | tr 'A-F' 'a-f')"
if [ "$SIGN_IDENTITY" != "-" ] && [ -z "$MACOS_CERT_SHA1" ]; then
    MACOS_CERT_SHA1="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -v id="$SIGN_IDENTITY" 'index($0, id) { print $2; exit }' \
        | tr 'A-F' 'a-f' || true)"
fi
if [ "$SIGN_IDENTITY" != "-" ] && [ -z "$MACOS_CERT_SHA1" ]; then
    MACOS_CERT_SHA1="$(security find-certificate -c "$SIGN_IDENTITY" -p 2>/dev/null \
        | openssl x509 -noout -fingerprint -sha1 2>/dev/null \
        | sed 's/^.*=//' \
        | tr -d ':' \
        | tr 'A-F' 'a-f' || true)"
fi
if [ "$SIGN_IDENTITY" != "-" ] && [ -z "$MACOS_CERT_SHA1" ]; then
    echo "❌ 无法确定签名证书 SHA-1，已停止打包；应用内更新必须钉住签名身份。" >&2
    exit 1
fi
if [ -n "$MACOS_CERT_SHA1" ] && ! printf '%s' "$MACOS_CERT_SHA1" | grep -Eq '^[0-9a-f]{40}$'; then
    echo "❌ MACOS_CERT_SHA1 必须是 40 位十六进制证书 SHA-1" >&2
    exit 1
fi

REQUESTED_ARCHS="${ARCHS:-universal}"
case "$REQUESTED_ARCHS" in
    universal|"arm64 x86_64"|"x86_64 arm64")
        TARGET_ARCHS=(arm64 x86_64)
        ;;
    native)
        TARGET_ARCHS=("$(uname -m)")
        ;;
    arm64|x86_64)
        TARGET_ARCHS=("$REQUESTED_ARCHS")
        ;;
    *)
        echo "❌ ARCHS 只能是 universal、native、arm64 或 x86_64（当前：$REQUESTED_ARCHS）" >&2
        exit 1
        ;;
esac
SWIFT_ARCH_ARGS=()
for arch in "${TARGET_ARCHS[@]}"; do
    SWIFT_ARCH_ARGS+=(--arch "$arch")
done
echo "▶ 正在编译 MenuBarMijiaApp $VERSION (Release: ${TARGET_ARCHS[*]})..."
swift build -c release --product MenuBarMijiaApp "${SWIFT_ARCH_ARGS[@]}"

BIN_PATH="$(swift build -c release --product MenuBarMijiaApp "${SWIFT_ARCH_ARGS[@]}" --show-bin-path)/MenuBarMijiaApp"
BUILT_ARCHS="$(lipo -archs "$BIN_PATH" 2>/dev/null || true)"
for arch in "${TARGET_ARCHS[@]}"; do
    if ! printf '%s' "$BUILT_ARCHS" | grep -qw "$arch"; then
        echo "❌ MenuBarMijiaApp 未包含期望二进制架构（当前：${BUILT_ARCHS:-<未知>}，期望：${TARGET_ARCHS[*]}）" >&2
        exit 1
    fi
done
APP_DIR="$ROOT/MenuBarHome.app"
rm -rf "$ROOT/米家控制中心.app" "$ROOT/MenuMijia.app"  # 清理旧名字产物

WAS_RUNNING=0
if [ "${SKIP_RESTART:-0}" != "1" ]; then
    if pgrep -x MenuBarMijiaApp >/dev/null 2>&1; then
        WAS_RUNNING=1
        killall MenuBarMijiaApp 2>/dev/null || true
        sleep 0.5
    fi
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"
cp "$ROOT/Resources/AppIcon/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$ROOT/Resources/AppIcon/AppIcon-Dark.icns" "$APP_DIR/Contents/Resources/AppIcon-Dark.icns"
cp "$ROOT/Resources/AppIcon/AppIcon-Light.icns" "$APP_DIR/Contents/Resources/AppIcon-Light.icns"
cp "$ROOT/Resources/AppIcon/Assets.car" "$APP_DIR/Contents/Resources/Assets.car"
RESOURCE_BUNDLE="$(dirname "$BIN_PATH")/MenuBarMijia_MijiaCore.bundle"
if [ ! -d "$RESOURCE_BUNDLE" ]; then
    echo "❌ 缺少本地化资源包 MenuBarMijia_MijiaCore.bundle" >&2
    exit 1
fi
cp -R "$RESOURCE_BUNDLE" "$APP_DIR/Contents/Resources/MenuBarMijia_MijiaCore.bundle"

if [ "${PTZ_BRIDGE:-1}" = "1" ]; then
    PATCHED_GO2RTC="$ROOT/scripts/go2rtc-ptz/out/go2rtc-universal"
    PATCH_SHA="$(shasum -a 256 "$ROOT/scripts/go2rtc-ptz/patches/0001-xiaomi-ptz.patch" | awk '{print $1}')"
    MANIFEST="$ROOT/scripts/go2rtc-ptz/out/go2rtc-ptz.manifest"
    MANIFEST_SHA="$(sed -n 's/^patch_sha256=//p' "$MANIFEST" 2>/dev/null || true)"
    if [ ! -x "$PATCHED_GO2RTC" ] || [ "$MANIFEST_SHA" != "$PATCH_SHA" ]; then
        echo "▶ PTZ_BRIDGE=1：构建或更新带云台补丁的 go2rtc（patch ${PATCH_SHA}）"
        rm -f "$PATCHED_GO2RTC"
        bash "$ROOT/scripts/go2rtc-ptz/build.sh" --macos-only || {
            echo "❌ PTZ_BRIDGE=1 但补丁桥构建失败，拒绝打出没有云台能力的包" >&2
            exit 1
        }
        MANIFEST_SHA="$(sed -n 's/^patch_sha256=//p' "$MANIFEST" 2>/dev/null || true)"
        if [ "$MANIFEST_SHA" != "$PATCH_SHA" ]; then
            echo "❌ 补丁桥 manifest 与当前 patch 不一致" >&2
            exit 1
        fi
    fi
    PATCHED_ARCHS="$(lipo -archs "$PATCHED_GO2RTC" 2>/dev/null || true)"
    if ! printf '%s' "$PATCHED_ARCHS" | grep -qw "arm64" || ! printf '%s' "$PATCHED_ARCHS" | grep -qw "x86_64"; then
        echo "❌ PTZ_BRIDGE=1 但产物不是 arm64+x86_64 通用二进制：$PATCHED_ARCHS" >&2
        exit 1
    fi
    if ! strings "$PATCHED_GO2RTC" | grep -F "api/xiaomi/ptz" >/dev/null 2>&1 \
        || ! strings "$PATCHED_GO2RTC" | grep -F "X-MenuBarMijia-PTZ" >/dev/null 2>&1; then
        echo "❌ PTZ_BRIDGE=1 但产物缺少 /api/xiaomi/ptz 路由或版本头" >&2
        exit 1
    fi
    echo "▶ 使用带云台补丁的 go2rtc ($PATCHED_ARCHS)"
    GO2RTC_CACHED="$PATCHED_GO2RTC"
else
    echo "ℹ️ PTZ_BRIDGE=0：打进官方 go2rtc，不包含云台补丁"
    GO2RTC_CACHED="$HOME/Library/Application Support/MenuBarMijia/bin/go2rtc"
fi
GO2RTC_ARCHS="$(lipo -archs "$GO2RTC_CACHED" 2>/dev/null || true)"
if ! (printf '%s' "$GO2RTC_ARCHS" | grep -qw "arm64" && printf '%s' "$GO2RTC_ARCHS" | grep -qw "x86_64"); then
    echo "▶ 正在准备通用架构 go2rtc (arm64 + x86_64, v1.9.15)..."
    GO2RTC_TMP="$(mktemp -d)"
    GO2RTC_ARM64_SHA256="d0cf858a71803dce2377423bc830639137ee96c335f88e9912e7f7898374266d"
    GO2RTC_AMD64_SHA256="7ca6075421b824eebe0383d20bd42a6f6a7ec7591a60931d42290f1d375169b9"
    if curl -fsSL --retry 2 --max-time 45 "https://github.com/AlexxIT/go2rtc/releases/download/v1.9.15/go2rtc_mac_arm64.zip" -o "$GO2RTC_TMP/arm64.zip" \
        && curl -fsSL --retry 2 --max-time 45 "https://github.com/AlexxIT/go2rtc/releases/download/v1.9.15/go2rtc_mac_amd64.zip" -o "$GO2RTC_TMP/amd64.zip" \
        && [ "$(shasum -a 256 "$GO2RTC_TMP/arm64.zip" | awk '{print $1}')" = "$GO2RTC_ARM64_SHA256" ] \
        && [ "$(shasum -a 256 "$GO2RTC_TMP/amd64.zip" | awk '{print $1}')" = "$GO2RTC_AMD64_SHA256" ]; then
        mkdir -p "$GO2RTC_TMP/arm64" "$GO2RTC_TMP/amd64" "$(dirname "$GO2RTC_CACHED")"
        ditto -x -k "$GO2RTC_TMP/arm64.zip" "$GO2RTC_TMP/arm64"
        ditto -x -k "$GO2RTC_TMP/amd64.zip" "$GO2RTC_TMP/amd64"
        lipo -create "$GO2RTC_TMP/arm64/go2rtc" "$GO2RTC_TMP/amd64/go2rtc" -output "$GO2RTC_CACHED"
        chmod 755 "$GO2RTC_CACHED"
        GO2RTC_ARCHS="$(lipo -archs "$GO2RTC_CACHED" 2>/dev/null || true)"
        echo "✅ 已合成为通用架构 go2rtc ($GO2RTC_ARCHS)"
    else
        echo "⚠️ 未能下载通用架构 go2rtc（运行时首次打开摄像机将按需自动补齐）"
    fi
    rm -rf "$GO2RTC_TMP"
fi
if [ -x "$GO2RTC_CACHED" ]; then
    GO2RTC_ARCHS="$(lipo -archs "$GO2RTC_CACHED" 2>/dev/null || true)"
    if printf '%s' "$GO2RTC_ARCHS" | grep -qw "arm64" && printf '%s' "$GO2RTC_ARCHS" | grep -qw "x86_64"; then
        mkdir -p "$APP_DIR/Contents/Resources/bin"
        cp "$GO2RTC_CACHED" "$APP_DIR/Contents/Resources/bin/go2rtc"
        chmod +x "$APP_DIR/Contents/Resources/bin/go2rtc"
    else
        echo "ℹ️ 本机缓存的 go2rtc 仅含单架构（${GO2RTC_ARCHS:-未知}），跳过打入通用安装包（本机运行仍可直接使用缓存或 Homebrew 路径）"
    fi
fi

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/MenuBarMijiaApp"
chmod +x "$APP_DIR/Contents/MacOS/MenuBarMijiaApp"
strip -S -x "$APP_DIR/Contents/MacOS/MenuBarMijiaApp"
SYMBOL_TABLE=""
for arch in "${TARGET_ARCHS[@]}"; do
    if ! arch_syms="$(nm -arch "$arch" -ap "$APP_DIR/Contents/MacOS/MenuBarMijiaApp")"; then
        echo "❌ 无法读取 MenuBarMijiaApp ($arch) 符号表，不能确认发布包是否泄露本机路径。" >&2
        exit 1
    fi
    SYMBOL_TABLE="${SYMBOL_TABLE}${arch_syms}"$'\n'
done
LEAKED_SYMBOLS="$(printf '%s\n' "$SYMBOL_TABLE" | grep "/Users/" || true)"
if [ -n "$LEAKED_SYMBOLS" ]; then
    echo "❌ MenuBarMijiaApp 符号表中仍残留本地编译路径 (/Users/)！"
    printf '%s\n' "$LEAKED_SYMBOLS" | head -n 5 >&2
    exit 1
fi
if grep -aq "/Users/" "$APP_DIR/Contents/MacOS/MenuBarMijiaApp"; then
    echo "❌ MenuBarMijiaApp 二进制中仍残留本地编译路径 (/Users/)！" >&2
    grep -aob "/Users/" "$APP_DIR/Contents/MacOS/MenuBarMijiaApp" | head -n 5 >&2
    exit 1
fi

# NSAllowsArbitraryLoads stays on on purpose: Home Assistant HLS camera streams, `.lan` hosts and
# user DDNS addresses are often plain http, and ATS exceptions cannot name hosts known only at
# runtime. Credentials are guarded in the app instead: the HA token and AI keys go only to https or
# LocalNetworkEndpoint addresses, and any other plain-http HA address needs per-address consent
# (HAPlaintextConsent, #276).
cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh-Hans</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh-Hans</string>
        <string>en</string>
    </array>
    <key>CFBundleDisplayName</key>
    <string>MenuBarHome</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleExecutable</key>
    <string>MenuBarMijiaApp</string>
    <key>CFBundleIdentifier</key>
    <string>com.jryang1997.MenuBarMijia</string>
    <!-- #57 External URL Scheme: menumijia://toggle?device=…, scene?name=…, power/brightness/… -->
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>com.jryang1997.MenuBarMijia.external</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>menumijia</string>
                <!-- #166: the same links under the product's current name -->
                <string>menubarhome</string>
            </array>
        </dict>
    </array>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MenuBarHome</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Not affiliated with Xiaomi. MenuBarHome is an independent open-source project, not an official Xiaomi or Mijia product. "Xiaomi", "Mijia", "Mi Home", and "米家" are trademarks of Xiaomi Corporation and its affiliates, used only to describe compatibility. No endorsement is implied. Copyright © 2026 jryang1997. MIT License.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>用于局域网自动发现并直连控制米家设备、实时摄像机、Home Assistant 及智能电视。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_home-assistant._tcp</string>
    </array>
    <key>NSMicrophoneUsageDescription</key>
    <string>用于通过语音指令直接控制米家智能家居设备。</string>
    <key>NSLocationUsageDescription</key>
    <string>用于读取当前 Wi-Fi 名称，以便按网络自动执行规则。</string>
    <key>NSLocationWhenInUseUsageDescription</key>
    <string>用于读取当前 Wi-Fi 名称，以便按网络自动执行规则。</string>
    <key>NSFocusStatusUsageDescription</key>
    <string>用于在专注模式切换时自动执行规则。</string>
    <key>NSCalendarsFullAccessUsageDescription</key>
    <string>用于在日历会议开始前自动执行规则，只读取事件开始时间，不修改日历。</string>
    <key>NSCalendarsUsageDescription</key>
    <string>用于在日历会议开始前自动执行规则，只读取事件开始时间，不修改日历。</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>用于将您的中文语音指令实时识别为智能家居控制动作。</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
PLIST

mkdir -p "$APP_DIR/Contents/Resources/zh-Hans.lproj"
cat > "$APP_DIR/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" <<'STRINGS_ZH'
"NSLocalNetworkUsageDescription" = "用于局域网自动发现并直连控制米家设备、实时摄像机、Home Assistant 及智能电视。";
"NSMicrophoneUsageDescription" = "用于通过语音指令直接控制米家智能家居设备。";
"NSLocationUsageDescription" = "用于读取当前 Wi-Fi 名称，以便按网络自动执行规则。";
"NSLocationWhenInUseUsageDescription" = "用于读取当前 Wi-Fi 名称，以便按网络自动执行规则。";
"NSFocusStatusUsageDescription" = "用于在专注模式切换时自动执行规则。";
"NSCalendarsFullAccessUsageDescription" = "用于在日历会议开始前自动执行规则，只读取事件开始时间，不修改日历。";
"NSCalendarsUsageDescription" = "用于在日历会议开始前自动执行规则，只读取事件开始时间，不修改日历。";
"NSSpeechRecognitionUsageDescription" = "用于将您的语音指令实时识别为智能家居控制动作。";
STRINGS_ZH

mkdir -p "$APP_DIR/Contents/Resources/en.lproj"
cat > "$APP_DIR/Contents/Resources/en.lproj/InfoPlist.strings" <<'STRINGS_EN'
"NSLocalNetworkUsageDescription" = "Used to discover and control Xiaomi Home devices, live cameras, Home Assistant, and smart TVs directly on your local network.";
"NSMicrophoneUsageDescription" = "Used to control your Xiaomi Home smart devices with voice commands.";
"NSLocationUsageDescription" = "Used to read the current Wi-Fi network name so rules can run by network.";
"NSLocationWhenInUseUsageDescription" = "Used to read the current Wi-Fi network name so rules can run by network.";
"NSFocusStatusUsageDescription" = "Used to run rules when Focus mode changes.";
"NSCalendarsFullAccessUsageDescription" = "Used to run rules before calendar meetings. Only event start times are read; calendar events are never modified.";
"NSCalendarsUsageDescription" = "Used to run rules before calendar meetings. Only event start times are read; calendar events are never modified.";
"NSSpeechRecognitionUsageDescription" = "Used to transcribe your voice commands into smart home actions in real time.";
STRINGS_EN

if [ -n "$MACOS_CERT_SHA1" ] && [ "$SIGN_IDENTITY" != "-" ]; then
    /usr/libexec/PlistBuddy -c "Delete :MijiaCodeSignCertSHA1" "$APP_DIR/Contents/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :MijiaCodeSignCertSHA1 string $MACOS_CERT_SHA1" "$APP_DIR/Contents/Info.plist"
    echo "🔏 已钉住代码签名证书 SHA-1：$MACOS_CERT_SHA1"
fi

if [ "$SIGN_IDENTITY" = "-" ]; then
    echo "⚠️ 未设置 MACOS_SIGNING_IDENTITY：使用 ad-hoc 签名，仅适合本机运行，应用内更新已禁用；发布包必须用固定证书签名。"
    if [ -f "$APP_DIR/Contents/Resources/bin/go2rtc" ]; then
        codesign --force --sign - "$APP_DIR/Contents/Resources/bin/go2rtc"
    fi
    codesign --force --sign - "$APP_DIR"
else
    # 正式签名：开启 Hardened Runtime（苹果公证的前提），并声明麦克风、日历与定位权限。
    # 只有 Apple 签发的证书才向苹果申请时间戳；自签名证书没有 Apple 信任链，申请会失败。
    CODESIGN_ARGS=(--force --options runtime)
    if security find-certificate -c "$SIGN_IDENTITY" -p 2>/dev/null \
        | openssl x509 -noout -issuer 2>/dev/null \
        | grep -q "Apple"; then
        CODESIGN_ARGS+=(--timestamp)
    fi
    if [ -f "$APP_DIR/Contents/Resources/bin/go2rtc" ]; then
        codesign "${CODESIGN_ARGS[@]}" --sign "$SIGN_IDENTITY" "$APP_DIR/Contents/Resources/bin/go2rtc"
    fi
    codesign "${CODESIGN_ARGS[@]}" \
        --entitlements "$ROOT/scripts/MenuBarMijia.entitlements" \
        --sign "$SIGN_IDENTITY" "$APP_DIR"
fi
echo "✅ 已打包完成：$APP_DIR"

if [ "$WAS_RUNNING" = "1" ] && [ "${SKIP_RESTART:-0}" != "1" ]; then
    open "$APP_DIR"
    echo "🔄 已自动重启 MenuBarHome.app"
fi
if [ "${SKIP_RESTART:-0}" = "1" ]; then
    echo "⏸️  SKIP_RESTART=1：未终止、未启动任何 MenuBarHome 进程"
fi
