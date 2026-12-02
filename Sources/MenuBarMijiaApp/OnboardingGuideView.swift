import SwiftUI
import AppKit
import MijiaCore

/// First-run three-card platform onboarding (WP4a): Xiaomi Home, Home Assistant (manual entry),
/// or offline Demo, with zero background/LAN probes before the user connects. Advanced features
/// remain collapsed behind the "Advanced" disclosure until asked for.
public struct OnboardingGuideView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    public let store: HomeStore

    @State private var route: OnboardingRoute
    @State private var haURLDraft: String
    @State private var haTokenDraft: String = ""
    @State private var haConnectError: (reason: String, impact: String, action: String, recovery: HAOnboardingRecoveryAction?)?
    @State private var haDiscoveryTask: Task<Void, Never>?
    /// Advanced stays shut on first launch; the user opens it only when they need it.
    @State private var isAdvancedExpanded: Bool

    public init(
        store: HomeStore,
        initialAdvancedExpanded: Bool = false,
        initialRoute: OnboardingRoute? = nil
    ) {
        self.store = store
        self._route = State(initialValue: initialRoute ?? store.onboardingRoute)
        self._haURLDraft = State(initialValue: store.onboardingHAURLDraft ?? HAConnectionSaveGuard.initialURLDraft(storedURL: store.serverURLString, hasHASource: store.hasHASource))
        self._isAdvancedExpanded = State(initialValue: initialAdvancedExpanded)
    }

    public var body: some View {
        let _ = store.effectiveLanguage
        VStack(alignment: .leading, spacing: 0) {
            headerBar
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Divider()
                .overlay(Color.primary.opacity(0.07))

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    switch route {
                    case .choosePlatform:
                        platformChooserSection
                        launchAtLoginCard
                        advancedDisclosure
                    case .connectMi:
                        miConnectSection
                    case .connectHA:
                        haConnectSection
                    case .connectedSummary:
                        connectedSummarySection
                        launchAtLoginCard
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
            }
            .frame(maxHeight: .infinity)

            Divider()
                .overlay(Color.primary.opacity(0.07))

            bottomActionRow
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
        }
        .onAppear {
            if route == .connectMi || route == .connectHA || route == .connectedSummary {
                store.isKeepingOnboardingGuideOpenForDualSource = true
            }
            launchAtLogin.refresh()
            if let savedDraft = store.onboardingHAURLDraft {
                haURLDraft = savedDraft
            } else {
                haURLDraft = HAConnectionSaveGuard.initialURLDraft(storedURL: store.serverURLString, hasHASource: store.hasHASource)
            }
            let initialHAToken = HAConnectionSaveGuard.loadInitialToken(from: store)
            haTokenDraft = initialHAToken.token
        }
        .onDisappear {
            haDiscoveryTask?.cancel()
            haDiscoveryTask = nil
            store.cancelPendingHAOnboardingVerification()
            store.isKeepingOnboardingGuideOpenForDualSource = false
        }
        .onChange(of: route) { _, newRoute in
            store.onboardingRoute = newRoute
            if newRoute != .connectHA {
                haDiscoveryTask?.cancel()
                haDiscoveryTask = nil
            }
        }
        .onChange(of: haURLDraft) { _, newDraft in
            if route == .connectHA {
                store.onboardingHAURLDraft = newDraft
            }
        }
        .onChange(of: store.miAccounts.count) { oldCount, newCount in
            if route == .connectMi, newCount > oldCount {
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    route = .connectedSummary
                }
                announceLiveRegion(L10n.tr("已连接米家账号，可继续添加 Home Assistant 启用双源或开始使用。", "Xiaomi Home connected. You can add Home Assistant for dual-source or start using the app."))
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.orange, Color(red: 0.92, green: 0.38, blue: 0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 28, height: 28)

                Image(systemName: "house.fill")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                Text(L10n.tr("选择你的智能家居", "Choose Your Smart Home"))
                    .font(.system(size: 14, weight: .bold))
                    .tracking(-0.2)

                Text(L10n.tr(
                    "按需连接平台，未连接前不会发起任何后台或局域网请求",
                    "Connect on demand; zero background or LAN requests until you connect"
                ))
                .font(.system(size: 11.5))
                .foregroundStyle(DesignTokens.secondaryText)
            }

            Spacer()

            Button(store.effectiveLanguage == .en ? "中文" : "EN") {
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    store.appLanguagePreference = (store.effectiveLanguage == .en) ? .zhHans : .en
                }
            }
            .buttonStyle(PillActionButtonStyle())
            .help(L10n.tr("切换为英文界面 / Switch to English", "Switch to Chinese / 切换为中文界面"))

            Button(L10n.tr("跳过", "Skip")) {
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    store.finishOnboardingGuide()
                }
            }
            .buttonStyle(PillActionButtonStyle())
            .help(L10n.tr("跳过引导，直接开始", "Skip the guide and start now"))
        }
    }

    private var supportedDevicesURL: URL? {
        let page = store.effectiveLanguage == .en ? "supported-devices.md" : "supported-devices.zh-CN.md"
        return URL(string: "https://github.com/jryang2026-code/MenuBarHome/blob/main/docs/\(page)")
    }

    // MARK: - 3-Card Platform Chooser (WP4a)

    private var platformChooserSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            platformCard(
                icon: "qrcode",
                tint: .orange,
                title: L10n.tr("米家", "Xiaomi Home"),
                badge: L10n.tr("推荐手机扫码", "QR Login Recommended"),
                detail: L10n.tr(
                    "手机「米家」扫码即可同步设备，支持多账号，稍后也可再添加 Home Assistant 组成双源。",
                    "Scan with the Mi Home app to sync devices. Multi-account supported; add Home Assistant later for dual-source."
                ),
                accessibilityHint: L10n.tr("打开米家扫码登录步骤", "Opens Xiaomi Home QR sign-in")
            ) {
                store.isKeepingOnboardingGuideOpenForDualSource = true
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { route = .connectMi }
            }

            platformCard(
                icon: "server.rack",
                tint: .accentColor,
                title: "Home Assistant",
                badge: L10n.tr("手动填写地址", "Manual Address"),
                detail: L10n.tr(
                    "填写你的服务器地址与长期访问令牌，验证快照后再保存，不主动扫描局域网。",
                    "Enter your server URL and Long-Lived Access Token. Verified before saving with no automatic LAN scan."
                ),
                accessibilityHint: L10n.tr("打开 Home Assistant 地址与令牌填写表单", "Opens Home Assistant URL and token form")
            ) {
                haConnectError = nil
                store.isKeepingOnboardingGuideOpenForDualSource = true
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { route = .connectHA }
            }

            platformCard(
                icon: "play.rectangle.fill",
                tint: .secondary,
                title: L10n.tr("先逛逛（不连接设备）", "Explore First (No Devices Connected)"),
                badge: L10n.tr("完全离线", "Offline"),
                detail: L10n.tr(
                    "示例家庭，不会控制真实设备。零网络请求，随时可返回连接真实家庭。",
                    "Demo home; won't control real devices. Zero network requests; connect a real home anytime."
                ),
                accessibilityHint: L10n.tr("进入离线示例家庭预览界面", "Enters the offline demo home preview")
            ) {
                store.cancelPendingHAOnboardingVerification()
                store.isKeepingOnboardingGuideOpenForDualSource = false
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    store.switchBackend(.demo)
                    store.showToast(L10n.tr("已进入演示模式，随时可以连接真实家庭", "Demo mode on; connect a real home any time"))
                }
            }

            if !store.hasConnectedHomeSource, let supportedDevicesURL {
                Link(destination: supportedDevicesURL) {
                    Label(L10n.tr("我的设备支持吗？", "Will my devices work?"), systemImage: "questionmark.circle")
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(.top, 2)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(L10n.tr("选择要连接的智能家居平台", "Choose a smart home platform")))
    }

    private func platformCard(
        icon: String,
        tint: Color,
        title: String,
        badge: String,
        detail: String,
        accessibilityHint: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 24, height: 24)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(badge)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(tint == .secondary ? DesignTokens.secondaryText : tint)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DesignTokens.secondaryText)
                    }
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesignTokens.secondaryText)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(11)
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            .glassTile(isActive: false, cornerRadius: DesignTokens.Radius.card)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(title)，\(badge)。\(detail)"))
        .accessibilityHint(Text(accessibilityHint))
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - Connect Mi Home

    private var miConnectSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            stepBackHeader(
                title: L10n.tr("连接米家", "Connect Xiaomi Home"),
                backTitle: store.hasHASource
                    ? L10n.tr("返回", "Back")
                    : L10n.tr("返回选择平台", "Choose Platform")
            ) {
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    if store.hasHASource {
                        route = .connectedSummary
                    } else {
                        store.isKeepingOnboardingGuideOpenForDualSource = false
                        route = .choosePlatform
                    }
                }
            }

            // MiAccountSection carries the one unofficial-API notice; a second orange strip above it read as an error.
            MiAccountSection(
                store: store,
                autoStartsQRLogin: true,
                autoStartAllowsAnyBackend: true,
                showsCompactRegionRow: true
            )
        }
        .padding(11)
        .glassTile(isActive: store.hasEnabledMiSource, cornerRadius: DesignTokens.Radius.card)
    }

    // MARK: - Connect Home Assistant (Manual Entry + Verified Save)

    private var haConnectSection: some View {
        let normalizedDraft = HAWebSocketProvider.normalizeBaseURL(HAConnectionSaveGuard.effectiveURL(haURLDraft))
        let securityPageURL = URL(string: "\(normalizedDraft)/profile/security")
        let canOpenSecurityPage = securityPageURL?.scheme.map { $0 == "http" || $0 == "https" } == true
            && !(securityPageURL?.host?.isEmpty ?? true)

        return VStack(alignment: .leading, spacing: 8) {
            stepBackHeader(
                title: store.hasEnabledMiSource
                    ? L10n.tr("添加 Home Assistant（双源）", "Add Home Assistant (Dual-Source)")
                    : L10n.tr("连接 Home Assistant", "Connect Home Assistant"),
                backTitle: store.hasEnabledMiSource
                    ? L10n.tr("返回", "Back")
                    : L10n.tr("返回选择平台", "Choose Platform")
            ) {
                haDiscoveryTask?.cancel()
                haDiscoveryTask = nil
                store.cancelPendingHAOnboardingVerification()
                haConnectError = nil
                store.onboardingHAURLDraft = nil
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    if store.hasEnabledMiSource {
                        route = .connectedSummary
                    } else {
                        store.isKeepingOnboardingGuideOpenForDualSource = false
                        route = .choosePlatform
                    }
                }
            }

            Text(L10n.tr(
                "手动输入服务器地址并粘贴长期访问令牌；只有在收到 Home Assistant 状态快照后才会保存配置。",
                "Enter your server URL and Long-Lived Access Token. Settings are saved only after Home Assistant returns a snapshot."
            ))
            .font(.system(size: 11.5))
            .foregroundStyle(DesignTokens.secondaryText)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                TextField("http://homeassistant.local:8123", text: $haURLDraft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.system(size: 11.5, design: .monospaced))
                    .accessibilityLabel(Text(L10n.tr("Home Assistant 服务器地址", "Home Assistant server URL")))

                Button(store.isDiscoveringHA
                    ? L10n.tr("查找中…", "Finding…")
                    : L10n.tr("查找家中的 Home Assistant", "Find on LAN")) {
                    haDiscoveryTask?.cancel()
                    haDiscoveryTask = Task { @MainActor in
                        let found = await store.discoverHomeAssistantOnLAN(
                            autoApplyIfDefault: false,
                            allowInDemo: true
                        )
                        guard !Task.isCancelled, route == .connectHA else { return }
                        if let first = found.first {
                            haURLDraft = first.baseURL
                            store.onboardingHAURLDraft = first.baseURL
                            store.showToast(L10n.tr("已发现：\(first.displaySummary)", "Found: \(first.displaySummary)"))
                        } else {
                            store.showToast(L10n.tr("未在局域网扫描到 Home Assistant", "No Home Assistant found on LAN"), isError: true)
                        }
                    }
                }
                .buttonStyle(PillActionButtonStyle())
                .disabled(store.isDiscoveringHA)
                .help(L10n.tr("仅在你点击时扫描局域网中的 Home Assistant", "Scans your local network for Home Assistant only when you click"))
            }

            if HAConnectionSaveGuard.showsPlaintextWarning(forDraft: haURLDraft) {
                Label(
                    L10n.tr("令牌将以明文在网络上传输，建议使用 HTTPS 或 Nabu Casa 地址。", "Your token will travel unencrypted. Use HTTPS or a Nabu Casa address."),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.system(size: DesignTokens.TypeSize.caption))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                SecureField(L10n.tr("粘贴 HA 长期访问令牌", "Paste HA Long-Lived Access Token"), text: $haTokenDraft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.system(size: 11.5, design: .monospaced))
                    .accessibilityLabel(Text(L10n.tr("Home Assistant 长期访问令牌", "Home Assistant Long-Lived Access Token")))

                Button {
                    submitHAOnboarding()
                } label: {
                    Text(store.isVerifyingHAOnboarding
                        ? L10n.tr("正在验证…", "Verifying…")
                        : L10n.tr("验证并连接", "Verify & Connect"))
                }
                .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .accentColor))
                .disabled(store.isVerifyingHAOnboarding)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.tr("获取令牌步骤：", "How to get a token:"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.secondaryText)
                Text(L10n.tr(
                    "1. 打开 HA 网页，点击左下角用户头像\n2. 进入「安全」→「长期访问令牌」→ 点击「创建令牌」\n3. 复制令牌粘贴到上方输入框并点击「验证并连接」",
                    "1. Open Home Assistant in your browser and click your profile at bottom-left\n2. Go to Security → Long-Lived Access Tokens → Create Token\n3. Paste the token above and click Verify & Connect"
                ))
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

                Button(L10n.tr("打开网页取令牌", "Open Security Page")) {
                    if let securityPageURL {
                        NSWorkspace.shared.open(securityPageURL)
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(canOpenSecurityPage ? Color.accentColor : DesignTokens.secondaryText)
                .disabled(!canOpenSecurityPage)
                .help(canOpenSecurityPage
                    ? L10n.tr("在浏览器中打开 Home Assistant 安全页面", "Open Home Assistant Security page in your browser")
                    : L10n.tr("请先填写有效的 Home Assistant 地址", "Enter a valid Home Assistant URL first"))
            }

            if let error = haConnectError {
                VStack(alignment: .leading, spacing: 5) {
                    Label(error.reason, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(error.impact)
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.primary.opacity(0.85))
                    Text(error.action)
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(DesignTokens.secondaryText)

                    if let recovery = error.recovery {
                        HStack(spacing: 8) {
                            switch recovery {
                            case .openLocalNetworkSettings:
                                Button(L10n.tr("打开本地网络设置", "Open Local Network Settings")) {
                                    LocalNetworkSystemSettings.open()
                                }
                                .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .orange))
                            case .plaintextHTTP(let httpsSuggestion):
                                if let httpsSuggestion {
                                    Button(L10n.tr("改用 HTTPS", "Use HTTPS")) {
                                        haURLDraft = httpsSuggestion
                                        store.onboardingHAURLDraft = httpsSuggestion
                                        haConnectError = nil
                                    }
                                    .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .accentColor))
                                }
                                Button(L10n.tr("打开连接设置", "Open Connection Settings")) {
                                    SettingsWindowOpener.shared.show(tab: .connection)
                                }
                                .buttonStyle(PillActionButtonStyle())
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityElement(children: .contain)
            }
        }
        .padding(11)
        .glassTile(isActive: store.hasEnabledHASource, cornerRadius: DesignTokens.Radius.card)
    }

    private func submitHAOnboarding() {
        haConnectError = nil
        let url = haURLDraft
        let token = haTokenDraft
        Task { @MainActor in
            let outcome = await store.connectHomeAssistantForOnboarding(serverURL: url, token: token)
            switch outcome {
            case .connected:
                haConnectError = nil
                withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                    route = .connectedSummary
                }
                announceLiveRegion(L10n.tr("Home Assistant 验证并连接成功。", "Home Assistant verified and connected."))
            case .cancelled:
                break
            case .failed(let reason, let impact, let action, let recovery):
                haConnectError = (reason, impact, action, recovery)
                announceLiveRegion("\(reason)。\(impact) \(action)")
            }
        }
    }

    // MARK: - Connected Summary & Dual-Source Step

    private var connectedSummarySection: some View {
        let hasMi = store.hasEnabledMiSource
        let hasHA = store.hasEnabledHASource
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.green)
                Text(hasMi && hasHA
                    ? L10n.tr("双源已连接（米家 + Home Assistant）", "Dual-Source Connected (Xiaomi Home + Home Assistant)")
                    : L10n.tr("平台已连接", "Platform Connected"))
                    .font(.system(size: 12.5, weight: .semibold))
            }

            Text(hasMi && hasHA
                ? L10n.tr("两套平台的设备会自动合并去重，随时可在设置里调整优先级或单端停用。", "Devices from both platforms merge automatically. Adjust priority or pause either source anytime in Settings.")
                : L10n.tr("现在就能开始控制设备，或者顺手再添加另一个平台启用双源。", "You can start controlling devices now, or add the other platform for dual-source."))
                .font(.system(size: 11.5))
                .foregroundStyle(DesignTokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            if hasMi && !hasHA {
                Button {
                    haConnectError = nil
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { route = .connectHA }
                } label: {
                    Label(L10n.tr("再添加 Home Assistant（启用双源）", "Add Home Assistant (Dual-Source)"), systemImage: "plus.circle")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(PillActionButtonStyle())
            } else if hasHA && !hasMi {
                Button {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { route = .connectMi }
                } label: {
                    Label(L10n.tr("再添加米家（启用双源）", "Add Xiaomi Home (Dual-Source)"), systemImage: "plus.circle")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(PillActionButtonStyle())
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassTile(isActive: true, cornerRadius: DesignTokens.Radius.card)
    }

    // MARK: - Launch at Login Card

    private var launchAtLoginCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("登录 Mac 时自动启动", "Launch at Login"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(L10n.tr(
                        "菜单栏工具常驻：重启 Mac 后自动出现，不用再去应用程序里找。",
                        "Keep the menu-bar tool around after a restart without opening Applications again."
                    ))
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Toggle("", isOn: Binding(
                    get: { store.launchAtLoginOnboardingChoice },
                    set: { store.launchAtLoginOnboardingChoice = $0 }
                ))
                .labelsHidden()
                .glassLabelHidden()
                .toggleStyle(.glass)
            }

            if store.launchAtLoginPolicy.needsManualApproval {
                HStack(alignment: .top, spacing: 8) {
                    Label(
                        L10n.tr(
                            "系统没有自动设置成功，请到系统设置里手动开启。",
                            "macOS could not enable it automatically. Turn it on in System Settings."
                        ),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 8)

                    Button(L10n.tr("去系统设置开启", "Open System Settings")) {
                        launchAtLogin.openSystemSettings()
                    }
                    .buttonStyle(PillActionButtonStyle())
                }
            }
        }
        .padding(11)
        .glassTile(isActive: false, cornerRadius: DesignTokens.Radius.card)
    }

    private func stepBackHeader(title: String, backTitle: String, onBack: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                    Text(backTitle)
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .buttonStyle(PillActionButtonStyle())

            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
            Spacer(minLength: 0)
        }
    }

    private func announceLiveRegion(_ message: String) {
        guard let window = NSApp?.keyWindow ?? NSApp?.mainWindow else { return }
        NSAccessibility.post(
            element: window,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }

    // MARK: - Advanced (collapsed by default)

    private var advancedDisclosure: some View {
        DisclosureGroup(isExpanded: $isAdvancedExpanded) {
            VStack(alignment: .leading, spacing: 9) {
                Text(L10n.tr(
                    "这些功能第一次用到时再打开也不迟；下面每一行都标了在哪里配置。",
                    "You will not need these on day one. Each row says where it lives."
                ))
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

                advancedPointerRow(
                    icon: "video",
                    title: L10n.tr("摄像机直播", "Camera Live View"),
                    detail: L10n.tr(
                        "连上摄像头后，点设备卡片上的摄像机图标就能看直播，无需在此配置。",
                        "Once a camera is connected, click the camera icon on its card for live view. Nothing to set up here."
                    )
                )

                advancedPointerRow(
                    icon: "link",
                    title: L10n.tr("URL 直控", "URL Control"),
                    detail: L10n.tr(
                        "设置 → 安全与提醒；URL 直控默认每次先确认。",
                        "Settings → Safety & Alerts. URL control asks first by default."
                    ),
                    actionTitle: L10n.tr("打开设置", "Open Settings")
                ) {
                    SettingsWindowOpener.shared.show(tab: .privacy)
                }
            }
            .padding(.top, 9)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("进阶功能（用到再看）", "Advanced (Only When Needed)"))
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(L10n.tr(
                        "摄像机与 URL 直控",
                        "Cameras and URL control"
                    ))
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.secondaryText)
                }
                Spacer(minLength: 0)
                Text(L10n.tr("默认收起", "Collapsed"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesignTokens.secondaryText)
            }
        }
        .tint(Color.accentColor)
        .padding(11)
        .glassTile(isActive: false, cornerRadius: DesignTokens.Radius.card)
    }

    // MARK: - Footer

    private var hasRealHomeSource: Bool {
        store.hasHASource
            || store.miSessionMaskedUserId != nil
            || !store.miAccounts.isEmpty
            || (store.homeBackend != .demo && store.hasConnectedHomeSource)
    }

    private var bottomActionRow: some View {
        HStack {
            Text(L10n.tr(
                "随时可在 设置 → 关于与诊断 中重新打开新手引导",
                "Reopen anytime in Settings → About & Diagnostics"
            ))
                .font(.system(size: 11.5))
                .foregroundStyle(DesignTokens.secondaryText)

            Spacer()

            if hasRealHomeSource {
                Button {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        store.finishOnboardingGuide()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(L10n.tr("开始使用", "Get Started"))
                        Image(systemName: "arrow.right")
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .accentColor))
            } else {
                Button {
                    withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) {
                        store.finishOnboardingGuide()
                    }
                } label: {
                    Text(store.homeBackend == .demo
                        ? L10n.tr("返回演示", "Back to Demo")
                        : L10n.tr("稍后设置", "Set Up Later"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(PillActionButtonStyle())
            }
        }
    }

    // MARK: - Subviews

    @MainActor private var launchAtLogin: LaunchAtLoginCoordinator { .live(store: store) }

    private func advancedPointerRow(
        icon: String,
        title: String,
        detail: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 16, alignment: .center)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(PillActionButtonStyle())
            }
        }
    }
}
