# Linux Cloud Agents (Antigravity Cloud & Cursor Cloud)

Cloud sessions run on Linux: `scripts/build_app.sh`, `scripts/install_local_app.sh`, and root `swift test` require macOS SDK, and Windows Tauri native tests/builds (`cargo test`, `npx tauri build`) run on Windows CI.

- **Automatic bootstrap**: `.agents/environment.json` runs `bash .agents/cloud-setup.sh` on VM start (configures `~/.bashrc` PATH, user-space Swift 6.1.3, `actionlint`, `windows/node_modules`, and `scripts/linux-check/Shims` timestamp pinning).
- **Linux verification**: `bash scripts/check.sh --skip-snapshots` runs secret/lint checks, `scripts/linux-check/run.sh` (`MijiaCoreTests`, matching CI `linux-core`), and Windows frontend tests + `tsc && vite build`.
- **Windows UI preview**: `npm run dev --prefix windows` serves the tray UI at port `1420` (`strictPort`); choose "Preview the demo" / 「先看演示预览」 for offline testing (Mi Cloud QR login and HA require real endpoints).
- **Ubuntu / GCC-14 quirk**: If a Linux container ships GCC 14 without C++ headers, install `libstdc++-14-dev` so `swift-crypto` can find `cstdio` (Debian 12 images with GCC 12 already include `libstdc++-12-dev`).
