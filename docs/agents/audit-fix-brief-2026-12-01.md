# 2026-12-01 审计修复说明

审计基线是 `0d0334981bbba151f7e84e9e83f1c812d83d424b`。行号以这个提交为准。本文分支从其后的 `76ef2570ec085d94789504a793ab2c44d8ab8557` 切出，那个提交只改了 CI 并行，没有改下面引用的控制、去重和凭据代码。`main` 若再前进，以符号名为准，重新打开文件核对。

这是给实现代理的任务说明。每个编号是一个可领取的包。不要顺手重构，不要改编号以外的行为。

## 每个包都要带上的约束

- 从新的 `origin/main` 开工。之后用 `git merge origin/main` 跟进，禁止 rebase，禁止强推。
- 下面的不变式是规格。规格和当前代码冲突时，以代码核对后再改，并在 PR 里写明冲突。
- 测试在前台跑完再结束。不要在构建或测试还在后台时结束。
- 一组修完就提交并推送。
- 开 PR 或更新 PR 之前跑 `bash scripts/check.sh --changed`。改了 macOS 界面就跑完整的 `bash scripts/check.sh`。
- 用 `bash scripts/pr-ready.sh --wait --max-codex-rounds 2 <pr>` 等检查。它打印 `base: behind main ... overlapping files` 时，先 `git merge origin/main` 再推，然后再等。Codex 两轮之后，只修能够到达的安全、丢数据或崩溃问题。
- 高风险包必须走 PR，检查全绿后再合。高风险面见仓库 `AGENTS.md`。登录与钥匙串、真实控制写入、跨源去重、跨端契约属于这几类。
- 单 PR 的代码改动控制在约 800 行以内。测试夹具不计。
- 不要改 `CHANGELOG.md`。
- 最后一行写成 `PR <完整 URL>, head <SHA>, checks <状态>`。

## 不要并行改的文件

同一文件只交给一个代理。

| 文件 | 包 |
| --- | --- |
| `Sources/MijiaCore/DeviceDeduplicator.swift` | MBH-01，然后 MBH-06 |
| `windows/src/core/dualSourceProvider.ts` | MBH-01，然后 MBH-06，然后 MBH-07 |
| `Sources/MenuBarMijiaApp/CameraLivePanelController.swift` | MBH-11，然后 MBH-14 |
| `Sources/MijiaCore/HAPlaintextConsent.swift` | MBH-11。MBH-10 不要改这个文件 |
| `windows/src-tauri/src/network.rs` | 只做 MBH-10 的 NAT64。不要改回环策略 |
| `windows/src/core/assistant/intent.ts` | MBH-04，然后 MBH-16 |

其余包的文件不重叠，可以并行。

## 明确不做

- 不要把 Windows 对显式 `127.0.0.1` 的放行改成 macOS 的拒绝。macOS 用拒绝来挡把 Home Assistant 指到本机的请求。Windows 摄像机代理绑定 `127.0.0.1`。两端策略不同，这次不收成一边。
- 不要改更新验签、Windows 摄像机代理的地址钉扎、CI、安装器钩子、官网下载链接。这几处抽查后没有达到修复门槛。
- 不要为了对齐去改黄金语料里已经声明的合法差异。要改语料时，在 PR 里引用本文件的编号，并说明语料锁的是旧的错误行为。

---

## MBH-01 跨家庭兜底配对

严重级别 P0。必须走 PR。类别是跨源去重。

### 不变式

选中一个米家家庭之后，房间名、型号和种类都相同，并不能把另一个家庭的 Home Assistant 设备配成同一张卡。

硬件标识仍然可以配对。DID 或 MAC 相同的两台候选，即使用户正在看另一个米家家庭，仍然是同一台物理设备。

只配置了一个米家家庭，或者用户没有选中具体家庭时，现有的「同房间、同型号、同种类、两边都唯一」兜底保持不变。这是 ADR-0008 的二级规则。

配对成功后，卡片 id 和路由源 id 指向同一对设备。不能把卡片留在旧的 Home Assistant 设备上，把开关发给当前家庭的另一台 did。

### 现在为什么会错

`MiCloudProvider.scopedDevicesAndRooms` 只把选中家庭的米家设备送进快照。Home Assistant 快照不过滤。

兜底键在 `DeviceDeduplicator.fallbackKey`，形状是 `fallback-model:<房间>|<型号>|<种类>`，以及同样形状的 `fallback-name`。键里没有家庭 id。

`pairByFallbackGroups` 在两边各只剩一台时配对。用户从家庭 A 切到家庭 B 后，家庭 B 的客厅灯会和家庭 A 里 Home Assistant 的客厅灯配对。两边都在线且能力分接近时，控制打到原来的灯。当前家庭的灯从面板消失。

Windows 的 `modelFallbackKey` 和 `nameFallbackKey` 使用同一形状。

### 改哪里

- `Sources/MijiaCore/DeviceDeduplicator.swift` 的 `fallbackKey`、`pairByFallbackGroups`。
- `Sources/MijiaCore/MiCloud/MiCloudProvider.swift` 的 `scopedDevicesAndRooms`。这里只在去重器需要家庭 id 时，把选中家庭传到合并输入。不要在这里丢掉 Home Assistant 整份快照。
- `windows/src/core/dualSourceProvider.ts` 的 `modelFallbackKey`、`nameFallbackKey`，以及对应的配对函数。

### 建议的判定

给兜底配对增加家庭范围，不要放宽硬件配对。

米家候选带有家庭 id。Home Assistant 候选没有米家家庭 id 时，不能把「当前选中的米家家庭」盖到所有 Home Assistant 设备上。那样会把这个 bug 重新做出来。

账号里有两个或更多米家家庭，并且选中了其中一个时，Home Assistant 候选只有在自己携带的家庭成员关系等于这个选中家庭时，才参加房间型号兜底。成员关系来自这台 Home Assistant 设备自己的记录，不能从「当前选中了哪个家庭」推出来。没有这份成员关系时，它不参加兜底，继续作为自己的卡片出现。DID 或 MAC 相同的硬件配对不需要这份成员关系。

账号里只有一个米家家庭时，不要启用这条例外。没有选中具体家庭时，也不要启用。

### 测试

在 `Tests/MijiaCoreTests/DualSourceMergeTests.swift` 增加用例。

1. 两个米家家庭，房间名、型号、种类相同。Home Assistant 只有家庭 A 的那台，没有共享 DID 或 MAC，也没有可核对的家庭成员关系。选中家庭 A 或家庭 B，合并结果都是两张卡。对米家那张卡的控制不会发到 Home Assistant 那台。
2. 同一组两个家庭。Home Assistant 候选自己携带家庭 A 的成员关系，这份关系不从当前选项推出来。选中家庭 A 时，房间型号兜底把两边配成一张卡。选中家庭 B 时，仍然是两张卡。
3. 两台设备 DID 相同，房间名不同，选中的是另一个家庭。硬件配对仍然成功。
4. 只有一个家庭，同房间同型号两边各一台，Home Assistant 没有家庭成员关系。兜底仍然配对。

Windows 用同一组输入做对应测试。找现有的双源合并测试文件加用例，不要另起一套键格式。

### 不要改

不要改 `preferredCandidate` 的胜出顺序。那是 MBH-06。

---

## MBH-02 锁屏之后的批量写入

严重级别 P1。必须走 PR。类别是设备控制写入。

### 不变式

屏幕锁定之后，还没发出的控制不再发出。已经发出的那一条不在这里回滚。

`turnAllOff` 在入口已经拒绝锁屏。入口之后锁屏生效时，`runBatchCommands` 停止后续命令。

`executeDeviceCommand` 进入时屏幕已经锁着，则这条命令不发。`channelWriteAllowed` 不能因为进入时已经锁着就放行。

### 现在为什么会错

`HomeStore.turnAllOff` 只在入口调用 `rejectControlWhileLocked`。

`runBatchCommands` 的循环只检查 `controlContextID` 和 `batch.isStopped`。下一盏灯的 `setLightPower` 不经过第二次锁屏检查。第一盏还在等响应时锁屏，第二盏仍会关掉。

`executeDeviceCommand` 对米家 `setSwitch` 把进入时的 `isControlBlockedByScreenLock` 记进 `wasLocked`。`channelWriteAllowed` 的条件是 `wasLocked || !isControlBlockedByScreenLock`。进入时已经锁着，`wasLocked` 为真，条件通过。

撤销循环在每次发送前会停掉剩余命令。全关循环没有这步。

### 改哪里

- `Sources/MijiaCore/HomeStore+Undo.swift` 的 `runBatchCommands`。
- `Sources/MijiaCore/HomeStore+ControlWrite.swift` 的 `channelWriteAllowed`。

### 做法

在 `runBatchCommands` 每次调用 `executeDeviceCommand` 之前检查锁屏。已锁定就停止这个 batch，后续设备不再发送。不要把已经关掉的第一盏灯自动打开。

`channelWriteAllowed` 改为当前上下文仍有效，且当前没有锁屏。删除「进入时已经锁着所以允许」这条。

### 测试

扩展 `Tests/MijiaCoreTests/ManualControlSafetyTests.swift` 或 `TurnAllOffTests.swift`。

1. 两盏灯的全关。第一盏发送开始后锁屏。第二盏的命令不出现在已执行列表里。
2. 进入 `executeDeviceCommand` 时屏幕已锁。米家 `setSwitch` 不执行。
3. 锁屏前已经开始、并且锁屏检查发生在发送前的撤销，行为与现在的测试一致。

---

## MBH-03 房间别名不再用子串

严重级别 P1。必须走 PR。它决定真实设备会不会被打开。

### 不变式

没有一间房间的归一化名称正好是「主卧」或别名表里的完整房间名时，「打开主卧灯」没有目标。

房间名正好是「卧室」时，「主卧」的别名可以命中这间「卧室」。房间名是「小卧室」时不能命中。

先走现有的精确房间名匹配。精确匹配成功时，不要再走别名。

### 现在为什么会错

`LocalIntentParser.deviceIds(inRoom:)` 在精确匹配失败后读取 `roomAliases`。「主卧」的别名含有「卧室」。匹配用的是 `room.contains(alias)`。「小卧室」包含「卧室」。

英文表 `master bedroom` 的别名同样含有「卧室」，走同一个函数。

单台灯不会弹出差异预览，计划会直接执行。

### 改哪里

`Sources/MijiaCore/LocalIntentParser.swift` 的 `roomAliases`、英文房间别名，以及 `deviceIds(inRoom:)` 第 712 行附近的 `contains`。

### 做法

别名比较使用归一化后的整间房间名相等。不要用包含。

「主卧」可以等于别名表中的「主卧」和「卧室」。不能等于「小卧室」或「次卧」，除非那间房间的归一化名本身就在别名表里。

### 测试

找 `LocalIntentParser` 的现有测试加三条。

1. 只有「小卧室」。语句「打开主卧灯」。结果没有目标。
2. 有「主卧」。语句命中「主卧」，不命中「小卧室」。
3. 只有「卧室」。语句「打开主卧灯」命中「卧室」。

英文 `master bedroom` 用同一规则加一条。

---

## MBH-04 空调开关与两端命令一致

严重级别 P1。必须走 PR。类别是跨端契约。以 macOS 为规格。

### 不变式

打开一台当前模式是 `off` 的空调时，恢复模式是可用模式里第一个不是 `off` 的模式。没有这样的模式时用 `heat`。当前模式不是 `off` 时，保持当前模式。

关闭空调时调用 Home Assistant 的 `climate.turn_off`。不要调用 `climate.set_hvac_mode` 且把 `hvac_mode` 设为 `off`。

可用模式是 `heat`、`cool`、`off` 时，macOS 打开成 `heat`。Windows 现在打开成 `cool`。Windows 改成 macOS 的规则。

### 改哪里

- 规格在 `Sources/MijiaCore/HomeStore+Controls.swift` 的 `.climatePower` 分支，以及 `Sources/MijiaCore/HomeProvider.swift` 的 `mapCommandToService` 里 `.setClimatePower`。
- 改 `windows/src/core/assistant/intent.ts` 的 `commandsForIntent`。气候设备现在写死 `resumeMode: "cool"`。
- 改 `windows/src/core/homeAssistant.ts` 里把关闭写成 `set_hvac_mode` 的分支。

### 测试

Windows 在 `windows/tests/core.test.ts` 附近加用例。打开模式为 `off`、可用模式为 `heat`、`cool`、`off` 的空调，命令的恢复模式是 `heat`。关闭命令对应的服务是 `climate.turn_off`。

如果黄金语料或现有 Windows 测试锁的是 `cool` 和 `set_hvac_mode: off`，更新那些断言，并在 PR 里写明这是在对齐 macOS。

不要改 macOS 的 `fallbackMode == "off" ? "cool"` 那一行，除非新测试证明 macOS 在「没有可用非 off 模式」时的回落和上面的不变式冲突。冲突时停下来写在 PR 里。

---

## MBH-05 全关成员与 macOS 一致

严重级别 P1。必须走 PR。类别是跨端契约。以 macOS 的 `allOffChange` 为规格。

### 不变式

全关不包含电视、音箱、冰箱、传感器、窗帘、摄像机、通用设备。macOS 在 `HomeStore+Undo.swift` 的 `allOffChange` 里对这些种类返回空。

全关不包含已经离线、只是界面仍显示为开的灯。

全关不包含 `isOn` 为真但 HVAC 模式已经是 `off` 的空调。

用户对单台设备的全关覆盖仍然有效。覆盖的存储格式不要改。

### 现在为什么会错

`windows/src/core/models.ts` 的 `joinsAllOffByDefault` 让 `tv` 返回真。`allOffTargets` 再用 `isDeviceActiveOn` 过滤。结果是正在播放的电视会被关掉。离线但仍显示为开的灯，以及模式为 `off` 的空调，也会进入列表。

### 改哪里

`windows/src/core/models.ts` 的 `joinsAllOffByDefault`、`isDeviceActiveOn`、`allOffTargets`。

先读 macOS `allOffChange` 的全部分支，按那个成员表改 Windows。不要只删电视。

### 测试

更新 `windows/tests/core.test.ts` 里已有的 `allOffTargets` 断言。补三条。电视开着时不在列表里。离线灯不在列表里。模式为 `off` 的空调不在列表里。在线且打开的灯仍在列表里。

---

## MBH-06 胜出规则与 macOS 一致

严重级别 P1。必须走 PR。类别是跨源去重。

先等 MBH-01 合并，或者由做 MBH-01 的同一个代理接着做。两边都改 `DeviceDeduplicator.swift` 和 `dualSourceProvider.ts`。

### 不变式

ADR-0008 写明 Windows 与 macOS 使用同一套胜出顺序。以 `DeviceDeduplicator.preferredCandidate` 为规格。

一侧陈旧但仍标在线，另一侧离线且能力分更高时，留下在线的一侧。

带「放歌」和「停闹钟」的米家音箱，对只有媒体实体的 Home Assistant 音箱，胜出方与 macOS 相同。

### 改哪里

`windows/src/core/dualSourceProvider.ts` 的 `preferredCandidate`。对照 `Sources/MijiaCore/DeviceDeduplicator.swift` 的 `preferredCandidate`。

### 测试

把 macOS `DualSourceMergeTests.swift` 里已经锁住胜出方的用例，用同一输入在 Windows 跑一遍。断言胜出后端相同。

不要在这个包里改兜底键。那是 MBH-01。

---

## MBH-07 同名房间保持不同 id

严重级别 P1。必须走 PR。类别是跨源去重。

先等 MBH-01 和 MBH-06，或由同一代理接着做。文件是 `dualSourceProvider.ts`。

### 不变式

同一米家账号下两个家的「客厅」保持两个 `roomId`。停在其中一个客厅时，「关灯」只选中这个房间的灯。

没有斜杠的 Home Assistant `area_id` 不能把另一个账号的同名房间并进来。

同一个家、同一个归一化房间名，仍然共用一个 id。未分配房间的互补规则保持不变。

### 现在为什么会错

`hasDistinctAccountScope` 在任一 id 没有斜杠时返回假。于是「没有跨账号」被当成「可以合并」。

合并循环用归一化房间名做 `updatedRooms.idsByName` 的键。后出现的设备被改成先登记的 `roomId`。斜杠前缀相同的两个家会撞在一起。

### 改哪里

`windows/src/core/dualSourceProvider.ts` 的 `hasDistinctAccountScope`，以及写 `updatedRooms.idsByName` 的那段循环。

### 做法

房间登记键包含家庭 id。账号前缀相同但家庭 id 不同时，不复用 `roomId`。

没有家庭 id 的 Home Assistant 房间，只和没有家庭 id、且账号范围也相同的同名房间合并。不能因为缺少斜杠就和任意同名房间合并。

### 测试

两个米家家庭，房间名都是客厅，设备 id 不同。合并后两台设备的 `roomId` 不同。按其中一个 `roomId` 过滤时，另一台不在结果里。

---

## MBH-08 MIoT 写入目标与 macOS 一致

严重级别 P1。必须走 PR。类别是设备控制写入。以 Swift 映射为规格。

### 不变式

同一份 spec 和同一条命令，Windows 选出的服务和属性与 macOS 相同。macOS 拒绝时，Windows 也拒绝。不要让 Windows 改写到另一个服务来「尽力成功」。

对照后必须收成一致的差异如下。

- 电视和 `speaker` 都有音量时，写入 `speaker`。Windows 现在会写电视服务。
- 地址服务上有 `motor-control`，但请求的选项对不上这份列表时，macOS 在 `MiotCommandMapper.swift` 的 `.setSelectOption` 里拒绝，不会继续写 `mode`。Windows 现在会落到 `mode` 或 `fan-level`。只在这种对不上的情况下拒绝。地址服务没有 `motor-control` 时，macOS 会写本服务的 `mode`，再写电器服务的 `mode`，最后写 `night-shot`。这条回落保持不变，不要因为缺少 `motor-control` 就拒绝。Windows 的 `setSelectOption` 不要在这条链里插入 `fan-level`。
- 地址服务没有目标温度属性时，`setNumberValue` 拒绝。不要写到另一条电器服务。
- 无参数 `pressButton` 落在灯的 `toggle` 上时拒绝。不要执行这个 `toggle`。
- 风速属性不在地址服务上时，优先 `fan-control` 的 `fan-level`。不要写到洗衣机。

### 改哪里

`windows/src/core/miCloud/command.ts`。规格在 macOS 的 MIoT 命令映射。用 `grep` 找 `motor-control`、`fan-level`、`pressButton` 和音量服务选择。不要凭记忆改选择顺序。

### 测试

每个差异一条。输入是一份最小 spec 和一条命令。断言服务短名、属性短名，或者断言抛出与 macOS 相同的拒绝。

用 `node windows/scripts/test-file.mjs tests/<文件>.test.ts` 跑这一份。

---

## MBH-09 电暖器 OFF 的确认与 macOS 一致

严重级别 P1。必须走 PR。类别是设备控制写入。

### 不变式

模式值 `OFF` 在 macOS 不要求确认时，Windows 也不要求确认。macOS 要求确认时，Windows 保持确认。

不要自行放宽其他危险模式的确认。

### 做法

读 macOS `ManualControlPolicy` 对电暖器模式 `OFF` 的分支，再读 Windows 对应分支。只改这一处差异。

### 测试

模式 `OFF` 的计划在两端要么都直接执行，要么都进入确认。断言与 macOS 相同。

---

## MBH-10 已同意明文之后的 NAT64 地址

严重级别 P1。必须走 PR。类别是网络传输边界。

### 不变式

用户已经同意明文，并且地址是 NAT64 前缀 `64:ff9b::/96` 里嵌入的 `192.168.1.10` 一类私网地址时，Windows 与 macOS 一样放行。

公网字面量仍然要同意。回环、链路本地元数据地址、文档前缀不要放宽。

不要修改 Windows 对显式 `127.0.0.1` 的现有放行。见本文「明确不做」。

### 改哪里

`windows/src-tauri/src/network.rs` 里把该嵌入地址标成禁止的分支。对照 `Sources/MijiaCore/HAPlaintextConsent.swift` 和 `EndpointAddressClass`。

### 测试

已有的地址分类测试加一条。同意明文之后，`64:ff9b::192.168.1.10` 的嵌入形式放行。未同意时仍然不放行。`127.0.0.1` 的现有断言保持原样。

---

## MBH-11 带令牌的请求不再跟随第二次 DNS

严重级别 P1。必须走 PR。类别是网络传输边界。

### 不变式

`validateConnectionAddress` 通过之后，真正带 Authorization 的连接使用这次已经接受的地址。连接阶段的另一次 DNS 不能把 Bearer 或 URL 里的 Basic 凭据带到另一台机器。

HTTPS 证书校验保持。不要为了钉 IP 而关掉 SNI。

HLS 回环不加 Home Assistant Bearer。它仍然只请求摄像机源站。源站的连接也使用已经接受的地址，避免回环去拉另一台机器上的流。

### 现在为什么会错

`HAPlaintextConsent.validateConnectionAddress` 的注释写明 `URLSession` 连接时会再解析主机。

`CameraLivePanelController.fetchSnapshotFrame` 在校验之后调用 `snapshotSession.data`。Home Assistant 源站会在这之前写上 Bearer。自定义 URL 里的 `user:pass` 会被收成 Basic。

`CameraHLSLoopbackRelay` 的上游请求同样按主机名连接。

Windows 摄像机代理已经用校验过的地址钉扎上游。macOS 这条路径没有。

### 改哪里

- `Sources/MenuBarMijiaApp/CameraLivePanelController.swift` 的 `fetchSnapshotFrame`，以及 MJPEG 发凭据的路径。
- `Sources/MenuBarMijiaApp/CameraHLSLoopbackRelay.swift` 的上游请求。
- 若要共用钉扎，改 `Sources/MijiaCore/HAPlaintextConsent.swift` 的校验结果，让调用方拿到已接受的地址。不要把校验删掉。

`HomeProvider`、门铃缩略图、封面图也在发请求前做同一次校验。带令牌的那些调用一并钉住。不带令牌的发现探测不要扩大改动面，除非它和带令牌的请求共用同一个会话构造。

### 做法

连接使用校验当时的地址，HTTP Host 和 TLS SNI 仍用原来的主机名。做不到钉扎时，连接回调里看到的地址必须属于刚才那组答案，否则取消请求并且不重试到新地址。

不要把 Bearer 写进会跟着系统代理离开本机的会话。这些会话已经把 `connectionProxyDictionary` 设成空字典，保持这样。

### 测试

用可替换的解析器和连接器。第一次解析得到私网地址 A。连接时解析得到地址 B。断言带 Bearer 的请求没有发往 B。地址保持 A 时请求发出。

证书名仍按原主机校验。这项若在 Linux 上跑不了，把用例放进现有 macOS 测试，并在 PR 里写明本机没跑到。

---

## MBH-12 无法规范化的 Home Assistant 地址要能关掉

严重级别 P1。必须走 PR。类别是登录与传输边界。

### 不变式

地址带查询串、片段或 userinfo 时，用户关闭 Home Assistant，界面结果不是成功，连接也不再被当成开着。

空地址仍然表示没有配置。不要把空地址变成关闭失败。

带查询串的地址不能借这条修复去发起带令牌的请求。Rust 对 generation 0 的拒绝保持不变。

### 现在为什么会错

`normalizeHomeAssistantScopeUrl` 在 `url.search`、`url.hash`、`url.username` 或 `url.password` 存在时返回空。

`haConnectionScope` 因此返回空。`setHaConnectionEnabledOnHost` 在 `haScope` 为空时清除错误并返回 `{ status: "applied" }`，没有写入停用范围。

`isHostHaEnabled` 在 scope 为空时返回真。随后的调用带着 generation 0。`home_assistant.rs` 的 `acquire` 对不上当前代次。摄像机代理对 `Some(0)` 直接拒绝。令牌不会因 generation 0 发出去。用户看到的是已经关闭，主机仍认为开着。

### 改哪里

- `windows/src/ui/connectionsAndDiagView.ts` 的 `setHaConnectionEnabledOnHost`。
- `windows/src/ui/cloudRefresh.ts` 的 `isHostHaEnabled`。
- `windows/src/core/haTransportGate.ts`。只有在必须区分「空地址」和「无法规范化的非空地址」时才改。不要放宽对查询串和 userinfo 的拒绝。

### 做法

关闭时，基地址非空但 scope 为空，返回失败，并留下用户能看见的错误。不要返回 `applied`。

`isHostHaEnabled` 对这种非空且无法规范化的地址返回假。空地址保持现在的含义。

打开时，仍然要求地址能规范化。不能规范化就不能打开。

### 测试

`windows/tests/haDisableAndWriteGate.test.ts`。

基地址 `http://192.168.1.10:8123/?token=1`。关闭的结果不是 `applied`。`isHostHaEnabled` 为假。没有对这个地址发出带令牌的请求。

空基地址的现有用例保持通过。

---

## MBH-13 钥匙串整包不再用旧快照覆盖

严重级别 P1。必须走 PR。类别是登录与钥匙串。

### 不变式

两个进程先后保存不同槽位时，后保存的一方保留先保存的另一个槽。

用户在一个进程里把 Home Assistant 令牌写成空之后，另一个还拿着旧快照的进程保存米家会话，不能把已删除的令牌写回去。

写之前读不到或解不开当前钥匙串项时，不写。内存里的旧包不能落盘。

### 现在为什么会错

`CredentialVault.set` 调用 `setAll`。`setAll` 通过 `itemsForWriteUnlocked` 取本进程内存。状态已经是 `.loaded` 时，这个函数不读存储。然后 `persist` 整包。

同一文件的 `removeAccounts` 在写之前 `storage.read()`。注释写明这是为了保留其他进程的更新。`loadLatestItemsForWriteUnlocked` 在已加载且没有遗留账号时也会重读。普通 `setAll` 不走它。

应用没有 `LSMultipleInstancesProhibited`。两个进程可以各自持有 `credential_vault_v1`。

### 改哪里

`Sources/MijiaCore/CredentialVault.swift` 的 `setAll`。重读逻辑向 `removeAccounts` 和 `loadLatestItemsForWriteUnlocked` 看齐。

### 做法

让 `setAll` 在已经加载、并且没有待迁移遗留账号时，使用 `loadLatestItemsForWriteUnlocked` 拿到的表，再应用 `updates` 并 `persist`。不要自己在 `storage.read()` 返回 `.notFound` 时从空表写入。

合并保险箱还不存在时，仍由 `loadIfNeeded` 调用 `adoptLegacyItems`，把 1.1.0 的分账号项迁进来。任一遗留项读不出时不写，也不删除那些旧项。`partialLegacyReadRetriesLater` 必须继续通过。

`.notFound` 只有在这次进程已经完成遗留迁移、当前状态是已加载、并且没有待迁移遗留账号时，才表示合并项不存在。这个分支已经在 `loadLatestItemsForWriteUnlocked` 里。读结果是 `.unavailable`，或者解码失败时，把状态设为不可用并返回失败。不要用内存旧表写回。

### 测试

对照 `CredentialVaultTests.removeAccountsPreservesConcurrentBackingStoreWrites`。

两个 `CredentialVault` 共用存储。两边都先加载 `{ha_access_token: T1, mi_session: S1}`。B 把令牌写成 T2。A 再把会话写成 S2。存储里同时有 T2 和 S2。

再加一条。A 把令牌写成空。B 用旧快照保存会话。存储里的令牌仍为空，会话是 B 写入的新值。

---

## MBH-14 切换摄像机后丢掉上一台的帧

严重级别 P2。macOS 界面。可以走 PR。改的是 `CameraLivePanelController.swift` 时，等 MBH-11 合并后再做，或由同一代理接着做。

### 不变式

已经排进主线程的帧，只在它所属的设备仍是 `currentDevice` 时写入 `snapshotImage`。

### 现在为什么会错

MJPEG 的 `handleFrame` 闭包把图像写进 `self.snapshotImage`，没有再看设备 id。切换之后，上一台已经排好的帧会进当前窗口。

### 改哪里

`Sources/MenuBarMijiaApp/CameraLivePanelController.swift`。抓拍循环和 `handleFrame` 都要带上开始时的设备 id。

### 做法

开始取帧时记下设备 id。写图像前，这个 id 仍等于 `currentDevice?.id` 才写。

### 测试

若现有测试能替换帧回调，断言切换设备后旧回调不改变新窗口的图像。没有这种测试钩子时，加一个最小钩子，不要为了测试把会话类型改成公开网络堆栈。

---

## MBH-15 滑块不把占位值发给设备

严重级别 P2。macOS 界面。走 PR，因为松手会发出真实控制。

### 不变式

设备没有当前位置时，窗帘滑块的起始值不能在拖动提交时被当成用户选择的位置。

灯没有亮度时，不能从 80% 开始拖并把 80 发给设备。

色温没有读数时，同样不能把 4000K 的占位值发出去。

有读数时，滑块仍从读数开始，拖动仍写入新值。

### 现在为什么会错

`CoverDetailDrawer` 使用 `spec.positionPercent ?? 0`。

`ClassicDeviceCardView.lightDrawer` 使用 `spec.brightnessPercent ?? (spec.isOn ? 80 : 0)`，色温使用 `spec.colorTempKelvin ?? 4000`。

### 改哪里

- `Sources/MenuBarMijiaApp/CoverDetailDrawer.swift`
- `Sources/MenuBarMijiaApp/Classic/ClassicDeviceCardView.swift`

### 做法

没有读数时，滑块可以显示，但这次手势的提交值必须来自用户把拇指移到的位置，并且起始占位不作为一次写入。实现时选择一种。没有读数就禁用滑块，直到设备报告读数。或者手势只有在值相对占位发生改变后才发送，并且第一次发送的是用户松开时的值，不是占位本身。

不要改有读数时的拖动。

### 测试

没有 `positionPercent` 的窗帘，构造一次从占位开始的提交，断言没有 `coverPosition` 命令。有读数时，拖到新位置仍有命令。灯的亮度和色温同样各一条。

界面测试若依赖快照，跑完整 `bash scripts/check.sh`。本机 Linux 跑不了像素比对时，在 PR 里写明，并让 `macos-test` 做比对。

---

## MBH-16 风扇「最大」不命中 Medium-High

严重级别 P2。语音会变成真实风速。走 PR。

### 不变式

选项是 `Medium-High` 和 `High` 时，口语 `最大`、`max`、`高` 选中 `High`。

精确选项名仍然优先。用户说 `Medium-High` 时选中 `Medium-High`。

### 现在为什么会错

`FanSpeedMatcher.match` 把 `最大` 归到 high。随后 `options.first` 选中第一个包含 `high` 的选项。`Medium-High` 包含 `high`，排在 `High` 前面，所以被选中。确认框仍显示原文，发送的是错误档。

### 改哪里

`Sources/MijiaCore/CommandIntent.swift` 的 `FanSpeedMatcher.match`。

Windows 的同一套逻辑在 `windows/src/core/assistant/intent.ts` 的 `matchFanSpeed`。这个文件先由 MBH-04 改空调命令。MBH-16 等 MBH-04 合并后再改，或由同一个代理接着做。macOS 的 `CommandIntent.swift` 只有这个包要改，可以先做。

### 做法

同一档位有多个包含匹配时，选更完整的那一个。`high` 作为完整档名优于包含 `high` 的更长名字。不要把 `medium` 的匹配改宽。

### 测试

`["Medium-High", "High"]` 对 `最大` 和 `max` 得到 `High`。`Medium-High` 作为口语得到 `Medium-High`。`["Low", "Medium", "High"]` 对 `中` 仍得到 `Medium`。

---

## MBH-17 重试局域网时不探测已经换掉的 did

严重级别 P2。

### 不变式

卡片已经改用新的米家 did 之后，`retryLAN` 只探测当前路由和当前规范 id 表里的源 id。旧 did 不在这次探测里。

这次探测不发送开关。现有的「只重试局域网、不写设备」保持不变。

偏好里记住的旧 id 不要在这个包里删除。那是用户偏好，不是探测列表。

### 现在为什么会错

`DualSourceHomeProvider.retryLAN` 在路由是 Home Assistant 时，还会对 `canonicalSourceIDs` 里这张卡的全部米家源 id 调用 `retryLAN`。规范表的 `merge` 只增不删。卡片换了 did 之后，旧 did 还在。

### 改哪里

`Sources/MijiaCore/DualSourceHomeProvider.swift` 的 `retryLAN`，以及 `CanonicalSourceIDBox.merge`。只有在必须停止保留过期源 id 时才改 `merge`。改 `merge` 时，确认星标和偏好展开仍能从旧源 id 找到规范 id。那是 `CanonicalSourceIDBox` 头上的注释所要求的。

### 测试

规范表里有旧 did 和新 did。当前路由只指向新 did。`retryLAN` 的米家调用列表不含旧 did。

---

## MBH-18 读取失败后仍能删掉 Home Assistant 令牌

严重级别 P2。必须走 PR。类别是凭据存储。

### 不变式

用户在设置里清空 Home Assistant 令牌并保存时，调用删除。即使刚才的 `ha_token` 读取失败，也删除。

读取失败不能把内存记成「已知是空」，从而跳过删除。

只有米家会话读取失败时，清空米家会话的现有删除行为保持不变。不要让 Home Assistant 的读取失败去删除米家会话。

### 现在为什么会错

`SecureStore.loadInternal` 里 `secureStoreGet` 失败时返回空，并把 `lastCredentialLoadFailed` 设为真。随后 `remember("ha_token", "")`。

`sync` 在值为空时，只有 `this.known.get(name)` 为真才调用 `secureStoreDelete`。已知值是空字符串时，条件为假，删除被跳过。

### 改哪里

`windows/src/core/secureStore.ts` 的 `loadInternal` 和 `sync`。

### 做法

`ha_token` 读取失败时，不要 `remember` 成空字符串。用单独的失败状态。用户明确保存空令牌时，只要上次成功读到的值非空，或者这次读取失败，就调用 `secureStoreDelete`。

读取成功且值本来就是空时，不要为了这个修复去删除一个不存在的项。现有的跳过可以留下。

### 测试

模拟 `ha_token` 的 get 抛错。然后 `persist` 一个空的 `haToken`。断言 `secureStoreDelete` 被调用了一次。米家会话的删除函数没有被这次保存调用。

---

## MBH-19 传感器、加湿器和音箱按钮与 macOS 一致

严重级别 P2。必须走 PR。类别是跨端契约。以 macOS 卡片种类为规格。

### 不变式

没有温湿度读数的 `environment` 服务，两端都不出传感器卡。

`humidifier` 两端都使用 macOS 现在的卡片种类。macOS 是风扇卡时，Windows 不要做成湿度卡。

「放歌」和「停闹钟」只在 macOS 音箱卡上存在时，Windows 音箱卡也提供同样的两个动作。动作发出的命令与 macOS 相同。

### 做法

先读 macOS 合成 `environment`、`humidifier` 和音箱动作的函数，再改 Windows 合成。不要靠本文猜测卡片枚举名。

### 测试

三份最小 spec。没有温湿度时没有传感器卡。`humidifier` 的 `kind` 与 macOS 测试里的种类相同。音箱卡的两个动作出现，并且命令负载与 macOS 一致。

现有 `windows/tests/tvAndHumidifierParity.test.ts` 如果锁的是湿度卡，更新它，并在 PR 里说明对齐的是 macOS。

---

## 建议的领取顺序

可以同时开始的包是 MBH-02、MBH-03、MBH-04、MBH-05、MBH-08、MBH-09、MBH-10、MBH-11、MBH-12、MBH-13、MBH-15、MBH-17、MBH-18、MBH-19。MBH-16 的 macOS 文件也可以同时开始。

MBH-01 单独先做。MBH-06 和 MBH-07 等它，或由同一代理按这个顺序做。

MBH-14 等 MBH-11，或由做摄像机钉扎的同一代理接着做。两边都改 `CameraLivePanelController.swift`。

MBH-16 对 `windows/src/core/assistant/intent.ts` 的修改等 MBH-04，或由同一个代理接着做。

MBH-10、MBH-11、MBH-12 都碰传输或凭据边界，文件不重叠，可以并行。不要把 NAT64、回环和 DNS 钉扎收成一个 PR。
