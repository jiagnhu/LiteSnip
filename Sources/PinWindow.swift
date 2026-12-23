import AppKit
import CoreGraphics

@MainActor
final class PinWindow: NSPanel {
    private let cgImage: CGImage
    private let baseLogicalSize: CGSize
    private var zoomScale: CGFloat = 1.0
    private let imageView: NSImageView
    private var onCloseCallback: ((PinWindow) -> Void)?

    init(cgImage: CGImage, screenFrame: NSRect, onClose: @escaping (PinWindow) -> Void) {
        self.cgImage = cgImage
        self.baseLogicalSize = screenFrame.size
        self.onCloseCallback = onClose

        let nsImage = NSImage(cgImage: cgImage, size: screenFrame.size)
        self.imageView = NSImageView(frame: NSRect(origin: .zero, size: screenFrame.size))
        self.imageView.image = nsImage
        self.imageView.imageScaling = .scaleAxesIndependently
        self.imageView.autoresizingMask = [.width, .height]

        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = PinContentView(frame: NSRect(origin: .zero, size: screenFrame.size))
        container.owner = self
        container.wantsLayer = true
        container.layer?.borderWidth = 1.5
        container.layer?.borderColor = NSColor(calibratedRed: 0.10, green: 0.62, blue: 1.0, alpha: 0.85).cgColor
        container.layer?.cornerRadius = 3
        container.layer?.masksToBounds = true
        container.addSubview(imageView)
        contentView = container
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC
            dismissPin()
            return
        }
        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "c" {
                copyImage()
                return
            } else if key == "s" {
                saveImage()
                return
            } else if key == "w" {
                dismissPin()
                return
            }
        }
        super.keyDown(with: event)
    }

    func adjustZoom(delta: CGFloat) {
        let factor: CGFloat = delta > 0 ? 1.08 : 0.925
        let newScale = min(max(zoomScale * factor, 0.25), 4.0)
        applyZoom(newScale)
    }

    func resetZoom() {
        applyZoom(1.0)
    }

    private func applyZoom(_ newScale: CGFloat) {
        zoomScale = newScale
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let newWidth = max(40, round(baseLogicalSize.width * zoomScale))
        let newHeight = max(40, round(baseLogicalSize.height * zoomScale))
        let newFrame = NSRect(
            x: round(center.x - newWidth * 0.5),
            y: round(center.y - newHeight * 0.5),
            width: newWidth,
            height: newHeight
        )
        setFrame(newFrame, display: true)
    }

    @objc func copyImage() {
        ImageIOHelper.copyToClipboard(cgImage)
        ToastHUD.show("已复制贴图到剪贴板", on: screen)
    }

    @objc func saveImage() {
        ImageIOHelper.saveImage(cgImage)
    }

    @objc func runOCR() {
        let img = cgImage
        let targetScreen = screen
        Task {
            let text = await ScreenCaptureService.recognizeText(in: img)
            await MainActor.run {
                if text.isEmpty {
                    ToastHUD.show("未识别到文字", on: targetScreen)
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    ToastHUD.show("已识别并复制 \(text.count) 字", on: targetScreen)
                }
            }
        }
    }

    @objc func setOpacity100() { alphaValue = 1.0 }
    @objc func setOpacity85() { alphaValue = 0.85 }
    @objc func setOpacity65() { alphaValue = 0.65 }
    @objc func resetScaleAction() { resetZoom() }

    @objc func dismissPin() {
        orderOut(nil)
        close()
        let cb = onCloseCallback
        onCloseCallback = nil
        cb?(self)
    }

    func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "复制图片 (⌘C)", action: #selector(copyImage), keyEquivalent: "").target = self
        menu.addItem(withTitle: "识别文字 (OCR)", action: #selector(runOCR), keyEquivalent: "").target = self
        menu.addItem(withTitle: "保存图片 (⌘S)...", action: #selector(saveImage), keyEquivalent: "").target = self
        menu.addItem(.separator())

        let opacityItem = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        let opacityMenu = NSMenu()
        let o100 = opacityMenu.addItem(withTitle: "100%", action: #selector(setOpacity100), keyEquivalent: "")
        o100.target = self
        o100.state = alphaValue > 0.95 ? .on : .off
        let o85 = opacityMenu.addItem(withTitle: "85%", action: #selector(setOpacity85), keyEquivalent: "")
        o85.target = self
        o85.state = (alphaValue > 0.75 && alphaValue <= 0.95) ? .on : .off
        let o65 = opacityMenu.addItem(withTitle: "65%", action: #selector(setOpacity65), keyEquivalent: "")
        o65.target = self
        o65.state = alphaValue <= 0.75 ? .on : .off
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)

        menu.addItem(withTitle: "重置缩放 (1:1)", action: #selector(resetScaleAction), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "关闭贴图 (ESC / 双击)", action: #selector(dismissPin), keyEquivalent: "").target = self
        return menu
    }
}

private final class PinContentView: NSView {
    weak var owner: PinWindow?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            owner?.dismissPin()
            return
        }
        owner?.makeKeyAndOrderFront(nil)
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        if abs(delta) > 0.01 {
            owner?.adjustZoom(delta: delta)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        owner?.buildContextMenu()
    }
}
