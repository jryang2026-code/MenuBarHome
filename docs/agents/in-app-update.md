# In-App Update Invariants

Operational invariants for `Sources/MijiaCore/Update*.swift`, `Sources/MenuBarMijiaApp/UpdateSection.swift`, and `Tests/MijiaCoreTests/Update*.swift`. Trust-chain rationale: [ADR-0005](../adr/0005-update-signing-trust-chain.md); key rotation: [`docs/security/update-signing-key-rotation.md`](../security/update-signing-key-rotation.md).

## Never-Reorder Staging Chain (`AppUpdater.stageUpdate`)

1. Download `MenuBarHome-<version>-<arch>.dmg` (`arm64` or `x86_64` paired with `MenuBarHome-<version>-macos.update.json`, or universal `MenuBarHome-<version>.dmg` as fallback) into a `com.jryang1997.MenuBarMijia.update-*` staging directory.
2. Fetch the matching signed manifest (`MenuBarHome-<version>-macos.update.json` for single-arch DMGs, `MenuBarHome-<version>.update.json` for universal fallback) and its detached `.ed25519.sig` from the same release.
3. Run `UpdateManifest.accept` (pinned Ed25519 key, `key_id` exact match, release version match, newer than installed, `>= min_from`, `targetArchitecture` matching `arch_packages.macos_arm64` / `macos_x86_64` for single-arch DMGs, streamed SHA-256 + byte length via `SHA256Digest.hashFile` / `hashFileWithSize` — never load multi-MB DMGs into a single `Data`).
4. Only then unpack (DMG attach with backoff, or `ditto` for ZIP), verify `CFBundleIdentifier` + `CFBundleShortVersionString`, verify Mach-O `cputype` supports native `MacArchitecture.current` via `MachOArchInspector` (upgrading Rosetta 2 installs to native `arm64`), and run `codesign --verify --strict --deep -R=<requirement>` pinned to running app's `MijiaCodeSignCertSHA1`.
5. Only after all checks pass is `VerifiedStagedApp` constructed (the sole token accepted by `installStagedUpdateAndRelaunch`). Steps 3 and 4 fail closed (missing/malformed `MijiaCodeSignCertSHA1` degrades to `identifier "…" and never`).

## Recovery, Cancellation, Watchdog & Swap Guarantees

- **No blind retry (`UpdateFailureClassifier`)**: UI and `startUpdateInstallation` branch strictly on `recovery`: `retryInstall` (network/disk/truncated checksum/unpack/swap), `recheck` (stale metadata), `manualDownload` (signature/codesign/bundle-id/`min_from`/target-location — never offer retry for non-retryable failures).
- **Cancellation**: `cancelUpdateInstallation` must be ignored while `.installing` (detached swap script already owns staging); all other phases cancel, delete staging, and return to `.available`.
- **Relaunch watchdog**: `HomeStore.updateRelaunchWatchdogInterval` (default 30 s > script's 15 s wait; set `nil` in tests) defers while `.swap.pid` is alive so it never deletes staging under a slow swap; once swap exits with current app still alive, transition to retryable `.failed`.
- **Swap script (`UpdateSystemDriver.swapScript`)**: keeps old bundle as backup, moves staged bundle into place, and on failure restores backup **and reopens the original app** (kept as constant string so `UpdateCheckerTests` pins these guarantees statically).

## Scheduling & Staged Rollout

- Background checks use `NSBackgroundActivityScheduler` (6 h interval, 1 h tolerance, `.utility`, honoring `shouldDefer`) + 0–30 min launch jitter; manual "check now" bypasses scheduler and rollout gating.
- Primary `MenuBarHome-<version>.update.json` keeps its exact 4-key v1 schema (`version`, `min_from`, `key_id`, `files`) so shipped `<= v1.5.0` macOS/Windows clients keep verifying universal packages without `.malformed` errors; single-arch macOS DMGs are signed in companion `MenuBarHome-<version>-macos.update.json` under the same offline Ed25519 key.
- Optional `rollout_percentage` (0–100, release JSON field or HTML comment `<!-- rollout_percentage: N -->`, default 100) stays outside `.update.json` for backward compatibility; automatic checks bucket by `SHA256("menubarhome-update-rollout-v1:<version>:<installId>")[0..<8] % 100 < rollout_percentage` using a random local install ID never sent over the network (pinned in `Tests/Fixtures/update_rollout_golden.json`).

## Verification

- `swift test --filter "UpdateCheckerTests|UpdateManifestTests|UpdateProgressAndRecoveryTests|UpdateRolloutAndSchedulerTests"`
- Read-only release verify: `swift scripts/sign_update.swift --verify <manifest> <sig>`.
