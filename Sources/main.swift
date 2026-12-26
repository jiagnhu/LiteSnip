import AppKit
import CoreGraphics
import UniformTypeIdentifiers

enum ImageIOHelper {
    @MainActor
    static func copyToClipboard(_ cgImage: CGImage) {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let pb = NSPasteboard.general
        pb.clearContents()

        let item = NSPasteboardItem()
        if let pngData = rep.representation(using: .png, properties: [:]) {
            item.setData(pngData, forType: .png)
        }
        if let tiffData = rep.tiffRepresentation {
            item.setData(tiffData, forType: .tiff)
        }
        pb.writeObjects([item])
    }

    @MainActor
    @discardableResult
    static func saveImage(_ cgImage: CGImage) -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.title = "保存截图"
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        panel.nameFieldStringValue = "LiteSnip_\(formatter.string(from: Date())).png"

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            if let png = rep.representation(using: .png, properties: [:]) {
                do {
                    try png.write(to: url)
                    ToastHUD.show("已保存到 \(url.lastPathComponent)", duration: 1.0)
                    return true
                } catch {
                    ToastHUD.show("保存失败：\(error.localizedDescription)", duration: 1.4)
                }
            }
        }
        return false
    }
}

enum LaunchAgentHelper {
    static let label = "com.litesnip.app"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        if enabled {
            let daemonPath = "/Applications/LiteSnip.app/Contents/MacOS/LiteSnip"
            let dir = plistURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [daemonPath],
                "RunAtLoad": true,
                "KeepAlive": false,
                // Without this launchd throttles the daemon and the capture worker it spawns,
                // making the overlay several times slower to appear on a busy machine.
                "ProcessType": "Interactive"
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL)
            }
        } else {
            try? FileManager.default.removeItem(at: plistURL)
        }
    }
}

enum WorkerMode {
    case capture(daemonPid: pid_t?)
    case pin(path: String, frame: NSRect)

    static func parse(_ args: [String]) -> WorkerMode {
        if let pinIdx = args.firstIndex(of: "--pin"), args.count >= pinIdx + 6 {
            let path = args[pinIdx + 1]
            let x = Double(args[pinIdx + 2]) ?? 200
            let y = Double(args[pinIdx + 3]) ?? 200
            let w = Double(args[pinIdx + 4]) ?? 300
            let h = Double(args[pinIdx + 5]) ?? 200
            return .pin(path: path, frame: NSRect(x: x, y: y, width: w, height: h))
        }
        if let pidIdx = args.firstIndex(of: "--daemon-pid"), args.count > pidIdx + 1,
           let pid = Int32(args[pidIdx + 1]) {
            return .capture(daemonPid: pid)
        }
        return .capture(daemonPid: nil)
    }
}

@MainActor
final class WorkerDelegate: NSObject, NSApplicationDelegate {
    private let mode: WorkerMode
    private let captureTask: Task<CapturedFrame, Error>?
    private var daemonPid: pid_t?
    private var activeOverlay: CaptureOverlayWindow?
    private var pinWindow: PinWindow?

    init(mode: WorkerMode, captureTask: Task<CapturedFrame, Error>?) {
        self.mode = mode
        self.captureTask = captureTask
        if case let .capture(pid) = mode {
            self.daemonPid = pid
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        switch mode {
        case .capture:
            runCapture()
        case let .pin(path, frame):
            runPin(path: path, frame: frame)
        }
    }

    // MARK: - Ephemeral Capture Mode

    private func runCapture() {
        Task { @MainActor [weak self] in
            guard let self, let captureTask = self.captureTask else { return }
            do {
                let captured = try ScreenCaptureService.resolveDisplay(for: try await captureTask.value)
                let overlay = CaptureOverlayWindow(
                    captured: captured,
                    settingsMenuProvider: { [weak self] in
                        self?.buildSettingsMenu() ?? NSMenu()
                    },
                    onFinish: { [weak self] result in
                        self?.handleCaptureResult(result)
                    }
                )
                self.activeOverlay = overlay
                overlay.showAndActivate()
            } catch ScreenCaptureError.permissionDenied {
                self.showPermissionAlertAndExit()
            } catch {
                if !ScreenCaptureService.hasPermission() {
                    self.showPermissionAlertAndExit()
                } else {
                    ToastHUD.show(error.localizedDescription, duration: 1.4)
                    self.exitAfter(1.6)
                }
            }
        }
    }

    private func handleCaptureResult(_ result: CaptureActionResult) {
        activeOverlay?.tearDown()
        activeOverlay = nil

        switch result {
        case .cancel:
            exitNow()

        case let .copy(image, screen):
            ImageIOHelper.copyToClipboard(image)
            ToastHUD.show("已复制到剪贴板", on: screen, duration: 0.75)
            exitAfter(0.95)

        case let .save(image, _):
            DispatchQueue.main.async { [weak self] in
                let saved = ImageIOHelper.saveImage(image)
                if saved {
                    self?.exitAfter(1.1)
                } else {
                    self?.exitNow()
                }
            }

        case let .pin(image, screenFrame, _):
            spawnDetachedPinProcess(image: image, frame: screenFrame)
            exitNow()

        case let .ocr(image, screen):
            ToastHUD.show("正在识别文字…", on: screen, duration: 0.9)
            Task { @MainActor [weak self] in
                let text = await ScreenCaptureService.recognizeText(in: image)
                if text.isEmpty {
                    ToastHUD.show("未识别到文字", on: screen, duration: 1.0)
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    ToastHUD.show("已识别并复制 \(text.count) 字", on: screen, duration: 1.1)
                }
                self?.exitAfter(1.3)
            }
        }
    }

    private func spawnDetachedPinProcess(image: CGImage, frame: NSRect) {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let tmpPath = "/tmp/litesnip_pin_\(UUID().uuidString).png"
        let tmpURL = URL(fileURLWithPath: tmpPath)
        do {
            try png.write(to: tmpURL)
        } catch {
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        proc.arguments = [
            "--pin",
            tmpPath,
            String(format: "%.1f", frame.origin.x),
            String(format: "%.1f", frame.origin.y),
            String(format: "%.1f", frame.size.width),
            String(format: "%.1f", frame.size.height)
        ]
        try? proc.run()
    }

    // MARK: - Detached Pin Mode (zero ScreenCaptureKit / Vision overhead)

    private func runPin(path: String, frame: NSRect) {
        let url = URL(fileURLWithPath: path)
        defer { try? FileManager.default.removeItem(at: url) }

        guard let data = try? Data(contentsOf: url),
              let rep = NSBitmapImageRep(data: data),
              let cgImage = rep.cgImage else {
            exitNow()
            return
        }

        let win = PinWindow(cgImage: cgImage, screenFrame: frame) { [weak self] _ in
            self?.pinWindow = nil
            self?.exitNow()
        }
        pinWindow = win
        win.orderFrontRegardless()
    }

    // MARK: - Settings Popover Menu (shown from toolbar gear icon)

    private func buildSettingsMenu() -> NSMenu {
        let menu = NSMenu()
        let current = HotKeyPreset.loadCurrent()

        let header = NSMenuItem(title: "截图快捷键（即时生效）", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        for (idx, preset) in HotKeyPreset.allCases.enumerated() {
            let item = NSMenuItem(title: preset.title, action: #selector(selectHotkeyPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.state = (preset == current) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let launchItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = LaunchAgentHelper.isEnabled ? .on : .off
        menu.addItem(launchItem)

        menu.addItem(.separator())

        let quitDaemon = NSMenuItem(title: "退出 LiteSnip 常驻后台", action: #selector(quitDaemonAndSelf), keyEquivalent: "")
        quitDaemon.target = self
        menu.addItem(quitDaemon)
        return menu
    }

    @objc private func selectHotkeyPreset(_ sender: NSMenuItem) {
        let preset = HotKeyPreset.allCases[sender.tag]
        HotKeyPreset.save(preset, daemonPid: daemonPid)
        ToastHUD.show("快捷键已切换为 \(preset.shortLabel)", duration: 1.4)
    }

    @objc private func toggleLaunchAtLogin() {
        let next = !LaunchAgentHelper.isEnabled
        LaunchAgentHelper.setEnabled(next)
        ToastHUD.show(next ? "已开启开机自启" : "已关闭开机自启", duration: 1.4)
    }

    @objc private func quitDaemonAndSelf() {
        if let pid = daemonPid, pid > 1 {
            kill(pid, SIGTERM)
        }
        exitNow()
    }

    private func showPermissionAlertAndExit() {
        ScreenCaptureService.requestPermission()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要“录屏与系统录音”权限"
        alert.informativeText = "请在“系统设置 → 隐私与安全性 → 录屏与系统录音”中勾选 LiteSnip，勾选后直接按快捷键即可截图。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            ScreenCaptureService.openScreenRecordingSettings()
        }
        exitNow()
    }

    private func exitAfter(_ seconds: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.exitNow()
        }
    }

    private func exitNow() {
        NSApp.terminate(nil)
    }
}

MainActor.assumeIsolated {
    let mode = WorkerMode.parse(CommandLine.arguments)
    // Capture in parallel with AppKit startup instead of after it.
    var captureTask: Task<CapturedFrame, Error>?
    if case .capture = mode {
        captureTask = ScreenCaptureService.beginCapture()
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = WorkerDelegate(mode: mode, captureTask: captureTask)
    app.delegate = delegate
    app.run()
}
