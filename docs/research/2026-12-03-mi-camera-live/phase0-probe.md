# 米家摄像机实况 · 阶段 0 探针（macOS）

2026-12-03 · 仅供维护者用自己的账号和摄像机跑一次，回答「进程内 MISS + CS2 实况能否在这台机上工作，不能的话卡在哪一步」。依据 [调研](README.md) 与 [ADR-0027](../../adr/0027-mi-camera-live-in-process.md)。

## 开启

- **Debug 构建**：`swift run MenuBarMijiaApp` 等 Debug 产物里菜单直接可见。
- **本机安装的 Release 包**（`bash scripts/install_local_app.sh`）：先执行下面一行，再退出并重新打开 MenuBarHome。
  ```bash
  defaults write com.jryang1997.MenuBarMijia MiCameraProbe -bool YES
  ```
- 用完关闭：`defaults delete com.jryang1997.MenuBarMijia MiCameraProbe`。
- 入口：**右键菜单栏图标 › Mi Camera Probe (developer)…**。不开启时 Release 包里没有这个菜单项。
- 前提：设置里已扫码登录米家账号；Mac 与摄像机在同一局域网。探针不新增登录，也不写入钥匙串。

可选开关（默认关）：

- `defaults write com.jryang1997.MenuBarMijia MiCameraProbeDumpFrames -bool YES`：另存解密后的 Annex B 视频（每台上限 32 MiB）到诊断目录，文件名 `mi-camera-<时间>-<DID 末 4 位>.annexb`。**含真实画面，勿外传、勿放进仓库。**

## 运行

1. 窗口打开即执行第 1 步，列出账号下的摄像机。
2. 在 Camera 里选一台，点 **Probe selected**；两台都测就点 **Probe all in turn**。
3. 每台约 15–30 秒。中途可点 **Cancel**；取消后同样会发停止命令并关闭连接。
4. 首次连接局域网时 macOS 可能弹出「本地网络」授权，请点允许，然后重跑。

## 报告位置

- 窗口下方是报告全文，可选中复制，或点 **Copy report**。
- 同时保存在 `~/Library/Application Support/MenuBarMijia/Diagnostics/mi-camera-probe-<时间>.txt`，窗口底部会显示完整路径。
- 报告不含 token、ssecurity、密钥、sign 和 p2p_id；DID 只留末 4 位，IP 只留 /24（如 `192.168.31.x`），不含摄像机名称。

## 各步失败的含义

每行形如 `[ok|FAIL] 阶段 (耗时): 详情`，在第一次失败处停止，最后一行 `cleanup:` 是收尾结果。

| 阶段 | 失败详情 | 含义 / 下一步 |
| --- | --- | --- |
| 1 list cameras | 登录过期、HTTP 错误或 0 台 | 先在设置里重新扫码。共享家庭里的摄像机不在本列表中。 |
| 2 miss_get_vendor | `no available vendor support` | 云端没给 MISS vendor，型号多半只走旧版 TUTK（上游会退回 legacy devicepass，本探针不跟进）。 |
| 2 miss_get_vendor | `vendor=tutk/mtp/agora, not CS2` | 有效结论：这台不是 CS2，阶段 0 到此为止。 |
| 3 CS2 LAN | `no localip` / `not a private RFC 1918` | 云端没有局域网地址，或地址不是私网，探针拒绝连接。 |
| 3 CS2 LAN | `sendto: No route to host … Local Network permission` | 多半是本地网络权限被拒：系统设置 › 隐私与安全性 › 本地网络，打开 MenuBarHome 后重跑。也可能不在同一网段。 |
| 3 CS2 LAN | `timeout after 5.0s`（没有 `after search→punch`） | UDP 32108 无回应：不在同一局域网、路由器开了 AP/客户端隔离，或权限弹窗还没点。 |
| 3 CS2 LAN | `after search→punch: … CS2/UDP` | 摄像机只给 UDP 媒体；阶段 0 只验 TCP，记下即可。 |
| 3 CS2 LAN | `after … ready(tcp): connect …` | 发现成功但 TCP 被拒或超时。 |
| 4 MISS auth | `MISS auth rejected: result=… code=…` | 云签名不被设备接受，回贴 code。 |
| 4 video start | `timeout after 10.0s` | 已鉴权但没有出帧；正是上游「3 Pro 无图」报告的症状，请注明固件。 |
| 5 stream stats | `no video frames` / `undecodable=` 很大 | 有包但解不出；密钥或帧格式不符。 |
| 5 first rendered frame | 解码器或参数集报错 | 收到码流但系统渲染失败，回贴 `video=`、`size=`。 |
| cleanup | 出现 `OPEN` 或 `RUNNING` | 资源未释放，属于探针缺陷，请一并贴回。 |

## 要贴回的内容

- 报告全文（每台摄像机一段）。
- Mac 型号（Intel / Apple Silicon）、macOS 版本，以及 Wi-Fi 还是有线。
- 米家 App 里看到的摄像机固件版本，以及当时米家 App 是否在看同一台摄像机的实况。
- 若开了原始帧另存，**不要**贴文件，只说明文件是否非空、能否用播放器打开。

## 探针做什么、不做什么

- 第 2 步每次生成一次性 X25519 密钥，经现有签名客户端调用 `/app/v2/device/miss_get_vendor`。
- 第 3 步 LAN 搜索 → punch → ready 后对同一对端开 TCP，持续读取控制通道并按上游回 pong，不伪造 ACK。
- 第 4 步发 `0x100` 鉴权，再发加密的视频开始（`chuangmi.camera.061a01` 画质 2，带音频以便记下音频编码）。
- 第 5 步采集约 10 秒的编码、分辨率、帧率、关键帧间隔和音频编码，并把画面送进窗口里的 `AVSampleBufferDisplayLayer`。
- 无论成功、失败或取消，都会发停止 `0x103` 和 CS2 close、关闭套接字并释放解码器。
- 不调用 MIoT `start-p2p-stream` 等任何设备写动作；不使用 go2rtc/FFmpeg，不起子进程。
