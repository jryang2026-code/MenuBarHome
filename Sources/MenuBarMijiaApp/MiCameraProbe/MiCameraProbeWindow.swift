import AppKit
import MijiaCore
import Observation
import SwiftUI

/// Developer-only entry for the ADR-0027 phase-0 probe: Debug builds, or
/// `defaults write com.jryang1997.MenuBarMijia MiCameraProbe -bool YES`.
enum MiCameraProbeGate {
    static let enabledKey = "MiCameraProbe"
    /// Extra opt-in: also write decrypted Annex B video to the diagnostics folder.
    static let dumpFramesKey = "MiCameraProbeDumpFrames"

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        #if DEBUG
        return true
        #else
        return defaults.bool(forKey: enabledKey)
        #endif
    }

    static var diagnosticsFolder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MenuBarMijia/Diagnostics", isDirectory: true)
    }
}

@MainActor
@Observable
final class MiCameraProbeModel {
    var cameras: [MiCameraProbeCamera] = []
    var selection: String?
    var report = ""
    var savedPath: String?
    var isRunning = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored let display = MiCameraProbeDisplay()
    @ObservationIgnored private var listing = ""

    private var source: MiCloudCameraProbeSource? {
        let sessions = MiSessionStore.loadAccounts().map(\.session)
        return sessions.isEmpty ? nil : MiCloudCameraProbeSource(sessions: sessions)
    }

    func listCameras() {
        guard !isRunning else { return }
        guard let source else { report = "No signed-in Mi Home account. Sign in from Settings first."; return }
        isRunning = true
        task = Task {
            let start = Date()
            do {
                cameras = try await source.cameras()
                selection = selection ?? cameras.first?.id
                listing = "[ok] 1 list cameras (\(String(format: "%.2f", Date().timeIntervalSince(start))) s): \(cameras.count) camera(s)\n"
                    + cameras.map { "  - \($0.summary)" }.joined(separator: "\n")
            } catch {
                listing = "[FAIL] 1 list cameras: \(error is CancellationError ? "cancelled" : String(describing: error))"
            }
            report = listing
            isRunning = false
        }
    }

    func run(all: Bool) {
        guard !isRunning, let source else { return }
        let targets = all ? cameras : cameras.filter { $0.id == selection }
        guard !targets.isEmpty else { return }
        isRunning = true
        report = header() + listing
        task = Task {
            for camera in targets {
                guard !Task.isCancelled else { break }
                let dumpURL = UserDefaults.standard.bool(forKey: MiCameraProbeGate.dumpFramesKey)
                    ? MiCameraProbeGate.diagnosticsFolder?.appendingPathComponent("mi-camera-\(Self.stamp())-\(camera.did.suffix(4)).annexb") : nil
                if dumpURL != nil { try? Self.makeFolder() }
                display.begin(dumpURL: dumpURL)
                let runner = MiCameraProbeRunner(cloud: source, sink: display) { try MiCameraSocketLink(host: $0) }
                let result = await runner.run(camera)
                report += "\n\n" + result.text + (dumpURL.map { "\nraw dump: \($0.lastPathComponent)" } ?? "")
            }
            save()
            isRunning = false
        }
    }

    func cancel() { task?.cancel() }

    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }

    private func header() -> String {
        let info = Bundle.main.infoDictionary
        var machine = utsname()
        uname(&machine)
        let arch = withUnsafeBytes(of: &machine.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return "MenuBarHome Mi camera probe (ADR-0027 phase 0)\n"
            + "app=\(info?["CFBundleShortVersionString"] as? String ?? "dev") build=\(info?["CFBundleVersion"] as? String ?? "dev") "
            + "macOS=\(ProcessInfo.processInfo.operatingSystemVersionString) arch=\(arch) date=\(ISO8601DateFormatter().string(from: Date()))\n\n"
    }

    private func save() {
        guard let folder = MiCameraProbeGate.diagnosticsFolder else { return }
        let url = folder.appendingPathComponent("mi-camera-probe-\(Self.stamp()).txt")
        do {
            try Self.makeFolder()
            try Data(report.utf8).write(to: url, options: .atomic)
            savedPath = url.path
        } catch {
            savedPath = "save failed: \(error.localizedDescription)"
        }
    }

    private static func makeFolder() throws {
        guard let folder = MiCameraProbeGate.diagnosticsFolder else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

private struct ProbeVideoView: NSViewRepresentable {
    let display: MiCameraProbeDisplay

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        display.layer.frame = view.bounds
        display.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(display.layer)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct MiCameraProbeView: View {
    @Bindable var model: MiCameraProbeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Camera", selection: $model.selection) {
                    ForEach(model.cameras) { Text("\($0.name) · \($0.model)").tag(Optional($0.id)) }
                }
                Button("Refresh") { model.listCameras() }.disabled(model.isRunning)
            }
            HStack {
                Button("Probe selected") { model.run(all: false) }.disabled(model.isRunning || model.selection == nil)
                Button("Probe all in turn") { model.run(all: true) }.disabled(model.isRunning || model.cameras.isEmpty)
                Button("Cancel") { model.cancel() }.disabled(!model.isRunning)
                Spacer()
                Button("Copy report") { model.copy() }.disabled(model.report.isEmpty)
            }
            ProbeVideoView(display: model.display).frame(height: 180)
            ScrollView {
                Text(model.report).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let path = model.savedPath { Text("Saved: \(path)").font(.caption).textSelection(.enabled) }
        }
        .padding(12)
        .frame(minWidth: 560, minHeight: 520)
        .onAppear { if model.cameras.isEmpty { model.listCameras() } }
    }
}

@MainActor
final class MiCameraProbeWindowController: NSObject, NSWindowDelegate {
    static let shared = MiCameraProbeWindowController()
    private var window: NSWindow?
    private var model: MiCameraProbeModel?

    func show() {
        if window == nil {
            let model = MiCameraProbeModel()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 600),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Mi Camera Probe (developer)"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MiCameraProbeView(model: model))
            window.delegate = self
            window.center()
            self.window = window
            self.model = model
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model?.cancel()
        model = nil
        window = nil
    }
}
