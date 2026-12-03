# ADR-0027：米家摄像机进程内实况与分阶段支持

日期：2026-12-03　状态：Proposed

## 背景

1.5.0 移除了米家 P2P 的 go2rtc/FFmpeg 组件、守护进程和打包链。只连接米家账号的用户由此失去实况。上游 MISS/CS2 给出了同局域网的互通证据，公开规格还声明了部分投屏动作。Windows HEVC 依赖实际 WebView2 和系统能力。 [1.5.0 更新日志](../../CHANGELOG.md) · [调研](../research/2026-12-03-mi-camera-live/README.md)

## 拟议决定

1. **继续使用现有米家账号连接。** 由 `HomeProvider` 所属账号和地区取会话凭据，媒体走已验证的摄像机 LAN 地址。首批验证 MISS + CS2/TCP、单镜头、静音。范围按型号、固件、地区、vendor、实际解码器结果启用。云 HLS、云事件和公网传输各自验证后再决策。 [ADR-0002](0002-xiaomi-cloud-direct-backend.md) · [ADR-0021](0021-lan-first-hybrid-miio.md) · [调研的机型和阶段](../research/2026-12-03-mi-camera-live/README.md#分阶段计划与验收)
2. **双端各自实现、共用夹具。** macOS 使用 Swift 和系统压缩样本渲染，Windows 使用 Rust 协议与受限二进制 IPC，再由 WebView2 解码。纯 Swift 核心继续在 Linux 测。允许先发布通过真机验证的 macOS 阶段，Windows 发布前在实际宿主验证出图。每次交付更新 README 和平台矩阵。共享 Rust 静态库如有必要另开 ADR，明确对 ADR-0006 的变更范围、FFI 和 CI。 [ADR-0003](0003-core-builds-on-linux.md) · [ADR-0006](0006-dual-platform-implementation.md)
3. **会话只活在前台。** 用户主动打开后启动，会话关闭、账号切换、锁屏或断网时立即停止并擦除本地画面与缓冲。媒体凭据留在会话内存，诊断使用脱敏状态；系统渲染直接接收样本。如需回环接口，仅在 `127.0.0.1` 暴露随机端口和按会话授权的最小路由。保留摄像机控制的既有确认与双源优先级。 [ADR-0008](0008-dual-source-device-deduplication.md) · [ADR-0015](0015-local-first-privacy-and-diagnostics.md) · [调研的安全边界](../research/2026-12-03-mi-camera-live/README.md#安全与隐私)
4. **随应用交付协议和播放。** 系统 SDK 负责解码，同一应用进程处理网络与媒体，不设置下载媒体组件的前置条件。若将来考虑下载执行组件，先单独审查签名、安装和运行边界。 [ADR-0005](0005-update-signing-trust-chain.md) · [ADR-0024](0024-out-of-process-adapter-protocol.md)

## 接受条件

- 有对应设备授权的真机记录，证明会话可建立、连续出图、释放后重开，记录两类 Mac 架构和实际 Windows 解码环境。
- 双端协议向量、帧回放及锁屏/撤销/端点测试通过，HA 实况与安防写入门禁回归通过。
- 核对比包大小和源码依赖。凭据、网络、启停动作及构建变更按 [仓库交付规则](../../AGENTS.md) 分 PR 审查。
