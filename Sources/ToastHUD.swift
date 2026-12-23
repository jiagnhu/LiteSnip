import AppKit

@MainActor
final class ToastHUD {
    private static var activeWindow: NSPanel?
    private static var dismissWorkItem: DispatchWorkItem?

    static func show(_ message: String, on screen: NSScreen? = nil, duration: TimeInterval = 1.6) {
        dismissWorkItem?.cancel()
        activeWindow?.orderOut(nil)
        activeWindow = nil

        let targetScreen = screen ?? ScreenCaptureService.activeScreen()
        let label = NSTextField(labelWithString: message)
        label.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.sizeToFit()

        let padX: CGFloat = 18
        let padY: CGFloat = 10
        let width = max(120, label.frame.width + padX * 2)
        let height = label.frame.height + padY * 2

        let frame = NSRect(
            x: targetScreen.frame.midX - width * 0.5,
            y: targetScreen.frame.minY + 90,
            width: width,
            height: height
        )

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]

        let bg = NSView(frame: NSRect(origin: .zero, size: frame.size))
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.88).cgColor
        bg.layer?.cornerRadius = height * 0.5
        bg.layer?.borderWidth = 0.5
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor

        label.frame = NSRect(
            x: padX,
            y: padY,
            width: label.frame.width,
            height: label.frame.height
        )
        bg.addSubview(label)
        panel.contentView = bg
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        activeWindow = panel

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 1
        }

        let work = DispatchWorkItem {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                panel.animator().alphaValue = 0
            }, completionHandler: {
                Task { @MainActor in
                    panel.orderOut(nil)
                    if activeWindow === panel {
                        activeWindow = nil
                    }
                }
            })
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}
