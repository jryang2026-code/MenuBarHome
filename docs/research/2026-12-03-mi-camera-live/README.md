# 米家云端摄像机实时画面恢复调研

2026-12-03 · 基于 MenuBarHome 1.5.0 瘦身后的代码。本轮核对了历史实现、公开规格、上游源码和 v1.4.0 发行包。设备、固件、地区及解码器组合尚待真机验证。

## 结论

**先做账号授权、局域网传输、系统解码的单路静音实况。** 用现有米家连接取每次会话的凭据，原生实现 MISS + CS2，先验 UDP 发现后切 TCP 的路径。macOS 直接将压缩样本交给系统渲染，Windows 在实际 WebView2 中探测 WebCodecs 后解码。首批用小米 C200（`chuangmi.camera.046c04`）和小米智能摄像机 3 云台版（`chuangmi.camera.069a01`）做 HEVC 真机验证。两台都在 go2rtc 的 CS2/TCP 表中。条件具备时先发布 macOS，Windows 按同一批机型和解码实测开放。产品应把「米家账号可用」和「摄像机须在同一局域网」都说清楚。 [go2rtc v1.10.0 接入说明][go-readme] · [上游机型表][go-devices] · [拟议 ADR][adr]

**云 HLS 值得做一次独立的验证，结果决定是否加入远程实况。** 本轮抽查了 13 个型号的 MIoT 实例。部分型号有 HLS/RTSP 动作，另一些虽然有 Google Home/Alexa 服务，却只定义了 WebRTC 信令。返回 URL、媒体鉴权通过、持续解码及续期是四个不同的验收点。最近事件封面可以独立提供，画面标明事件时间。 [MIoT 实例清单][miot-index] · [下文抽查明细](#云端投屏动作与可播性)

**应用包保留一个可执行程序，双端共用协议夹具。** 当前 Go 实现用作协议参考。默认按 ADR-0006 分端实现，静态共享 Rust 库留作独立决策。历史 v1.4.0 DMG 内的通用架构 `go2rtc` 为 41,033,600 B（39.13 MiB）；Windows x64 MSI 内的 `go2rtc.exe` 和 `ffmpeg-silent.exe` 分别为 21,620,224 B 和 3,659,264 B（合计 24.11 MiB）。前者读 DMG 内文件大小，后者用 MSI 文件名和 CAB 文件表核对，均为未压缩组件体积。 [v1.4.0 发行包][old-release] · [ADR-0006][adr6]

## 可行性矩阵

| 链路 | 覆盖与可行性 | 延迟与分发代价 | 取舍与依据 |
| --- | --- | --- | --- |
| 原生 MISS + CS2/TCP、CS2/UDP | 上游覆盖 C200、C300/C400、C500 Pro、C700 等部分型号。按实际 vendor、固件和 LAN 连接验收 | 连续帧直送，省去分段、解复用与 JPEG 转码；首帧仍需取凭据、握手与等关键帧 | **主路径**。先 TCP 媒体，再按样本补 UDP 媒体。 [接入说明][go-readme] · [机型][go-devices] · [传输实现][cs2] |
| 原生 MISS/TUTK、旧版 TUTK | `mijia.camera.v1`、`chuangmi.camera.v2`、`isa.camera.df3` 等有限覆盖，同型号不同固件会分叉 | 局域网实况可行，需维护额外会话、旧鉴权和部分 DTLS 方言 | 有机型需求和授权样本后单独立项。 [机型][go-devices] · [TUTK 拨号][tutk] · [旧版实现][legacy] |
| TUTK 公网协商、CS2/MTP/Agora 公网媒体 | TUTK 有研究入口，CS2 上游正常路径走 LAN；MISS 厂商枚举也包括 MTP/Agora | 实际公网媒体、中继归属、延迟和数据范围待证 | 公网能力独立验证，结果才进入支持矩阵。 [TUTK 远端分支][tutk-remote] · [厂商映射][go-cloud] · [MISS vendor 分支][miss] |
| MIoT Google Home HLS | 部分型号声明动作；`hlc7` 有短时可播和后续 403 的历史报告，可播性随型号、地区和账号验证 | 有清单、分段和缓冲，预计通常落后于 LAN 直出，米家实测待补 | 小样本验证；通过时可用 macOS AVPlayer、Windows MSE。 [实例][miot-c200] · [al-one 实现][hass-stream] · [短时可播报告][hass-played] · [403 报告][hass-403] |
| MIoT Alexa RTSP / Google Home、Alexa WebRTC | 部分型号有 RTSP 地址字段，部分只定义 WebRTC 协商。公网媒体鉴权、TLS、SDP/ICE/TURN 仍需证据 | RTSP 需实现或引入客户端及 RTP 解包，WebRTC 需有效的设备协商；两者可低延迟，米家实测待补 | 各做独立可行性门槛。设备规格和音箱平台文档只能证明接口形状。 [Alexa RTSP][alexa] · [Google CameraStream][google] · [WebRTC 实例][miot-c500] |
| 官方 `ha_xiaomi_home` | 截至本轮的 v0.5.0 无 camera 实体平台 | 该集成只提供规格转换与控制等能力 | 当前无可复用的官方 HA 实况路径。 [最新发行版][ha-release] · [平台源码][ha-platforms] · [维护者说明][ha-comment] |
| 官方 Xiaomi Miloco / `libmiot_camera_lite` | macOS、Linux（arm64/x86_64）有原生库；Windows 文档走 WSL，Python DLL 加载分支也存在 | PPCS 同 LAN、需 UDP 入站；原生库约 5.7–8.2 MiB/架构，另有服务端与解码链；许可限 Miloco 用途 | 仅作官方实现参照，集成需单独取得小米授权及可维护的 SDK。 [库文件][miloco-libs] · [直播说明][miloco-live] · [许可证][miloco-license] · [Windows 安装][miloco-readme] |
| 可选下载 go2rtc | 依赖其已知 LAN 型号；可取 H.264/HEVC 压缩帧，旧 Windows MJPEG 路径仍需 FFmpeg | 减少初始下载体积，用户首次打开仍需下载组件，后续仍有进程和安全更新成本 | 可作内部对照。作为产品方案需单独接受维护和信任边界。 [历史 macOS 下载][old-bridge] · [历史 Windows 打包说明][old-win-build] |
| 云事件 JPEG / 抓拍 | 已有云事件列表及加密事件封面实现；通用即时 JPEG 端点待证 | 新鲜度由事件生成、上传与查询决定；静态图可用系统图片解码 | 可选降级为「最近事件」，优先单击加载。 [事件及封面源码][hass-events] |
| 已有 HA/NVR/设备公开 RTSP | 用户已有 HA 摄像机实体时可走现有链路。专门确认某台设备已暴露标准 RTSP 后才具备 RTSP 输入 | HA 侧由用户部署；直接 RTSP 仍有客户端、格式和端点验证工作 | 已有 HA 入口继续提供实况；设备直出 RTSP 是另一个来源范围。 [HA 摄像机实体接口][ha-camera] · [通用 RTSP 入口移除记录][pr601] · [当前平台矩阵][platform] |

## 旧实现与现存入口

1.5.0 分三次移除外设与事件功能、P2P 与进程桥、打包和 CI。现在 macOS 的 HA 路径为 `CameraHLSLoopbackRelay` → 系统播放器，并有 MJPEG/抓拍回退。Windows 的 HA 路径为 `ha_camera_proxy.rs` → 面板内 MJPEG/抓拍。米家卡保留电源（开关均需二次确认，排除在全关外）、夜视及移动侦测。双源同设备时，能看实况的 HA 卡仍须保有既有优先级。 [1.5.0 更新日志][changelog] · [瘦身定稿][slim] · [#601][pr601] · [#605][pr605] · [#608][pr608] · [ADR-0008][adr8] · [当前 macOS][mac-relay] · [当前 Windows][win-relay]

- 历史 macOS `MiCloudProvider.resolveCameraStream` 先按规格试 HLS 空入参和 `[1]`，再可选调用 MIoT `stop-stream` / `start-p2p-stream`，从设备清单或 `legacyDeviceList` 找 `localip`，向同账号同地区取 MISS 凭据。桥接把凭据序列化进本机 `xiaomi://` 注册源，以回环 UDP 中继对接摄像机；支持局域网电池机通过室内网关 DID/IP 和 `subdid` 选择子机。主画面取 `/api/stream.mp4`，拆 fMP4 的采样后送 `AVSampleBufferDisplayLayer`；还注册了 FFmpeg 转 MJPEG 的兼容源。 [旧 Provider][old-provider] · [旧云客户端][old-cloud] · [旧桥][old-bridge] · [旧播放器][old-player]
- 历史 Windows `cameraLive.ts` 负责云动作与实况生命周期，`camera.rs` 注册媒体源、维护 UDP 中继和 Windows Job Object。局部链路使用 HLS 地址，但 WebView2 的像素路径是经本地桥转 MJPEG，再读 `go2rtc_jpeg_frame` 的 JPEG 帧；远端 HLS 也走转接。旧版对单会话摄像机的快速重开曾用隐藏保活缓解。新版应测试释放协议与代次，不把保活当作开窗的前置条件。 [旧 Windows UI][old-win-ui] · [旧 Windows 桥][old-win] · [旧 Job Object][old-job] · [首帧历史记录][prior]

## 原生 P2P 可复用到哪一层

### MISS + CS2

1. **云信令。** 由现有 `MiSession` 所属账号和地区调用 HTTPS 的米家签名/RC4 请求。创建临时 X25519 密钥对；`POST /app/v2/device/miss_get_vendor` 送 `did`、十六进制 `app_pubkey` 和上游使用的 `support_vendors=TUTK_CS2_MTP`，读出 `vendor.vendor`、可选的 `vendor_params.p2p_id`、设备 `public_key` 及 `sign`。映射为 1 TUTK、3 Agora、4 CS2、6 MTP。主线应校验明确的 vendor 和所有字段，缺字段或未知值时给出可解释错误。MIoT 的 `start-p2p-stream` 在抽查中通常无媒体输出，是否需要先执行唤醒/开始动作应按型号测试。 [go2rtc 云接口][go-cloud] · [旧仓库请求][old-cloud] · [现有米家客户端][mi-client] · [MIoT C200][miot-c200]
2. **LAN 建链。** go2rtc 的 CS2 先向目标 IP 的 UDP 32108 发 LAN search，交换 punch/ready。CS2/TCP 仍经 UDP 发现，再向已协商的同一对端开 TCP。CS2/UDP 要处理 DRW 序号、确认、乱序、重传和队列上限；TCP 仍需拆帧、按通道持续读以及保活。原生实现应消费控制通道，避免历史桥靠代答 ACK 丢控制包以绕过队列溢出的问题。验证入站 UDP、本地网络授权、地址切换及 Wi-Fi 客户端隔离的结果。 [CS2 代码][cs2] · [旧桥控制通道注释][old-bridge] · [Apple 局域网隐私说明][apple-lan]
3. **MISS 鉴权与密文。** 连接上发送带临时公钥与云签名的 `0x100` 认证请求，等待成功响应，然后发加密的媒体开始命令（命令封装 `0x1001`、视频开始 `0x102`，停止 `0x103`）。go2rtc 用 NaCl `box.Precompute` 派生共享密钥（X25519 后经 HSalsa20），负载算法是无认证的 ChaCha20，线格式含 8 字节随机 nonce 前缀并按上游扩成 12 字节；认证 JSON 中的 `support_encrypt:0` 与随后负载加密同时存在。实现应以互通向量确认兼容，避免把 `CryptoKit.ChaChaPoly` 的 AEAD 封装套到旧线格式上。 [MISS 认证、启动、停止][miss] · [go2rtc 密码实现][go-crypto] · [NaCl box 算法][sodium-box]
4. **媒体出帧。** 从负载头提取编码、序列、标志、时间戳，解密后把 Annex B 的 NAL 组织为完整访问单元。保留关键帧、参数集和时间基准，重连等待可独立解码的关键帧，并按型号校正时间单位。MISS 实现识别 H.264/H.265、G.711、Opus 等编码；支持表中多数明示编码的 CS2 型号是 HEVC。画质档 1 常为 SD，档位改变未必改变编码。 [MISS 帧头与时间戳][miss] · [上游媒体解析][go-producer] · [画质和机型][go-devices]

### 老机、室内网关与公网

- **TUTK 需要单独的传输。** MISS/TUTK 用 `miss_get_vendor` 获得的 UID，再跑 MISS 鉴权；legacy 会走 `/app/device/devicepass`，带 DID、`toSignAppData`，取 UID 和密码或设备公钥与签名。不同固件的 TUTK 会话版本和旧鉴权不同；上游还包含私有 DTLS 密码套件 `0xCCAC`（ChaCha20-Poly1305）与 ENR 派生 PSK，代码也有型号特判。移植量和联调风险显著高于 CS2。 [云信令][go-cloud] · [TUTK 拨号][tutk] · [旧鉴权][legacy] · [DTLS 套件][tutk-dtls] · [PSK 派生][tutk-psk]
- **室内网关与公网中继是两条路径。** 电池机 `mxiang.camera.mwc11` 经同 LAN 的 `mxiang.camera.mwc10` 实测为 CS2/TCP、HEVC、PCMA，唤醒可能多等几秒。go2rtc 文档对米家路径仅承诺 LAN。底层 TUTK 有显式远端地址分支（端口 10001），按 UID 向服务器查询再转向返回的对端，尚无证据表明它提供当前米家账号可用的通用媒体中继。保留同 LAN 能力声明，公网中继需要可授权接口、目标归属和跨网真机证据。 [电池机说明][go-readme] · [电池机真机报告][battery] · [TUTK 远端分支][tutk-remote]
- **按证据选机型。** 首批两个 TCP 机型的 HEVC 有上游记录；第二批可以验证 `isa.camera.hlc6` 的 CS2/UDP，及 `xiaomi.camera.c01a01`、`chuangmi.camera.039a04` / `039c04`、`chuangmi.camera.061a03` 的实际传输与编解码。小米智能摄像机 3 Pro 云台版 `chuangmi.camera.061a01` 与 3 云台版 `069a01` 是不同设备，前者有失败报告。C302/CW302 的 `xiaomi.camera.c302n` 分别有「欧洲机遇到 MTP」和「固件 5.3.2_0016 的 LAN CS2/TCP 可播」报告；型号名与云端 CS2 枚举都不足以判定成功。 [机型与固件][go-devices] · [早期机型核对][ptz] · [3 Pro 失败报告][3pro] · [C302 MTP][mtp-case] · [C302 TCP][tcp-case]
- **许可。** go2rtc 主仓库采用 MIT；若移植实现细节，保留版权和许可声明，审查另行引入的依赖。参考其公开实现或使用库都需要复核版本和使用的代码范围。小米官方集成及 Miloco 的源码可供研究，二者许可均限定对应项目的个人非商业用途，条款明确未授权用于开发其他软件。 [go2rtc MIT][go-license] · [HA 集成许可][ha-license] · [Miloco 许可][miloco-license]

## 云端投屏动作与可播性

早期 #97 从 1,410 条 camera/cateye/video-doorbell 实例抽取 60 条，Google Home 和 Alexa 服务各命中 10 条（17%）。这是**服务声明**的旧样本比例。本轮从官方清单定向选了 13 个型号，对每个选择最高 `version`、同版本优先 `released` 的实例，取其中实际动作。10 个实例含至少一个投屏服务，8 个同时声明 HLS 与 RTSP 动作；该组刻意包含历史例子和 MVP 候选，用于验证差异。 [#97 抽样与规格][prior] · [官方实例清单][miot-index]

| 规格抽查（型号与实例版本） | 返回值与验证状态 |
| --- | --- |
| `chuangmi.camera.ipc019` v1、`isa.camera.hlc7` v2、`isa.camera.hlc6` v1 | HLS 和 RTSP 各有启动动作。Google HLS 在这三个实例中只返回 `stream-address`。Alexa RTSP 都收 `video-attribute`，对应 PIID 与输出随实例变化。2024 年用户报告 `hlc7` 的 Camera Control 真机画面可播数分钟，随后同实体读取返回 403。 [ipc019][miot-ipc] · [hlc7][miot-hlc7] · [hlc6][miot-hlc6] · [真机播放和 403][hass-played] |
| C200 `046c04` v2、C300 `c01a01` v2、C400 `039a04` v1 / `039c04` v1 | 同时声明 HLS 和 RTSP。四个 HLS 动作均只声明一个输入，引用 `video-attribute`；C200 和 `039a04` 还定义接收方、流 token、过期时间输出。当前账号可播性待测。 [C200][miot-c200] · [C300][miot-c300] · [C400 039a04][miot-c400a] · [C400 039c04][miot-c400c] |
| `lumi.camera.agl011` v1 | Google HLS 有四个音视频属性入参和地址/接收方/token/过期输出；Alexa RTSP 有五个入参并声明地址/截图/过期输出。另有 WebRTC 与 `take-snapshot`。 [实例][miot-lumi] |
| C500 Pro `061a03` v1、C302 `c302n` v1 | 两个投屏服务都只提供 WebRTC 相关拉流动作，C302 Alexa 还声明 `take-snapshot`，动作本身无输出。 [C500 Pro][miot-c500] · [C302][miot-c302] |
| C700 `81ac1` v5、3 Pro `061a01` v3、3 云台版 `069a01` v4 | 抽查实例有 `p2p-stream`，未见 Google Home 或 Alexa 投屏服务。 [C700][miot-c700] · [3 Pro][miot-3pro] · [3 云台版][miot-3] |

- **用实例定义调用。** 从账号设备返回的 `spec_type` 查实例，再按动作 `in` / `out` 的 PIID 解释数据。`get-stream-configuration` 和属性枚举可以缩小测试范围。al-one 选择 Google HLS 或 Alexa RTSP、以空数组或首个视频属性尝试，并解析 `out`。其提前 10 秒续期及缺省 4.5 分钟属于该客户端策略。历史报告确认过短时可播，仍需验证当前机型/账号的持续播放、RTSP 实际媒体及 token/receiver 字段的交互。 [参考客户端][hass-stream] · [维护者 403 说明][hass-403-owner] · [旧仓库尝试][old-provider]
- **分别测播放与时延。** 先用真实 CN 账号和一个跨区对照（条件允许时），在 C200/C300/C400 验证清单、init/segment/key 请求、实际 codec、续期和关闭，记录首帧、玻璃到玻璃延迟和 403/过期分布。HLS 的首帧和延迟受分段长度及播放器 live edge 缓冲影响，未知小米实际清单参数时只能给出「预计数秒或更久」的推断。RTSP 若拿到可用 URL 仍须测授权类型、网络可达性和 RTP 打包。WebRTC 要另证 SDP answer、媒体鉴权及 ICE/TURN 可用性。 [HLS 规范][hls] · [Alexa 协议][alexa] · [Google CameraStream][google] · [WebRTC MIoT 实例][miot-c500]
- **事件封面按需获取。** al-one 从 `business.smartcamera.api.io.mi.com` 的 `miot/camera/app/v1/alarm/playlist/limit` 或 `common/app/get/eventlist` 查事件，从 `processor.smartcamera.api.io.mi.com/miot/camera/app/v1/img` 按 file/store ID 取封面。实现以 `segmentIv` 与解码后的 `ssecurity` 交给 AES-CBC 解密链，下载 URL 还含 `yetAnotherServiceToken`。可在原生进程解密 JPEG，检查边界并校验确实能解码；按事件 ID 去重、内存保存、标注拍摄时间与「无事件」。需要自动刷新时仅前台、低频、失败退避；短录像 `common/app/m3u8` 属于另一能力。规格上的 `take-snapshot` 无输出以及从现有实况解一帧，都无法证明账号有一个通用即时抓拍 HTTP 服务。 [al-one 事件及密文读取][hass-events] · [C302 的快照动作][miot-c302]

补查官方方案时，Miloco 当前文档仍写明实时观看依赖同一 LAN。官方变更记录中的 2026-08-06 回滚已由 2026-09-11 修复并恢复 IP 直连。其 Python 使用 C ABI 初始化、启动和注册 raw 回调，部分流程接收设备 PIN；浏览器观看路径由后端编码 H.264 并用 WebSocket 发出。此证据说明小米有自己的实时媒体库；库的可再分发授权、Windows 原生交付和协议源码仍需向小米确认。 [Miloco 版本记录][miloco-readme] · [C ABI 加载代码][miloco-cam] · [实时播放链][miloco-live]

## 解码与渲染

| 平台 | 压缩视频路径 | 能力探测与降级 |
| --- | --- | --- |
| macOS 14+ | Annex B 拆 NAL，取 AVC 的 SPS/PPS、HEVC 的 VPS/SPS/PPS；经 CoreMedia 创建 `CMVideoFormatDescription`，把每个访问单元打包成长度前缀样本和带时间戳的 `CMSampleBuffer`。交给 `AVSampleBufferDisplayLayer.sampleBufferRenderer` 可直接显示，若需像素回调才单独用 `VTDecompressionSession` | `VTIsHardwareDecodeSupported` 可探测编码类型，具体 profile、分辨率及 Intel 与 Apple Silicon 都以出图为准。沿用历史样本构造及时间基准的经验，在格式变化、切镜与中断时 flush 并等待新关键帧。 [旧样本构造][old-player] · [CoreMedia HEVC][apple-hevc] · [显示层][apple-layer] · [硬解探测][apple-vt] · [项目最低版本][package] |
| Windows 11 + WebView2 | Rust 做会话、解密和组帧，通过限定到当前面板的有界二进制 IPC 发送访问单元；使用实际 profile 对应的 `avc1...` / `hvc1...` 或 `hev1...`。Annex B 模式按规范在关键访问单元带参数集。WebCodecs `VideoDecoder` 输出 `VideoFrame`，绘制并立即 close | 先在实际应用来源验证 `isSecureContext`、`isConfigSupported()`，再用样本确认解码/硬件路径。H.264 通常有 DXVA/D3D11，Edge 也可在运行时内部走软件解码；应用无需携带 FFmpeg。HEVC 受 WebView2 版本、GPU/profile、驱动及 Windows HEVC 扩展与许可影响，`hardwareAcceleration` 只是偏好。缺 HEVC 时只尝试经过实测的 H.264 码流，否则明确提示，保持其他设备操作可用。 [WebCodecs][webcodecs] · [AVC][web-avc] · [HEVC][web-hevc] · [Microsoft Edge 解码路径][edge-codecs] · [Tauri 二进制通道][tauri-channel] |
| Windows MSE 或原生 Media Foundation | MSE 适合已有 fMP4/HLS 的情况：append init/media segments，严格管理 `SourceBuffer` 与缓冲区。若对裸流用 MSE，需要自己做 fMP4 封装。原生 Media Foundation 是独立备选，可吃 HEVC Annex B，但需增加 Windows 媒体解码与呈现桥 | MSE 依赖同一运行时的编解码支持，先测 `MediaSource.isTypeSupported` 与实际出图。只有在实测显示原生 MFT 覆盖明显改善时才评估原生渲染、驱动兼容和部署代价。 [MSE ISO BMFF][mse] · [Microsoft HEVC MFT][mf-hevc] |

音频排在视频验证之后。G.711 A-law/μ-law 可用小型查表解成 PCM，macOS 交系统音频渲染，Windows 用 Web Audio 有界队列；保留采样率和单声道信息。AAC 有 AudioToolbox 和 WebCodecs 注册，须实测 AudioSpecificConfig 与 ADTS/裸帧，不能把旧 fMP4 转接出现的 AAC 当作所有相机的原始编码。Opus 可探测平台解码及 48 kHz 时间基准。配套 A/V 漂移、掉包、切换 flush，单独验耳听与同步；静音预览的开始请求应关闭音轨。 [MISS 媒体解析][go-producer] · [历史 macOS 音频样本][old-player] · [Apple AAC][apple-aac] · [Apple Opus][apple-opus] · [WebCodecs AAC][web-aac] · [WebCodecs Opus][web-opus] · [Web Audio][web-audio]

## 实现形态与 ADR

| 实现 | 对构建、维护和签名的影响 |
| --- | --- |
| **Swift + Rust/TS** | 默认沿 ADR-0006。共享协议/帧/错误黄金夹具。Swift 的帧解析、状态机和纯数据测试可进 `MijiaCore`，保留 `scripts/linux-check` 跑纯核心（其 CryptoKit shim 用 swift-crypto），Network、CoreMedia、AVFoundation 留应用侧。Windows 复用 Rust 的 Tokio 运行时、Tauri 通道和 TS 窗口；`windows-rust-test`、`windows-core` 分别测原生和 UI。现行签名跟随宿主应用和安装器。最大成本是在两端同时维护二进制协议和兼容矩阵。 [ADR-0003][adr3] · [ADR-0006][adr6] · [Linux 验证包][linux-package] · [Windows Cargo][win-cargo] · [CI][ci] |
| **共享 Rust 协议 crate** | 只共享 CS2/MISS、密文和访问单元层，账号模型、凭据和系统播放仍在宿主。Windows 普通 Cargo 依赖，macOS 将两架构 release `staticlib` 合并或制为 XCFramework，经窄 C ABI 接入；边界须定义 buffer 所有权、取消、线程与 panic 隔离。静态库进入宿主签名，macOS 增 Rust 工具链、素材重建、两架构链接、SBOM/许可核对与缓存维护。若链接进 `MijiaCore`，Linux shim 也要原生静态产物；优先留在应用侧，另跑 Linux Cargo 核心测试并以 macOS 集成测试覆盖 ABI。用 stripped universal 可执行文件和压缩包差值决定体积，不能用 XCFramework 的磁盘大小代替。 [ADR-0006 的 Rust 备选][adr6] · [Rust 链接类型][rust-link] · [Apple XCFramework][xcframework] · [现行 macOS 构建][build-mac] |
| **可选 go2rtc 下载** | 旧桥已有固定版本、哈希及暂存；新路线若采用，需要版本/架构/哈希/大小有独立可信的签名清单，原子落盘前后验证，不接受 PATH 上任意同名程序。macOS 验发布者签名、Team ID 和 notarization，Windows 核验 Authenticode 发布者；离线、回滚、防 TOCTOU、退出回收、SBOM/许可和组件 CVE 更新都要纳入发版。单靠随资产同源下载的 SHA-256 文件不足以独立建立信任。把 Windows 像素路径换成系统解码时可以只下载 go2rtc，旧 JPEG 路径的 LGPL FFmpeg 仍属额外依赖。 [旧下载/验哈希][old-bridge] · [旧 Windows 组件][old-win-build] · [ADR-0005][adr5] · [Apple notarization][apple-notary] · [Windows WinVerifyTrust][win-trust] |

[拟议 ADR][adr] 记录阶段发布与媒体边界，维持 ADR-0002 的账号和 HomeProvider 归属、ADR-0006 的双实现、ADR-0015 的零遥测及 ADR-0021 的局域网优先方向。视频 P2P 是独立协议，miIO UDP 54321 的设备 token 和回退规则不能直接复用。ADR-0024 已随 1.5.0 退役；若后续考虑组件下载或共享 Rust，应另行明确相应的执行与构建边界，限定对 ADR-0006 的影响。 [ADR-0002][adr2] · [ADR-0006][adr6] · [ADR-0015][adr15] · [ADR-0021][adr21] · [ADR-0024][adr24]

## 安全与隐私

- **账号与会话绑定。** 复用扫码和现有 Keychain/Windows 凭据存储；媒体会话绑定账号、地区、设备、选定窗口与代次。临时私钥、共享密钥、签名、流 token 和媒体 URL 在会话内存中保留最短期限；Rust 可对独占缓冲做 zeroize，Swift 要避免 `String`/COW 多份副本。日志、崩溃摘要、测试夹具、子进程参数、落盘配置、剪贴板和 WebView URL 只使用脱敏标识。关闭、锁屏、会话失效、退出账号、网络变化和换镜时撤销旧任务及缓冲，迟到回调按代次丢弃。 [macOS 凭据库][vault] · [Windows 凭据][win-vault] · [既有无持久化诊断][adr15] · [HA 代次交接][handoff]
- **出站与回环分别约束。** 云控制面 HTTPS 仅到会话选定地区的米家服务；事件/媒体 CDN 需先证实主机与角色再给白名单。DNS 校验所有 A/AAAA，并将核准结果钉到实际连接，TLS 保留原 SNI/主机校验，禁止任意跳转、跨 origin 凭据及代理回落。Windows 可复用 `EndpointAddressPolicy` 分类并仿照 `ha_camera_proxy` 的 `resolve_to_addrs`；对 P2P 须额外约束为设备的可信 LAN 地址与协商端口。macOS `HAPlaintextConsent` 和 HLS relay 是同源和 DNS 复验参考，`URLSession` 前置复验本身没有把结果钉到后续 socket。对 P2P 优先连验证后的字面量，限制入站来源与接口，拒绝 loopback、保留/元数据地址和意外公网。直送帧时不用 HTTP 监听；确需 HTTP 时仅 `127.0.0.1:0`，采用按代次 128 位随机路径 token、最小路由、禁缓存、限制体积与并发。 [Windows 端点策略][endpoint] · [Windows HA 回环][win-relay] · [macOS 地址校验][mac-endpoint] · [macOS HA 回环][mac-relay]
- **播放和写入是两个权限点。** 用户主动开画面才建连接；锁屏直接停止并清空画面和音频，解锁由用户重新打开。沿用当前安防设备控制确认。若 MIoT 唤醒、开始或停止需要写动作，按规格审查副作用和归属，退出时只处理自己打开的会话，验证与米家 App 并发及单连接额度。非认证的 CS2 密文仍需严格限制包长、帧长、队列，来源过滤和成功的设备鉴权也不能替代媒体解析边界。 [屏幕活动监听][mac-activity] · [Windows 原生系统事件][win-activity] · [1.5.0 安防契约][changelog] · [MISS 密码实现][go-crypto]
- **共享屏幕与本地优先。** macOS 沿用 `ScreenSharingPrivacy`，对当前系统的整屏、单窗、ScreenCaptureKit 实测；Apple 把 `NSWindow.SharingType.none` 标为 legacy，窗口属性只能作尽力防护。Windows 目前无该选项，`SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)` 只对宿主顶层窗口设置，内嵌模态可能连带整个主面板，Microsoft 也明确它不是安全防复制机制。提供主动隐藏/停止，捕获适配需单独验证支持范围。媒体在 LAN 和本机内存处理；账号取凭据和独立启用的云事件是小米侧网络访问，诊断不上报、无自动事件留存。 [当前 macOS 设置与 Windows 差异][platform] · [macOS 实现][mac-privacy] · [Apple sharingType.none][apple-sharing] · [Windows 窗口捕获策略][win-affinity] · [ADR-0015][adr15]

## 分阶段计划与验收

下表为工程量估算，包含实现和测试源码，不计二进制样本。体积为发布构建预算，需用同一基准提交和相同配置的 stripped 二进制、macOS 通用包、Windows MSI/NSIS 分别比对。单 PR 按约 800 行拆分；阶段中的高风险编号对应仓库交付规则。 [仓库门禁][agents] · [CI][ci]

| 阶段 | 交付与启用门槛 | 代码、依赖及体积 | 风险与 PR |
| --- | --- | --- | --- |
| 0 · 验证 | 两台候选先做 CS2/TCP + HEVC；取得授权的原始帧及固件/地区记录。macOS Intel、Apple Silicon 及 Windows 真机 WebView2 各出首帧、连续播放、释放后重开；用 C200/C300 抽测云 HLS 但独立记结果。 | 约 300–600 行临时探针/夹具生成与回放；不进入发行包。系统 SDK，密码库做选型和向量对比。 | 使用测试账号与自有测试设备。若将云取凭据、端点或写动作合入，分别为风险 1/2。 |
| 1 · macOS MVP | 上述两台中通过完整验收的型号，CN 同 LAN、单主镜头、静音。显式实况入口；设备切换、锁屏和退出账号立即清空旧画面。 | 约 1,400–2,200 行，拆为协议/夹具、会话接入、样本渲染/生命周期。依赖系统网络/媒体，密码学评估小型静态 primitives（候选 libsodium），增量目标 ≤2 MiB 通用未压缩可执行文件。 | 风险 1，若使用云启停则风险 2，若引入构建新产物则风险 5。共享 capability、黄金语料及发版文档同时审查。 |
| 2 · Windows MVP | 同一批机型与同一授权/清理契约。HEVC 在实际 WebView2 出图才开启；H.264 仅在样本和真机获证后开放对应机型/档位。 | 约 1,200–2,000 行，分原生协议/会话、二进制 IPC 与 WebCodecs。复用 Tokio/Tauri，候选 RustCrypto 原语或经同一向量验证的小型库；发布 x64 二进制增量目标 ≤1 MiB。 | 风险 1/2，原生 IPC/跨端契约和打包触及时走风险 5。核对纯前端失败、驱动缺失、睡眠恢复和托盘循环。 |
| 3 · 按证据扩展 | 加 CS2/UDP 后验证 `hlc6`、C300/C400/C500 Pro；再按授权样本评估电池网关、音频、云 HLS 或事件 JPEG，每项独立启用。TUTK 单独立项与验收。 | CS2/UDP 双端约 800–1,400 行；单项追加功能约 300–900 行；TUTK 双端约 2,000–3,500 行起，需单独估 DTLS 及固件变体。优先复用系统解码及前期密码依赖，CS2 扩展体积暂按每平台 ≤0.5 MiB；DTLS 依赖确定后再算。 | 新域名、重定向、凭据和 UDP 进入风险 1；唤醒/写动作风险 2；若更改双源去重或共享契约进入风险 3/5。按功能拆 PR。 |

无真机时可以先覆盖协议、渲染和生命周期，但保留真机发布门槛。

1. **协议回放。** 双端共享合成的云响应、不同 vendor 和错误、NaCl/ChaCha20 向量、CS2 TCP 短读和拆帧、UDP 丢包/重复/乱序/序号回绕、重连、控制通道积压、非法长度与 nonce 截断。使用可控的本机模拟 peer、虚拟时钟和有界随机输入；无认证密文的任意修改未必可检测，重点验证解析与资源边界。Swift 纯测试走 `linux-core`，Rust 原生测试走 `windows-rust-test`。
2. **媒体回放。** 用生成的 H.264/HEVC 样本验证 Annex B、参数集变化、IDR/CRA、缺关键帧、时间戳回跳、坏帧、过大的访问单元与长时间队列。检查首帧、连续帧、系统解码实际出图、关闭后二进制 buffers/解码器释放。可用离线测试工具制作样本，最终包依旧使用系统渲染。
3. **边界回放。** 测 DNS 结果变化、跨源跳转、错误 token、端口复用、设备换 IP、账号 A/B 同时存在、退出期间迟到响应和锁屏时禁止帧出图。mock 用户快速开/关/重开、断网、休眠和换镜；核对当前 HA 实况、摄像机电源双确认和双源优先级的回归。
4. **发布验收。** 每个承诺型号记录固件、地区、transport、视频 profile、系统/GPU/WebView2 和 HEVC 扩展状态。建议对照 go2rtc 测同场景，目标为同 LAN 首帧 p95 ≤5 秒、稳定期玻璃到玻璃 p95 ≤1.5 秒、连续 30 分钟无卡首帧或缓冲增长、关闭/锁屏后本机捕获与音频立即停止。至少测试 Wi-Fi 抖动、快速重开、与米家 App 并发，以及 Windows 无 HEVC 扩展的失败提示。真实抓包只在授权环境本机使用，入库仅放脱敏的合成帧/协议向量及可公开的样本来源。数值是首轮验收目标，实测后复核。 [现行检查入口][agents] · [CI 测试矩阵][ci]

[adr]: ../../adr/0027-mi-camera-live-in-process.md
[adr2]: ../../adr/0002-xiaomi-cloud-direct-backend.md
[adr3]: ../../adr/0003-core-builds-on-linux.md
[adr5]: ../../adr/0005-update-signing-trust-chain.md
[adr6]: ../../adr/0006-dual-platform-implementation.md
[adr8]: ../../adr/0008-dual-source-device-deduplication.md
[adr15]: ../../adr/0015-local-first-privacy-and-diagnostics.md
[adr21]: ../../adr/0021-lan-first-hybrid-miio.md
[adr24]: ../../adr/0024-out-of-process-adapter-protocol.md
[agents]: ../../../AGENTS.md
[slim]: ../2026-11-29-slim-down/02-final-plan.md
[prior]: ../issue-97-camera-support.md
[ptz]: ../camera-ptz-compatibility.md
[platform]: ../../platform-matrix.zh-CN.md
[changelog]: ../../../CHANGELOG.md
[package]: ../../../Package.swift
[linux-package]: ../../../scripts/linux-check/Package.swift
[build-mac]: ../../../scripts/build_app.sh
[ci]: ../../../.github/workflows/ci.yml
[mac-relay]: ../../../Sources/MenuBarMijiaApp/CameraHLSLoopbackRelay.swift
[mac-activity]: ../../../Sources/MenuBarMijiaApp/SystemActivityMonitor.swift
[mac-privacy]: ../../../Sources/MenuBarMijiaApp/MacOSPrivacyAndHUD.swift
[mac-endpoint]: ../../../Sources/MijiaCore/HAPlaintextConsent.swift
[mi-client]: ../../../Sources/MijiaCore/MiCloud/MiCloudClient.swift
[vault]: ../../../Sources/MijiaCore/CredentialVault.swift
[handoff]: ../../../Sources/MijiaCore/CameraLiveHandoff.swift
[win-relay]: ../../../windows/src-tauri/src/ha_camera_proxy.rs
[win-cargo]: ../../../windows/src-tauri/Cargo.toml
[win-vault]: ../../../windows/src-tauri/src/credentials.rs
[win-activity]: ../../../windows/src-tauri/src/system_events.rs
[endpoint]: ../../../windows/src-tauri/src/network.rs
[pr601]: https://github.com/jryang2026-code/MenuBarHome/pull/601
[pr605]: https://github.com/jryang2026-code/MenuBarHome/pull/605
[pr608]: https://github.com/jryang2026-code/MenuBarHome/pull/608
[old-release]: https://github.com/jryang2026-code/MenuBarHome/releases/tag/v1.4.0
[old-cloud]: https://github.com/jryang2026-code/MenuBarHome/blob/2fa24274ea8b44ed031ef09592aef5b946eaea1a/Sources/MijiaCore/MiCloud/MiCloudClient.swift#L674-L702
[old-provider]: https://github.com/jryang2026-code/MenuBarHome/blob/2fa24274ea8b44ed031ef09592aef5b946eaea1a/Sources/MijiaCore/MiCloud/MiCloudProvider.swift#L2777
[old-bridge]: https://github.com/jryang2026-code/MenuBarHome/blob/2fa24274ea8b44ed031ef09592aef5b946eaea1a/Sources/MijiaCore/MiCloud/XiaomiCameraBridge.swift
[old-player]: https://github.com/jryang2026-code/MenuBarHome/blob/2fa24274ea8b44ed031ef09592aef5b946eaea1a/Sources/MenuBarMijiaApp/CameraLiveVideoPlayer.swift
[old-win-ui]: https://github.com/jryang2026-code/MenuBarHome/blob/2fa24274ea8b44ed031ef09592aef5b946eaea1a/windows/src/ui/cameraLive.ts
[old-win]: https://github.com/jryang2026-code/MenuBarHome/blob/2fa24274ea8b44ed031ef09592aef5b946eaea1a/windows/src-tauri/src/camera.rs
[old-job]: https://github.com/jryang2026-code/MenuBarHome/blob/2fa24274ea8b44ed031ef09592aef5b946eaea1a/windows/src-tauri/src/job_object.rs
[old-win-build]: https://github.com/jryang2026-code/MenuBarHome/blob/v1.4.0/windows/src-tauri/camera-bin/README.md
[go-readme]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/internal/xiaomi/README.md
[go-devices]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/internal/xiaomi/DEVICES.md
[go-license]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/LICENSE
[go-cloud]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/internal/xiaomi/xiaomi.go#L93-L219
[go-crypto]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/xiaomi/crypto/crypto.go
[go-producer]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/xiaomi/miss/producer.go
[cs2]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/xiaomi/miss/cs2/conn.go
[miss]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/xiaomi/miss/client.go
[legacy]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/xiaomi/legacy/client.go
[tutk]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/tutk/conn.go#L12-L54
[tutk-remote]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/tutk/session0.go#L10-L56
[tutk-dtls]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/tutk/dtls/cipher.go
[tutk-psk]: https://github.com/AlexxIT/go2rtc/blob/v1.10.0/pkg/tutk/dtls/auth.go
[battery]: https://github.com/AlexxIT/go2rtc/issues/2459
[3pro]: https://github.com/AlexxIT/go2rtc/issues/1982#issuecomment-4105673034
[mtp-case]: https://github.com/AlexxIT/go2rtc/issues/1982#issuecomment-5777406160
[tcp-case]: https://github.com/AlexxIT/go2rtc/issues/1982#issuecomment-7245140644
[sodium-box]: https://doc.libsodium.org/public-key_cryptography/authenticated_encryption#algorithm-details
[ha-release]: https://github.com/XiaoMi/ha_xiaomi_home/releases/tag/v0.5.0
[ha-platforms]: https://github.com/XiaoMi/ha_xiaomi_home/tree/v0.5.0/custom_components/xiaomi_home
[ha-comment]: https://github.com/XiaoMi/ha_xiaomi_home/issues/40#issuecomment-2547523405
[ha-license]: https://github.com/XiaoMi/ha_xiaomi_home/blob/v0.5.0/LICENSE.md
[ha-camera]: https://developers.home-assistant.io/docs/core/entity/camera/
[miloco-libs]: https://github.com/XiaoMi/xiaomi-miloco/tree/b772b5bc22c12bb33d0548d24d1a3b57b25419f4/backend/miot/src/miot/libs
[miloco-live]: https://github.com/XiaoMi/xiaomi-miloco/blob/b772b5bc22c12bb33d0548d24d1a3b57b25419f4/knowledge/03-features/live-camera-view.md
[miloco-license]: https://github.com/XiaoMi/xiaomi-miloco/blob/b772b5bc22c12bb33d0548d24d1a3b57b25419f4/LICENSE.md
[miloco-cam]: https://github.com/XiaoMi/xiaomi-miloco/blob/b772b5bc22c12bb33d0548d24d1a3b57b25419f4/backend/miot/src/miot/camera.py
[miloco-readme]: https://github.com/XiaoMi/xiaomi-miloco/blob/b772b5bc22c12bb33d0548d24d1a3b57b25419f4/README.zh.md
[hass-stream]: https://github.com/al-one/hass-xiaomi-miot/blob/8ac4df7005aefb6a92ae5f66f53fa56e2e548c16/custom_components/xiaomi_miot/camera.py#L367-L539
[hass-events]: https://github.com/al-one/hass-xiaomi-miot/blob/8ac4df7005aefb6a92ae5f66f53fa56e2e548c16/custom_components/xiaomi_miot/camera.py#L180-L274
[hass-played]: https://github.com/al-one/hass-xiaomi-miot/issues/1744
[hass-403]: https://github.com/al-one/hass-xiaomi-miot/issues/928
[hass-403-owner]: https://github.com/al-one/hass-xiaomi-miot/issues/928#issuecomment-1350384076
[miot-index]: https://miot-spec.org/miot-spec-v2/instances?status=all
[miot-ipc]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:chuangmi-ipc019:1
[miot-hlc7]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:isa-hlc7:2
[miot-hlc6]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:isa-hlc6:1
[miot-c200]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:chuangmi-046c04:2
[miot-c300]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:xiaomi-c01a01:2
[miot-c400a]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:chuangmi-039a04:1
[miot-c400c]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:chuangmi-039c04:1:0000D02E
[miot-lumi]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:lumi-agl011:1
[miot-c500]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:chuangmi-061a03:1
[miot-c302]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:xiaomi-c302n:1:0000D070
[miot-c700]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:chuangmi-81ac1:5
[miot-3pro]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:chuangmi-061a01:3
[miot-3]: https://miot-spec.org/miot-spec-v2/instance?type=urn:miot-spec-v2:device:camera:0000A01C:chuangmi-069a01:4
[hls]: https://www.rfc-editor.org/rfc/rfc8216#section-6.3.3
[alexa]: https://developer.amazon.com/docs/alexaplus/device-apis/alexa-camerastreamcontroller
[google]: https://developers.home.google.com/cloud-to-cloud/traits/camerastream
[apple-lan]: https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy
[apple-hevc]: https://developer.apple.com/documentation/coremedia/cmvideoformatdescriptioncreatefromhevcparametersets(allocator:parametersetcount:parametersetpointers:parametersetsizes:nalunitheaderlength:extensions:formatdescriptionout:)
[apple-layer]: https://developer.apple.com/documentation/avfoundation/avsamplebufferdisplaylayer
[apple-vt]: https://developer.apple.com/documentation/videotoolbox/vtishardwaredecodesupported(_:)
[apple-aac]: https://developer.apple.com/documentation/coreaudiotypes/kaudioformatmpeg4aac
[apple-opus]: https://developer.apple.com/documentation/coreaudiotypes/kaudioformatopus
[apple-sharing]: https://developer.apple.com/documentation/appkit/nswindow/sharingtype-swift.enum/none
[apple-notary]: https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution
[webcodecs]: https://www.w3.org/TR/webcodecs/
[web-avc]: https://www.w3.org/TR/webcodecs-avc-codec-registration/
[web-hevc]: https://www.w3.org/TR/webcodecs-hevc-codec-registration/
[web-aac]: https://www.w3.org/TR/webcodecs-aac-codec-registration/
[web-opus]: https://www.w3.org/TR/webcodecs-opus-codec-registration/
[web-audio]: https://www.w3.org/TR/webaudio/
[mse]: https://www.w3.org/TR/mse-byte-stream-format-isobmff/
[edge-codecs]: https://learn.microsoft.com/en-us/troubleshoot/microsoft-edge/development/video-playback-issues
[mf-hevc]: https://learn.microsoft.com/en-us/windows/win32/medfound/h-265---hevc-video-decoder
[tauri-channel]: https://github.com/tauri-apps/tauri/blob/dev/crates/tauri/src/ipc/channel.rs
[win-trust]: https://learn.microsoft.com/en-us/windows/win32/api/wintrust/nf-wintrust-winverifytrust
[win-affinity]: https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setwindowdisplayaffinity
[rust-link]: https://doc.rust-lang.org/reference/linkage.html
[xcframework]: https://developer.apple.com/documentation/xcode/creating-a-multi-platform-binary-framework-bundle
