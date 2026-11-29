import SwiftUI
import MijiaCore

// MARK: - Command reply area (under the panel's single input)

/// What the local command bar answered: the receipt line, undo hint, change preview and timers.
/// The input itself lives in `ControlCenterPanel.omnibar`, shared with search; habit suggestions
/// sit in `AssistantSuggestionsRow`.
struct AssistantResponseArea: View {
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    let store: HomeStore

    /// Asked once when the first timer is scheduled (#55).
    @State private var asksForTimerNotifications = false

    var body: some View {
        let _ = store.effectiveLanguage
        VStack(alignment: .leading, spacing: 5) {
            if let reply = replyLine {
                let spansParagraphs = reply.isError && reply.text.contains("\n")
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: reply.isChoice ? "hand.tap.fill" : (reply.isError ? "xmark.octagon.fill" : "checkmark.circle.fill"))
                        .foregroundStyle(reply.isChoice ? Color.orange : (reply.isError ? Color.red : Color.green))
                    if let receipt = reply.receipt {
                        ExecutionRouteBadge(receipt: receipt)
                    }
                    Text(reply.text)
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(spansParagraphs ? nil : 2)
                        .fixedSize(horizontal: false, vertical: spansParagraphs)
                }
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                .padding(.horizontal, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if store.undoBanner == nil,
               UndoAvailabilityTracker.shared.isAvailable {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .foregroundStyle(Color.orange)
                    Text(L10n.tr(
                        "刚才的操作 10 分钟内仍可撤销（也可以直接输入「撤销」）",
                        "The last action can still be undone for 10 minutes (or just type \"undo\")"
                    ))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(2)
                    Spacer(minLength: 4)
                    Button(L10n.tr("撤销上一步", "Undo")) {
                        Task { await UndoAvailabilityTracker.shared.performUndo(store: store) }
                    }
                    .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .orange))
                }
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                .padding(.horizontal, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if let preview = store.pendingDiffPreview {
                diffPreviewCard(preview)
            }

            if !store.scheduledCommands.isEmpty {
                scheduledRow
            }

            if !store.visiblePausedScheduledCommands.isEmpty {
                pausedScheduledRow
            }

            if asksForTimerNotifications {
                timerNotificationPromptRow
            }
        }
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: store.assistantState)
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: store.assistantSuggestions)
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: store.pendingDiffPreview)
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: store.scheduledCommands)
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: store.visiblePausedScheduledCommands)
        .animation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion), value: asksForTimerNotifications)
        // The receipt is a glance, not a log: it folds away unless something still needs the user.
        .task(id: store.assistantState) {
            guard case .done = store.assistantState else { return }
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled,
                  case .done = store.assistantState,
                  store.pendingDiffPreview == nil,
                  store.scheduledCommands.isEmpty,
                  store.visiblePausedScheduledCommands.isEmpty,
                  !asksForTimerNotifications else { return }
            withAnimation(AppleMotion.resolve(.snappy, reduceMotion: reduceMotion)) { store.dismissAssistantBar() }
        }
        // First timer: explain notifications before macOS ever asks (#55).
        .onChange(of: store.scheduledCommands.count) { oldValue, newValue in
            guard newValue > oldValue, !asksForTimerNotifications else { return }
            Task {
                await HotkeyAndNotificationManager.shared.refreshNotificationPermission()
                let permission = NotificationPermissionState.shared
                guard permission.canRequest,
                      !HotkeyAndNotificationManager.hasRequestedNotificationAuthorization else { return }
                asksForTimerNotifications = true
            }
        }
    }

    /// Inline diff preview under the omnibar for multi-device or high-risk commands.
    private func diffPreviewCard(_ preview: AssistantDiffPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: preview.hasHighRiskDevice ? "exclamationmark.triangle.fill" : "list.bullet.rectangle")
                    .foregroundStyle(preview.hasHighRiskDevice ? Color.orange : Color.accentColor)
                Text(preview.title)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    .foregroundStyle(preview.hasHighRiskDevice ? Color.orange : .primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(preview.items) { item in
                    HStack(spacing: 6) {
                        if item.isHighRisk {
                            Image(systemName: "shield.lefthalf.filled")
                                .foregroundStyle(Color.orange)
                        }
                        Text(item.deviceName)
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(item.fromState) → \(item.toState)")
                            .font(.system(size: DesignTokens.TypeSize.caption))
                            .foregroundStyle(item.isHighRisk ? Color.orange : DesignTokens.secondaryText)
                            .lineLimit(1)
                    }
                }
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button(L10n.tr("取消", "Cancel")) {
                    store.cancelPendingDiffPreview()
                }
                .buttonStyle(PillActionButtonStyle())
                Button(L10n.tr("确认执行", "Confirm")) {
                    Task { @MainActor in
                        _ = await store.confirmPendingDiffPreview()
                    }
                }
                .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: preview.hasHighRiskDevice ? .orange : .accentColor))
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    preview.hasHighRiskDevice ? Color.orange.opacity(0.45) : Color.primary.opacity(0.10),
                    lineWidth: DesignTokens.hairline
                )
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    /// Asked once, right after the first timed command, before the system prompt (#55).
    private var timerNotificationPromptRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "bell.badge")
                    .foregroundStyle(Color.accentColor)
                Text(L10n.tr(
                    "定时到点后要靠系统通知提醒你。通知只在本机显示，不上传任何内容。允许通知吗？",
                    "Timers are announced with local macOS notifications. They stay on this Mac. Allow notifications?"
                ))
                .foregroundStyle(.primary.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button(L10n.tr("暂不", "Not Now")) {
                    asksForTimerNotifications = false
                }
                .buttonStyle(PillActionButtonStyle())
                Button(L10n.tr("允许通知", "Allow Notifications")) {
                    asksForTimerNotifications = false
                    Task { _ = await HotkeyAndNotificationManager.shared.requestNotificationAuthorization() }
                }
                .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .accentColor))
            }
        }
        .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
        .padding(.horizontal, 4)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    /// Pending "10 分钟后关灯" commands with a live countdown and a cancel button.
    private var scheduledRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(store.scheduledCommands) { entry in
                HStack(spacing: 5) {
                    Image(systemName: "timer")
                        .foregroundStyle(Color.orange)
                    Text(entry.reply)
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(entry.fireDate, style: .timer)
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.secondaryText)
                    Button {
                        store.cancelScheduledCommands(id: entry.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(DesignTokens.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(L10n.tr("取消这个定时", "Cancel this timer")))
                    .help(L10n.tr("取消这个定时", "Cancel this timer"))
                }
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                .padding(.horizontal, 4)
            }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    /// Timers a disabled connection paused. They cannot fire while paused, so they are listed without
    /// a countdown and stay cancellable instead of disappearing (M1).
    private var pausedScheduledRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(store.visiblePausedScheduledCommands, id: \.command.id) { paused in
                HStack(spacing: 5) {
                    Image(systemName: "pause.circle")
                        .foregroundStyle(DesignTokens.secondaryText)
                    Text(L10n.format("已暂停 · %@", "Paused · %@", paused.command.reply))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        store.cancelScheduledCommands(id: paused.command.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(DesignTokens.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(L10n.tr("取消这个已暂停的定时", "Cancel this paused timer")))
                    .help(L10n.tr("取消这个已暂停的定时", "Cancel this paused timer"))
                }
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                .padding(.horizontal, 4)
            }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var replyLine: (text: String, isError: Bool, isChoice: Bool, receipt: AssistantExecutionReceipt?)? {
        if store.pendingDiffPreview != nil { return nil }
        switch store.assistantState {
        case .done(let text):
            return (
                text.isEmpty ? L10n.tr("已执行", "Done") : text,
                false,
                false,
                store.lastAssistantReceipt
            )
        case .failed(let message): return (message, true, false, nil)
        case .awaitingChoice(let message): return (message, false, true, nil)
        case .idle, .thinking: return nil
        }
    }
}

/// Local habit suggestion chips shown in the quick drawer.
struct AssistantSuggestionsRow: View {
    let store: HomeStore

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.assistantSuggestions) { suggestion in
                    Button {
                        Task { await store.applyAssistantSuggestion(suggestion) }
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                                .foregroundStyle(Color.secondary)
                            Text(suggestion.title)
                                .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.88))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("你在当前时间段的常用习惯（点击立即执行）", "Your frequent habit in this time slot (click to execute)"))
                }
            }
            .padding(.horizontal, 2)
        }
    }
}

/// Compact evidence of how long the local command took (#93).
private struct ExecutionRouteBadge: View {
    let receipt: AssistantExecutionReceipt

    private var routeTitle: String {
        L10n.tr("本地", "Local")
    }

    private var elapsedText: String {
        receipt.elapsedMilliseconds == 0 ? "<1ms" : "\(receipt.elapsedMilliseconds)ms"
    }

    private var accessibilityText: String {
        "\(routeTitle) · \(elapsedText)"
    }

    var body: some View {
        HStack(spacing: 3) {
            Text("⚡")
            Text(routeTitle)
            Text("· \(elapsedText)")
        }
        .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
        .foregroundStyle(DesignTokens.secondaryText)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityText))
        .help(accessibilityText)
    }
}
