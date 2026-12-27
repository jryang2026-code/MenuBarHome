#!/usr/bin/env bash
set -euo pipefail

code=false
macos=false
windows=false
core=false
scripts=false
website=false
macos_build=false
release_tests=false
windows_native=false
nas=false
docs=false
saw=0

mark_all() {
    code=true
    macos=true
    windows=true
    core=true
    scripts=true
    website=true
    macos_build=true
    windows_native=true
    nas=true
    docs=true
}

# Intel Release tests recompile everything for ~30 min, so only inputs of the shipped build ask for them.
mark_all_with_release_tests() {
    mark_all
    release_tests=true
}

while IFS= read -r path || [ -n "$path" ]; do
    [ -n "$path" ] || continue
    saw=1
    case "$path" in
        website/*)
            code=true
            website=true
            ;;
        docs/*.json)
            code=true
            docs=true
            ;;
        *.md|docs/*)
            docs=true
            ;;
        LICENSE|.github/ISSUE_TEMPLATE/*|.cursor/*|.claude/*|.agents/*)
            ;;
        .gitignore|.github/dependabot.yml)
            ;;
        .github/workflows/ci.yml)
            mark_all
            ;;
        packaging/homebrew/*|.github/workflows/homebrew-tap.yml|.github/workflows/post-merge.yml|.github/workflows/rerun-lost-machines.yml|.github/workflows/release.yml|.github/workflows/finalize.yml|.github/workflows/deploy-website.yml|.github/workflows/windows-real-smoke.yml)
            code=true
            scripts=true
            ;;
        nas/*)
            code=true
            nas=true
            ;;
        windows/src-tauri/*)
            code=true
            windows=true
            windows_native=true
            ;;
        windows/scripts/build-installer.ps1|windows/build-win.bat)
            code=true
            windows=true
            windows_native=true
            scripts=true
            ;;
        windows/scripts/*)
            code=true
            windows=true
            scripts=true
            ;;
        windows/package.json|windows/package-lock.json|windows/vite.config.*|windows/tsconfig*.json|windows/index.html)
            code=true
            windows=true
            windows_native=true
            ;;
        windows/*)
            code=true
            windows=true
            ;;
        Package.swift|Package.resolved)
            code=true
            macos=true
            core=true
            macos_build=true
            release_tests=true
            ;;
        Sources/MijiaCore/*)
            code=true
            macos=true
            core=true
            ;;
        Sources/MenuBarMijiaApp/*)
            code=true
            macos=true
            ;;
        Shared/*|Tests/Fixtures/*)
            code=true
            macos=true
            windows=true
            core=true
            ;;
        Tests/MijiaCoreTests/*|Tests/PreferencesTestSupport/*|Tests/StateTestSupport/*|Tests/KeychainTestSupport/*|Tests/KeychainTestGuard/*)
            code=true
            macos=true
            core=true
            ;;
        Tests/MenuBarMijiaAppTests/*)
            code=true
            macos=true
            ;;
        Resources/*)
            code=true
            macos=true
            macos_build=true
            ;;
        scripts/linux-check/*)
            code=true
            core=true
            scripts=true
            ;;
        scripts/record_snapshots.sh|scripts/ci_swift_test.sh|scripts/ci_restore_mtimes.sh)
            code=true
            macos=true
            scripts=true
            ;;
        scripts/build_app.sh|scripts/release.sh|scripts/ci_release_tests_pass.sh)
            code=true
            scripts=true
            macos=true
            macos_build=true
            release_tests=true
            ;;
        scripts/generate_app_icon.swift|scripts/sign_update.swift|scripts/update_manifest.py)
            code=true
            scripts=true
            macos=true
            macos_build=true
            ;;
        scripts/*)
            code=true
            scripts=true
            ;;
        *)
            mark_all_with_release_tests
            ;;
    esac
done

if [ "$saw" -eq 0 ]; then
    mark_all_with_release_tests
fi

printf 'code=%s\nmacos=%s\nwindows=%s\ncore=%s\nscripts=%s\nwebsite=%s\nmacos_build=%s\nrelease_tests=%s\nwindows_native=%s\nnas=%s\ndocs=%s\n' \
    "$code" "$macos" "$windows" "$core" "$scripts" "$website" "$macos_build" "$release_tests" "$windows_native" "$nas" "$docs"
