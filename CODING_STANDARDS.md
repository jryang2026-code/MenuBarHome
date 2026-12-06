# Coding Standards

仅保留无法由 `scripts/check.sh`、编译器或契约测试机械拦截的跨模块工程约定。审阅举证以 `path:symbol` 标注决定性符号。

## §1. Domain Boundaries & Narrow Inputs

- 术语对齐 [`GLOSSARY.md`](GLOSSARY.md)。
- 加热器判别（双端一致）：`model` 含 `heater`/`blanket` 或名称含 `电暖`/`暖气`/`取暖`/`暖风` 归为加热器；**热水器**保持 `climate`/家电语义，除非 `model` 命中（`Sources/MijiaCore/CommandIntent.swift:IntentDeviceCategory`、`windows/src/core/assistant/deviceCategory.ts:isHeaterDevice`）。
- 决策函数接收实际变化的窄值，不传整包状态容器（如 `ManualControlPolicy.facetRequiresConfirmation`、`StatusItemEventDecision.decide`、`PanelKeyRouter.beforeSearch`）。

## §2. Cross-Platform Golden Lockstep

- 改动意图解析、未知回退（`nil`/`null`）、MIoT `0`/`1` 强转、高风险确认、最近常用排序（`habit_golden.json`）、URL 指令、区域顺序或空气质量分级时，同步更新 `Tests/Fixtures/*_golden.json`、`Tests/Fixtures/miot_facets.json`、`docs/capabilities.json` 并保持双端单测通过。
- 重录 MIoT 基线：`RECORD_MIOT_COVERAGE=1 swift test --filter MiotCoverageBaselineTests` / `RECORD_MIOT_FACETS=1 swift test --filter MiotFacetsTests`。

## §3. Async Commit & Optimistic Locks

- **单主异步提交**：跨 `await` 后须按 `id`/代次重验当前状态，在**同一段无 `await` 同步区间**内完成存在性核查、状态更新与持久化；严禁缓存 `await` 前索引/引用直接控设备。
- **双向乐观锁与字段隔离**：撤销/批量恢复须对**所有状态变化设备**（含从开回退为关）加乐观锁防旧帧回弹；单字段写入失败仅回滚仍持有的修订代次，不覆盖并发新写入。

## §4. Pending UI State Clearing

- 所有挂起 UI 状态（确认横幅、Toast、同意提示、活动行、悬停/展开标志）须配对显式清理点，覆盖后端切换（`invalidateUndoContext()`）、面板隐藏与过期事件，并在 diff 中点明清理点；仅保留当前家庭上下文的重建路径（如 `allowHAPlaintext` 触发 `rebuildLiveProvider`）可保留撤销上下文。

## §5. Deterministic Tests, Fuzzing & Core Snapshots

- Swift 异步断言用 [`StateTestSupport.awaitState`](Tests/StateTestSupport/AwaitState.swift) 并设套件超时；冻结产品计时器（`pauseUndoBannerCountdown`、`toastAutoDismissInterval = nil`、`assistantNow`、`controlDebounceInterval`）或用 `AsyncStream`/`SleepGate` 门控。
- `SnapshotAssertion.Tolerance` 仅吸收参考渲染器舍入，严禁放宽容差掩盖回归；快照中读时钟文本须固定时间；`SnapshotTests` 只覆核心主屏，瞬时 Toast/横幅用确定性单测。
- `Tests/Fixtures/contracts/` 仅用合成 ID 与 `192.0.2.0/24`（录包与断言同步更新，不弱化）；模糊测试用 `SeededFuzzGenerator` 并打印 `seed=`/`iteration=`/`input=`；生产解析器对外部数值禁陷阱崩溃（用 `Int(exactly:)` / `roundedInt` / `.magnitude`）。

## §6. Overlay Geometry, Settings & Accessibility

- **单一尺寸所有者**：浮层/胶囊尺寸与间距从内容度量派生，视图不硬编码布局预留尺寸；空/回退态用 `.frame(maxWidth: .infinity)`。
- **设置保存**：开关/选择器/滑块即时生效；含凭据或触发重连的表单（HA 地址与令牌）显式保存并接入 `SettingsUnsavedChanges`（切页/`windowShouldClose` 提示保存/放弃/取消；写入失败返回 `false`；自动发现仅移基线）。
- **可读性与无障碍**：次要文字 ≥11 pt；风险/限制提示 ≥12 pt（`DesignTokens.TypeSize.caption`）用主色或告警色；纯图标按钮须配 `accessibilityLabel` + `help`/`panelHelp`；行已有标题时用 `glassLabelHidden`；对比度以实测渲染像素为准。

## §7. Windows Panel & Reconciler

- 手势阻塞（`hasBlockingPanelInteraction()`）期间后台刷新经 `queueBackgroundRender` 延后；破坏性长按（`bindAllOffControl`）失焦即中止；`mountTestWindow()` 对未桩 `fetch` 1 ms 内失败。
- 分裂胶囊左切电源（`[data-toggle-device]`）、右开抽屉（`[data-expand-device]`）；键盘路由须尊重 `expandedDeviceId` 与当前筛选。
- `PanelRenderPipeline.commitRender` 原地复用带 key 节点：面板事件须通过根委派或包在 `RenderEventScope.rebind` / `bindWithinCurrentScope`（`windows/src/ui/reconciler.ts`）内绑定，避免重复监听泄漏。
