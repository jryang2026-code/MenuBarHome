# Windows Home Assistant 摄像机回环代理参考

适用：MenuBarHome Windows 客户端（Tauri v2 + WebView2）Home Assistant 摄像机实时画面与纯 Rust 本地回环代理实现（无外部辅助进程依赖）。

## 1. 架构与安全边界

- **纯 Rust 本地回环代理（`windows/src-tauri/src/ha_camera_proxy.rs`）**：
  - 仅绑定 `127.0.0.1:0`（随机端口），对外暴露两个固定路由：`/<32-hex-token>/stream`（代理 HA `/api/camera_proxy_stream/<entity>` MJPEG 流）与 `/<32-hex-token>/snapshot`（代理 HA `/api/camera_proxy/<entity>` 抓拍）。
  - 128 位路径令牌由 `ring::rand::SystemRandom` 生成，每次启动会话轮换，校验走 `ring::constant_time::verify_slices_are_equal`。
  - 仅允许已授权的 HA `origin`（`allowed_origins_snapshot()`），路径强制同源且落在 `/api/camera_proxy/` 或 `/api/camera_proxy_stream/` 下（拒绝路径穿越、反斜杠、控制字符与非法实体名）。
  - 复用 `EndpointAddressPolicy` 与 `reqwest::ClientBuilder::resolve_to_addrs` 做 DNS 钉扎与防重绑定，禁止跟随重定向（`Policy::none()`，上游 `3xx` 统一返回 `502`），并在 `EndpointAddressPolicy::check_loopback_port()` 中拦截对自身回环代理端口的回访。
  - `Authorization: Bearer` 仅在 Rust 服务端注入上游请求头，绝不进入 WebView URL；上游 `Content-Type` 经图片 / `multipart/x-mixed-replace` 白名单校验，抓拍响应体受 `MAX_SNAPSHOT_BYTES`（16 MiB）上限保护。
  - 宿主在调用 `start_ha_camera_proxy` 前分配单调递增 `generation` 并随 `stop_ha_camera_proxy` 透传（Rust 侧维护 `highest_generation` / `cancelled_through` / `shutdown_epoch`），防止乱序 IPC 或延迟停止误关新会话；模态框关闭、隐藏、切设备、禁用摄像机品类、切换 HA 连接或退出应用时立即调用 `stop_ha_camera_proxy` / `shutdown_ha_camera_proxy`，通过 `CancellationToken` + `JoinSet` drop 立即中止所有上下游流。
- **WebView CSP**：`windows/src-tauri/tauri.conf.json` 的 `img-src` 已允许 `http://127.0.0.1:*`，前端直接通过 `<img id="cc-camera-live-img">` 播放 MJPEG 并在 `error` 时回退到同会话的 `/snapshot`。
- **米家摄像机降级（1.5.0）**：米家云端摄像机不再提供实时画面（`supportsLiveView = false`），卡片主点击切换电源（开 / 关均需二次确认，不参与全关），抽屉保留夜视与移动侦测控制。

## 2. 本地与 CI 验证

- 前端类型检查与单测：`bash scripts/shared_windows_deps.sh run npm --prefix windows run build && bash scripts/shared_windows_deps.sh run npm --prefix windows test`
- 单文件提速测试：`node windows/scripts/test-file.mjs tests/cameraLive.test.ts`
- Windows 原生 Rust 单测：宿主机或 CI `windows-rust-test` 运行 `cargo test --locked --manifest-path windows/src-tauri/Cargo.toml`（覆盖路径校验、地址策略/DNS 重绑定拒绝、Bearer 注入、错误令牌 403、重定向/HTML 拒绝、令牌轮换与停止回收）。
- Windows 本地打包：`windows/build-win.bat`（MSVC 工具链），无需任何外部二进制准备脚本。
