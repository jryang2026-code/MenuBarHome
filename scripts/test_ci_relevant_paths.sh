#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

ALL_KEYS=(code macos windows core scripts website macos_build release_tests windows_native nas docs)
failures=0

expect_true_keys() {
    local label="$1"
    local input="$2"
    shift 2
    local expected_true=" $* "
    local output key want line
    output="$(printf '%b' "$input" | bash scripts/ci_relevant_paths.sh)"
    for key in "${ALL_KEYS[@]}"; do
        want=false
        case "$expected_true" in
            *" $key "*) want=true ;;
        esac
        line="${key}=${want}"
        if ! printf '%s\n' "$output" | grep -Fxq "$line"; then
            printf 'FAIL %s (expected %s)\n' "$label" "$line"
            printf '%s\n' "$output" | sed 's/^/    /'
            failures=$((failures + 1))
            return
        fi
    done
    printf 'PASS %s\n' "$label"
}

expect_true_keys "README, Markdown and documentation assets run docs lint only" \
    "README.md\nREADME.zh-CN.md\nCODING_STANDARDS.md\ndocs/agents/issue-tracker.md\ndocs/assets/readme-v3/keyboard-search.gif\n" \
    docs

expect_true_keys "machine-readable documentation still runs lint checks" \
    "docs/capabilities.json\n" \
    code docs

expect_true_keys "README cannot mask a source change" \
    "README.md\nSources/MijiaCore/HomeStore.swift\n" \
    code macos core docs

expect_true_keys "non-Markdown repo metadata skips CI jobs" \
    "LICENSE\n.cursor/rules/local.mdc\n"

expect_true_keys "Windows frontend source sets code and windows only" \
    "windows/src/ui/onboardingGuide.ts\n" \
    code windows

expect_true_keys "Windows test-only edit still sets code and windows (triggers tsc --noEmit + npm test)" \
    "windows/tests/heatersOffQuickAction.test.ts\n" \
    code windows

expect_true_keys "website source sets code and website only" \
    "website/src/components/hero/HeroSection.tsx\nwebsite/vite.config.ts\n" \
    code website

expect_true_keys "empty input falls back to full CI" \
    "" \
    "${ALL_KEYS[@]}"

expect_true_keys "record_snapshots script runs the macOS snapshot job and script tests" \
    "scripts/record_snapshots.sh\n" \
    code macos scripts

expect_true_keys "Tests/* changes do not trigger macos_build" \
    "Tests/MijiaCoreTests/HomeStoreTests.swift\nTests/MenuBarMijiaAppTests/SnapshotTests.swift\n" \
    code macos core

expect_true_keys "release and finalize workflow edits run lint and script tests only" \
    ".github/workflows/release.yml\n.github/workflows/post-merge.yml\n.github/workflows/finalize.yml\n" \
    code scripts

expect_true_keys "Shared JSON documents run lint, macOS, Windows, and Linux core" \
    "Shared/deviceLabels.json\nShared/deviceProfiles.json\nShared/fallbackSpecs.json\n" \
    code macos windows core

expect_true_keys "a version bump runs full CI with Intel Release tests before the tag" \
    "VERSION\n" \
    "${ALL_KEYS[@]}"

expect_true_keys "build inputs run Intel Release tests" \
    "Package.swift\nscripts/build_app.sh\n" \
    code macos core scripts macos_build release_tests

expect_true_keys "ci.yml edits run every job but not the Intel Release tests" \
    ".github/workflows/ci.yml\n" \
    code macos windows core scripts website macos_build windows_native nas docs

expect_true_keys "icon and update-signing scripts build the app without Intel Release tests" \
    "Resources/AppIcon/AppIcon.icns\nscripts/sign_update.swift\nscripts/update_manifest.py\n" \
    code macos scripts macos_build

expect_true_keys "smoke and website workflow edits run lint and script tests only" \
    ".github/workflows/windows-real-smoke.yml\n.github/workflows/deploy-website.yml\n" \
    code scripts

# An unlisted workflow counts as an unknown path and adds the 28-minute Intel Release tests to its PR.
for path in .github/workflows/*.yml; do
    if printf '%s\n' "$path" | bash scripts/ci_relevant_paths.sh | grep -qx 'release_tests=true'; then
        printf 'FAIL %s is not listed in ci_relevant_paths.sh\n' "$path"
        failures=$((failures + 1))
    fi
done

expect_true_keys "dependabot and ignore rules skip CI jobs" \
    ".github/dependabot.yml\n.gitignore\n"

expect_true_keys "unknown path falls back to full CI" \
    "unknown.bin\n" \
    "${ALL_KEYS[@]}"

if [ "$failures" -ne 0 ]; then
    printf '❌ %d 项 ci_relevant_paths 自测失败\n' "$failures" >&2
    exit 1
fi
printf '✅ ci_relevant_paths 自测通过\n'
