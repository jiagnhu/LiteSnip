import AppKit
import CoreGraphics

enum CaptureActionResult {
    case copy(CGImage, NSScreen)
    case save(CGImage, NSScreen)
    case pin(CGImage, NSRect, NSScreen)
    case ocr(CGImage, NSScreen)
    case cancel
}

@MainActor
final class CaptureOverlayWindow: NSWindow {
    private let overlayView: CaptureCanvasView

    init(
        captured: CapturedDisplay,
        settingsMenuProvider: @escaping () -> NSMenu,
        onFinish: @escaping (CaptureActionResult) -> Void
    ) {
        self.overlayView = CaptureCanvasView(
            captured: captured,
            settingsMenuProvider: settingsMenuProvider,
            onFinish: onFinish
        )
        super.init(
            contentRect: captured.screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        level = .screenSaver
        backgroundColor = .clear
        isOpaque = true
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isReleasedWhenClosed = false
        // Skip AppKit's ~200 ms zoom-in so the frozen frame appears instantly.
        animationBehavior = .none

        contentView = overlayView
        setFrame(captured.screen.frame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func showAndActivate() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(overlayView)
    }

    func tearDown() {
        orderOut(nil)
        contentView = nil
        close()
    }
}

private enum ResizeHandle: CaseIterable {
    case topLeft, top, topRight
    case left, right
    case bottomLeft, bottom, bottomRight
}

private enum DragMode {
    case none
    case creatingSelection(anchor: CGPoint)
    case movingSelection(startPoint: CGPoint, originalRect: CGRect)
    case resizing(handle: ResizeHandle, startPoint: CGPoint, originalRect: CGRect)
    case drawing
}

/// Click-through view hosting a GPU-composited layer.
@MainActor
private final class LayerHostView: NSView {
    init(frame: NSRect, hosting hosted: CALayer) {
        super.init(frame: frame)
        layer = hosted
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Click-through transparent view for the vector content above the screenshot (annotations, border, badge, hint).
@MainActor
private final class ForegroundView: NSView {
    var onDraw: ((CGContext) -> Void)?

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        onDraw?(ctx)
    }
}

/// Toolbar button that reports hover immediately. System tooltips are delayed and their window
/// sits below the screen-saver-level overlay, so they are not usable here.
@MainActor
private final class HoverButton: NSButton {
    var onHover: ((HoverButton, Bool) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { onHover?(self, true) }
    override func mouseExited(with event: NSEvent) { onHover?(self, false) }
}

/// Click-through text bubble shown next to the hovered toolbar button.
@MainActor
private final class HintBubble: NSView {
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 0.95).cgColor
        layer?.cornerRadius = 6
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .white
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setText(_ text: String) {
        label.stringValue = text
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: 9, y: 5))
        setFrameSize(NSSize(width: ceil(label.frame.width) + 18, height: ceil(label.frame.height) + 10))
    }
}

@MainActor
private final class CaptureCanvasView: NSView, NSTextFieldDelegate {
    private let captured: CapturedDisplay
    private let settingsMenuProvider: () -> NSMenu
    private let onFinish: (CaptureActionResult) -> Void

    private let dimLayer = CAShapeLayer()
    private let foregroundView: ForegroundView

    private var selectionRect: CGRect?
    private var dragMode: DragMode = .none

    private var currentTool: DrawTool = .none
    private var currentColor: NSColor = NSColor(calibratedRed: 1.0, green: 0.23, blue: 0.19, alpha: 1.0)
    private var currentStroke: StrokeWidthPreset = .medium

    private var annotations: [AnnotationItem] = []
    private var activeDraft: AnnotationItem?
    private var draftStart: CGPoint = .zero
    private var draftPoints: [CGPoint] = []
    private var mosaicCache: [Int: CGImage] = [:]

    private var activeTextField: NSTextField?
    private var activeTextOrigin: CGPoint = .zero

    private lazy var mainToolbar: NSView = buildMainToolbar()
    private lazy var styleSubbar: NSView = buildStyleSubbar()
    private var toolButtons: [DrawTool: NSButton] = [:]
    private var colorButtons: [(NSColor, NSButton)] = []
    private var strokeButtons: [StrokeWidthPreset: NSButton] = [:]
    private var undoButton: NSButton?
    private lazy var hintBubble = HintBubble()

    private let paletteColors: [NSColor] = [
        NSColor(calibratedRed: 1.00, green: 0.23, blue: 0.19, alpha: 1.0), // Red
        NSColor(calibratedRed: 1.00, green: 0.80, blue: 0.00, alpha: 1.0), // Yellow
        NSColor(calibratedRed: 0.20, green: 0.78, blue: 0.35, alpha: 1.0), // Green
        NSColor(calibratedRed: 0.04, green: 0.52, blue: 1.00, alpha: 1.0), // Blue
        NSColor(calibratedWhite: 1.00, alpha: 1.0),                        // White
        NSColor(calibratedWhite: 0.12, alpha: 1.0)                         // Black
    ]

    init(
        captured: CapturedDisplay,
        settingsMenuProvider: @escaping () -> NSMenu,
        onFinish: @escaping (CaptureActionResult) -> Void
    ) {
        self.captured = captured
        self.settingsMenuProvider = settingsMenuProvider
        self.onFinish = onFinish
        let frame = NSRect(origin: .zero, size: captured.screen.frame.size)
        self.foregroundView = ForegroundView(frame: frame)
        super.init(frame: frame)
        wantsLayer = true

        // The screenshot and dim mask are composited by the GPU. Rasterising them on the CPU in
        // draw(_:) costs hundreds of milliseconds per full-screen frame.
        let imageLayer = CALayer()
        imageLayer.contents = captured.cgImage
        imageLayer.contentsScale = captured.scale
        imageLayer.contentsGravity = .resize
        imageLayer.isOpaque = true

        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.42).cgColor
        dimLayer.fillRule = .evenOdd
        dimLayer.contentsScale = captured.scale

        addSubview(LayerHostView(frame: frame, hosting: imageLayer))
        addSubview(LayerHostView(frame: frame, hosting: dimLayer))
        addSubview(foregroundView)
        foregroundView.onDraw = { [weak self] ctx in self?.drawForeground(in: ctx) }
        refresh()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Drawing

    /// Updates the dim mask and schedules a redraw of the vector content.
    private func refresh() {
        let path = CGMutablePath()
        path.addRect(bounds)
        if let sel = selectionRect?.standardized, sel.width > 0.5, sel.height > 0.5 {
            path.addRect(sel)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.path = path
        CATransaction.commit()
        foregroundView.needsDisplay = true
    }

    private func drawForeground(in ctx: CGContext) {
        ctx.interpolationQuality = .high

        // 1. Draw committed & draft annotations clipped inside selection
        if let sel = selectionRect?.standardized, sel.width > 1, sel.height > 1 {
            ctx.saveGState()
            ctx.clip(to: sel)
            for item in annotations {
                AnnotationRenderer.draw(item, in: ctx, sourceImage: captured.cgImage, viewSize: bounds.size, mosaicImageCache: &mosaicCache)
            }
            if let draft = activeDraft {
                AnnotationRenderer.draw(draft, in: ctx, sourceImage: captured.cgImage, viewSize: bounds.size, mosaicImageCache: &mosaicCache)
            }
            ctx.restoreGState()

            // 2. Selection border & handles
            ctx.saveGState()
            ctx.setStrokeColor(NSColor(calibratedRed: 0.10, green: 0.62, blue: 1.0, alpha: 1.0).cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(sel)

            if currentTool == .none {
                for handle in ResizeHandle.allCases {
                    let hRect = rectForHandle(handle, in: sel)
                    ctx.setFillColor(NSColor.white.cgColor)
                    ctx.fillEllipse(in: hRect)
                    ctx.setStrokeColor(NSColor(calibratedRed: 0.10, green: 0.62, blue: 1.0, alpha: 1.0).cgColor)
                    ctx.setLineWidth(1.2)
                    ctx.strokeEllipse(in: hRect)
                }
            }
            ctx.restoreGState()

            // 3. Pixel size badge above selection
            drawSizeBadge(for: sel, in: ctx)
        } else {
            drawInitialHint(in: ctx)
        }
    }

    private func drawInitialHint(in ctx: CGContext) {
        let text = "拖拽框选截图区域 · ESC 取消" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95)
        ]
        let textSize = text.size(withAttributes: attrs)
        let padX: CGFloat = 16
        let padY: CGFloat = 8
        let pillRect = CGRect(
            x: bounds.midX - (textSize.width + padX * 2) * 0.5,
            y: bounds.maxY - 66,
            width: textSize.width + padX * 2,
            height: textSize.height + padY * 2
        )
        ctx.saveGState()
        let pill = CGPath(roundedRect: pillRect, cornerWidth: pillRect.height * 0.5, cornerHeight: pillRect.height * 0.5, transform: nil)
        ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.78).cgColor)
        ctx.addPath(pill)
        ctx.fillPath()
        ctx.restoreGState()
        text.draw(at: CGPoint(x: pillRect.minX + padX, y: pillRect.minY + padY), withAttributes: attrs)
    }

    private func drawSizeBadge(for sel: CGRect, in ctx: CGContext) {
        let pw = Int(round(sel.width * captured.scale))
        let ph = Int(round(sel.height * captured.scale))
        let label = "\(pw) × \(ph)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let sz = label.size(withAttributes: attrs)
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let badgeW = sz.width + padX * 2
        let badgeH = sz.height + padY * 2

        var bx = sel.minX
        var by = sel.maxY + 6
        if by + badgeH > bounds.maxY - 6 {
            by = sel.maxY - badgeH - 6
            bx = sel.minX + 6
        }
        bx = min(max(bx, 6), bounds.maxX - badgeW - 6)

        let badgeRect = CGRect(x: bx, y: by, width: badgeW, height: badgeH)
        ctx.saveGState()
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.80).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        label.draw(at: CGPoint(x: badgeRect.minX + padX, y: badgeRect.minY + padY), withAttributes: attrs)
    }

    private func rectForHandle(_ handle: ResizeHandle, in sel: CGRect) -> CGRect {
        let r: CGFloat = 4.0
        let cx: CGFloat
        let cy: CGFloat
        switch handle {
        case .topLeft: cx = sel.minX; cy = sel.maxY
        case .top: cx = sel.midX; cy = sel.maxY
        case .topRight: cx = sel.maxX; cy = sel.maxY
        case .left: cx = sel.minX; cy = sel.midY
        case .right: cx = sel.maxX; cy = sel.midY
        case .bottomLeft: cx = sel.minX; cy = sel.minY
        case .bottom: cx = sel.midX; cy = sel.minY
        case .bottomRight: cx = sel.maxX; cy = sel.minY
        }
        return CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
    }

    private func hitTestHandle(at point: CGPoint, in sel: CGRect) -> ResizeHandle? {
        for handle in ResizeHandle.allCases {
            if rectForHandle(handle, in: sel).insetBy(dx: -5, dy: -5).contains(point) {
                return handle
            }
        }
        return nil
    }

    // MARK: - Mouse & Keyboard

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let sel = selectionRect?.standardized {
            if currentTool != .none, sel.contains(pt) {
                NSCursor.crosshair.set()
                return
            }
            if let handle = hitTestHandle(at: pt, in: sel) {
                cursorForHandle(handle).set()
                return
            }
            if sel.contains(pt) {
                NSCursor.openHand.set()
                return
            }
        }
        NSCursor.crosshair.set()
    }

    private func cursorForHandle(_ handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        default: return .crosshair
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)

        if activeTextField != nil {
            commitActiveTextField()
        }

        // Ignore clicks landing inside toolbars (their buttons handle them)
        if !mainToolbar.isHidden, mainToolbar.frame.contains(pt) { return }
        if !styleSubbar.isHidden, styleSubbar.frame.contains(pt) { return }

        guard let sel = selectionRect?.standardized, sel.width >= 4, sel.height >= 4 else {
            hideToolbars()
            selectionRect = CGRect(origin: pt, size: .zero)
            dragMode = .creatingSelection(anchor: pt)
            refresh()
            return
        }

        // Double-click inside selection with no drawing tool -> quick copy (WeChat style)
        if currentTool == .none, event.clickCount == 2, sel.contains(pt) {
            triggerCopy()
            return
        }

        if currentTool != .none {
            guard sel.contains(pt) else { return }
            if currentTool == .text {
                beginTextEditing(at: pt)
                return
            }
            dragMode = .drawing
            draftStart = pt
            draftPoints = [pt]
            updateActiveDraft(to: pt)
            refresh()
            return
        }

        if let handle = hitTestHandle(at: pt, in: sel) {
            hideToolbars()
            dragMode = .resizing(handle: handle, startPoint: pt, originalRect: sel)
            return
        }

        if sel.contains(pt) {
            hideToolbars()
            dragMode = .movingSelection(startPoint: pt, originalRect: sel)
            NSCursor.closedHand.set()
            return
        }

        // Clicking outside selection with no annotations starts a fresh selection
        if annotations.isEmpty {
            hideToolbars()
            selectionRect = CGRect(origin: pt, size: .zero)
            dragMode = .creatingSelection(anchor: pt)
            refresh()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let rawPt = convert(event.locationInWindow, from: nil)
        let pt = CGPoint(
            x: min(max(rawPt.x, 0), bounds.width),
            y: min(max(rawPt.y, 0), bounds.height)
        )

        switch dragMode {
        case .none:
            break

        case let .creatingSelection(anchor):
            selectionRect = CGRect(
                x: min(anchor.x, pt.x),
                y: min(anchor.y, pt.y),
                width: abs(pt.x - anchor.x),
                height: abs(pt.y - anchor.y)
            )
            refresh()

        case let .movingSelection(startPoint, originalRect):
            let dx = pt.x - startPoint.x
            let dy = pt.y - startPoint.y
            let newX = min(max(originalRect.minX + dx, 0), bounds.width - originalRect.width)
            let newY = min(max(originalRect.minY + dy, 0), bounds.height - originalRect.height)
            selectionRect = CGRect(x: newX, y: newY, width: originalRect.width, height: originalRect.height)
            refresh()

        case let .resizing(handle, startPoint, orig):
            let dx = pt.x - startPoint.x
            let dy = pt.y - startPoint.y
            var minX = orig.minX
            var maxX = orig.maxX
            var minY = orig.minY
            var maxY = orig.maxY

            switch handle {
            case .topLeft: minX += dx; maxY += dy
            case .top: maxY += dy
            case .topRight: maxX += dx; maxY += dy
            case .left: minX += dx
            case .right: maxX += dx
            case .bottomLeft: minX += dx; minY += dy
            case .bottom: minY += dy
            case .bottomRight: maxX += dx; minY += dy
            }

            let rect = CGRect(
                x: min(minX, maxX),
                y: min(minY, maxY),
                width: max(8, abs(maxX - minX)),
                height: max(8, abs(maxY - minY))
            ).intersection(bounds)
            selectionRect = rect
            refresh()

        case .drawing:
            let clamped: CGPoint
            if let sel = selectionRect?.standardized {
                clamped = CGPoint(
                    x: min(max(pt.x, sel.minX), sel.maxX),
                    y: min(max(pt.y, sel.minY), sel.maxY)
                )
            } else {
                clamped = pt
            }
            if currentTool == .pen || currentTool == .mosaic {
                if let last = draftPoints.last, hypot(clamped.x - last.x, clamped.y - last.y) >= 2.0 {
                    draftPoints.append(clamped)
                }
            }
            updateActiveDraft(to: clamped)
            refresh()
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch dragMode {
        case .creatingSelection, .movingSelection, .resizing:
            if let sel = selectionRect?.standardized, sel.width >= 6, sel.height >= 6 {
                selectionRect = sel
                layoutToolbars(for: sel)
            } else {
                selectionRect = nil
                hideToolbars()
            }
            NSCursor.arrow.set()

        case .drawing:
            if let draft = activeDraft {
                annotations.append(draft)
                activeDraft = nil
                updateToolbarVisualState()
            }
            draftPoints.removeAll()

        case .none:
            break
        }
        dragMode = .none
        refresh()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC
            if activeTextField != nil {
                cancelActiveTextField()
            } else {
                onFinish(.cancel)
            }
            return
        }

        if event.keyCode == 36 || event.keyCode == 76 { // Return / Numpad Enter
            if activeTextField != nil {
                commitActiveTextField()
            } else if selectionRect != nil {
                triggerCopy()
            }
            return
        }

        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z":
                undoLastAnnotation()
                return
            case "c":
                if selectionRect != nil { triggerCopy() }
                return
            case "s":
                if selectionRect != nil { triggerSave() }
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    // MARK: - Draft & Text Editing

    private func updateActiveDraft(to endPoint: CGPoint) {
        switch currentTool {
        case .rect:
            let rect = CGRect(
                x: min(draftStart.x, endPoint.x),
                y: min(draftStart.y, endPoint.y),
                width: abs(endPoint.x - draftStart.x),
                height: abs(endPoint.y - draftStart.y)
            )
            activeDraft = .rectangle(rect: rect, color: currentColor, lineWidth: currentStroke.rawValue)

        case .arrow:
            activeDraft = .arrow(start: draftStart, end: endPoint, color: currentColor, lineWidth: currentStroke.rawValue)

        case .pen:
            activeDraft = .pen(points: draftPoints, color: currentColor, lineWidth: currentStroke.rawValue)

        case .mosaic:
            let radius = currentStroke.mosaicBlockSize * 0.85
            activeDraft = .mosaic(points: draftPoints, brushRadius: radius, blockSize: currentStroke.mosaicBlockSize)

        case .none, .text:
            activeDraft = nil
        }
    }

    private func beginTextEditing(at point: CGPoint) {
        commitActiveTextField()
        let fontSize = currentStroke.fontSize
        let fieldHeight = fontSize + 12
        let fieldWidth: CGFloat = 240
        let maxW = max(80, (selectionRect?.maxX ?? bounds.maxX) - point.x - 4)
        let origin = CGPoint(x: point.x, y: point.y - fieldHeight * 0.5)
        activeTextOrigin = CGPoint(x: origin.x + 2, y: origin.y + 4)

        let field = NSTextField(frame: CGRect(x: origin.x, y: origin.y, width: min(fieldWidth, maxW), height: fieldHeight))
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        field.textColor = currentColor
        field.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        field.isBordered = true
        field.isBezeled = false
        field.focusRingType = .none
        field.wantsLayer = true
        field.layer?.borderWidth = 1
        field.layer?.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor
        field.layer?.cornerRadius = 4
        field.placeholderString = "输入文字，回车确认"
        field.delegate = self
        addSubview(field)
        window?.makeFirstResponder(field)
        activeTextField = field
    }

    private func commitActiveTextField() {
        guard let field = activeTextField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.removeFromSuperview()
        activeTextField = nil
        window?.makeFirstResponder(self)
        if !text.isEmpty {
            annotations.append(.text(origin: activeTextOrigin, content: text, color: currentColor, fontSize: currentStroke.fontSize))
            updateToolbarVisualState()
            refresh()
        }
    }

    private func cancelActiveTextField() {
        activeTextField?.removeFromSuperview()
        activeTextField = nil
        window?.makeFirstResponder(self)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitActiveTextField()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelActiveTextField()
            return true
        }
        return false
    }

    // MARK: - Toolbars (WeChat Style)

    private func buildMainToolbar() -> NSView {
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 0.94).cgColor
        bar.layer?.cornerRadius = 9
        bar.layer?.borderWidth = 0.75
        bar.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        bar.isHidden = true

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor)
        ])

        let tools: [(DrawTool, String, String)] = [
            (.rect, "rectangle", "矩形"),
            (.arrow, "arrow.up.right", "箭头"),
            (.pen, "pencil.and.scribble", "画笔"),
            (.mosaic, "checkerboard.rectangle", "马赛克（涂抹打码）"),
            (.text, "textformat", "文字标注")
        ]

        for (tool, symbol, tip) in tools {
            let btn = makeIconButton(symbol: symbol, tooltip: tip, tint: .white)
            btn.tag = DrawTool.allCases.firstIndex(of: tool) ?? 0
            btn.target = self
            btn.action = #selector(selectToolClicked(_:))
            toolButtons[tool] = btn
            stack.addArrangedSubview(btn)
        }

        let undo = makeIconButton(symbol: "arrow.uturn.backward", tooltip: "撤销 (⌘Z)", tint: .white)
        undo.target = self
        undo.action = #selector(undoClicked)
        undoButton = undo
        stack.addArrangedSubview(undo)

        stack.addArrangedSubview(makeSeparator())

        let ocrBtn = makeIconButton(symbol: "text.viewfinder", tooltip: "识别文字 (OCR)", tint: .white)
        ocrBtn.target = self
        ocrBtn.action = #selector(ocrClicked)
        stack.addArrangedSubview(ocrBtn)

        let pinBtn = makeIconButton(symbol: "pin", tooltip: "贴图置顶", tint: .white)
        pinBtn.target = self
        pinBtn.action = #selector(pinClicked)
        stack.addArrangedSubview(pinBtn)

        let saveBtn = makeIconButton(symbol: "square.and.arrow.down", tooltip: "保存图片 (⌘S)", tint: .white)
        saveBtn.target = self
        saveBtn.action = #selector(saveClicked)
        stack.addArrangedSubview(saveBtn)

        let settingsBtn = makeIconButton(symbol: "gearshape", tooltip: "快捷键与设置", tint: NSColor.white.withAlphaComponent(0.85))
        settingsBtn.target = self
        settingsBtn.action = #selector(settingsClicked(_:))
        stack.addArrangedSubview(settingsBtn)

        stack.addArrangedSubview(makeSeparator())

        let cancelBtn = makeIconButton(symbol: "xmark", tooltip: "取消 (ESC)", tint: NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.40, alpha: 1.0))
        cancelBtn.target = self
        cancelBtn.action = #selector(cancelClicked)
        stack.addArrangedSubview(cancelBtn)

        let doneBtn = makeIconButton(symbol: "checkmark", tooltip: "复制并完成 (Enter)", tint: NSColor(calibratedRed: 0.25, green: 0.88, blue: 0.45, alpha: 1.0))
        doneBtn.target = self
        doneBtn.action = #selector(copyClicked)
        stack.addArrangedSubview(doneBtn)

        addSubview(bar)
        return bar
    }

    private func buildStyleSubbar() -> NSView {
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 0.92).cgColor
        bar.layer?.cornerRadius = 8
        bar.layer?.borderWidth = 0.75
        bar.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        bar.isHidden = true

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor)
        ])

        for (idx, preset) in StrokeWidthPreset.allCases.enumerated() {
            let btn = NSButton(title: preset.label, target: self, action: #selector(strokeClicked(_:)))
            btn.isBordered = false
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 5
            btn.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            btn.tag = idx
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: 24),
                btn.heightAnchor.constraint(equalToConstant: 22)
            ])
            strokeButtons[preset] = btn
            stack.addArrangedSubview(btn)
        }

        stack.addArrangedSubview(makeSeparator())

        for (idx, color) in paletteColors.enumerated() {
            let btn = NSButton(title: "", target: self, action: #selector(colorClicked(_:)))
            btn.isBordered = false
            btn.wantsLayer = true
            btn.layer?.backgroundColor = color.cgColor
            btn.layer?.cornerRadius = 8
            btn.tag = idx
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: 16),
                btn.heightAnchor.constraint(equalToConstant: 16)
            ])
            colorButtons.append((color, btn))
            stack.addArrangedSubview(btn)
        }

        addSubview(bar)
        return bar
    }

    private func makeIconButton(symbol: String, tooltip: String, tint: NSColor) -> NSButton {
        let btn = HoverButton(frame: .zero)
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.setAccessibilityLabel(tooltip)
        btn.onHover = { [weak self] button, inside in
            if inside {
                self?.showHint(tooltip, for: button)
            } else {
                self?.hintBubble.removeFromSuperview()
            }
        }
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            btn.image = img.withSymbolConfiguration(config)
            btn.contentTintColor = tint
        } else {
            btn.title = String(tooltip.prefix(1))
        }
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 30),
            btn.heightAnchor.constraint(equalToConstant: 28)
        ])
        return btn
    }

    private func makeSeparator() -> NSView {
        let sep = NSView()
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        sep.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sep.widthAnchor.constraint(equalToConstant: 1),
            sep.heightAnchor.constraint(equalToConstant: 18)
        ])
        return sep
    }

    private func showHint(_ text: String, for button: NSView) {
        hintBubble.setText(text)
        let size = hintBubble.frame.size
        let gap: CGFloat = 6
        let margin: CGFloat = 8
        let x = button.convert(button.bounds, to: self).midX - size.width * 0.5

        // Sit on the side of the toolbar that the style subbar does not occupy.
        let above = mainToolbar.frame.maxY + gap
        let below = mainToolbar.frame.minY - gap - size.height
        let subbarAbove = !styleSubbar.isHidden && styleSubbar.frame.minY > mainToolbar.frame.minY
        var y = subbarAbove ? below : above
        if y + size.height > bounds.height - margin { y = below }
        if y < margin { y = above }

        hintBubble.setFrameOrigin(NSPoint(
            x: round(min(max(x, margin), bounds.width - size.width - margin)),
            y: round(y)
        ))
        addSubview(hintBubble) // Re-adding keeps it in front of the lazily created toolbars.
    }

    private func layoutToolbars(for sel: CGRect) {
        hintBubble.removeFromSuperview()
        mainToolbar.isHidden = false
        mainToolbar.layoutSubtreeIfNeeded()
        let barSize = mainToolbar.fittingSize
        let margin: CGFloat = 8

        var x = sel.maxX - barSize.width
        x = min(max(x, margin), bounds.width - barSize.width - margin)

        var y = sel.minY - barSize.height - margin
        var placedAbove = false
        if y < margin {
            y = sel.maxY + margin
            placedAbove = true
            if y + barSize.height > bounds.height - margin {
                y = sel.minY + margin
                placedAbove = false
            }
        }
        mainToolbar.frame = CGRect(x: round(x), y: round(y), width: barSize.width, height: barSize.height)

        if currentTool != .none {
            styleSubbar.isHidden = false
            styleSubbar.layoutSubtreeIfNeeded()
            let subSize = styleSubbar.fittingSize
            let sx = min(max(x, margin), bounds.width - subSize.width - margin)
            var sy = placedAbove ? (mainToolbar.frame.maxY + 6) : (mainToolbar.frame.minY - subSize.height - 6)
            if sy < margin {
                sy = mainToolbar.frame.maxY + 6
            } else if sy + subSize.height > bounds.height - margin {
                sy = mainToolbar.frame.minY - subSize.height - 6
            }
            styleSubbar.frame = CGRect(x: round(sx), y: round(sy), width: subSize.width, height: subSize.height)
        } else {
            styleSubbar.isHidden = true
        }

        updateToolbarVisualState()
    }

    private func hideToolbars() {
        hintBubble.removeFromSuperview()
        mainToolbar.isHidden = true
        styleSubbar.isHidden = true
    }

    private func updateToolbarVisualState() {
        for (tool, btn) in toolButtons {
            let active = (tool == currentTool)
            btn.layer?.backgroundColor = active
                ? NSColor(calibratedRed: 0.10, green: 0.62, blue: 1.0, alpha: 0.90).cgColor
                : NSColor.clear.cgColor
        }
        undoButton?.isEnabled = !annotations.isEmpty
        undoButton?.alphaValue = annotations.isEmpty ? 0.35 : 1.0

        for (preset, btn) in strokeButtons {
            let active = (preset == currentStroke)
            btn.layer?.backgroundColor = active
                ? NSColor(calibratedRed: 0.10, green: 0.62, blue: 1.0, alpha: 0.90).cgColor
                : NSColor.clear.cgColor
            btn.contentTintColor = .white
            btn.attributedTitle = NSAttributedString(
                string: preset.label,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: active ? .bold : .regular),
                    .foregroundColor: NSColor.white
                ]
            )
        }

        for (color, btn) in colorButtons {
            let active = (color == currentColor)
            btn.layer?.borderWidth = active ? 2.2 : 0.8
            btn.layer?.borderColor = active
                ? NSColor(calibratedRed: 0.10, green: 0.72, blue: 1.0, alpha: 1.0).cgColor
                : NSColor.white.withAlphaComponent(0.35).cgColor
        }
    }

    // MARK: - Actions

    @objc private func selectToolClicked(_ sender: NSButton) {
        commitActiveTextField()
        let picked = DrawTool.allCases[sender.tag]
        currentTool = (currentTool == picked) ? .none : picked
        if let sel = selectionRect?.standardized {
            layoutToolbars(for: sel)
        }
        refresh()
    }

    @objc private func strokeClicked(_ sender: NSButton) {
        currentStroke = StrokeWidthPreset.allCases[sender.tag]
        updateToolbarVisualState()
    }

    @objc private func colorClicked(_ sender: NSButton) {
        currentColor = paletteColors[sender.tag]
        activeTextField?.textColor = currentColor
        updateToolbarVisualState()
    }

    @objc private func undoClicked() {
        undoLastAnnotation()
    }

    private func undoLastAnnotation() {
        guard !annotations.isEmpty else { return }
        annotations.removeLast()
        updateToolbarVisualState()
        refresh()
    }

    @objc private func ocrClicked() {
        commitActiveTextField()
        guard let image = renderFinalSelection() else { return }
        onFinish(.ocr(image, captured.screen))
    }

    @objc private func pinClicked() {
        commitActiveTextField()
        guard let sel = selectionRect?.standardized, let image = renderFinalSelection() else { return }
        let screenOrigin = captured.screen.frame.origin
        let pinFrame = NSRect(
            x: screenOrigin.x + sel.minX,
            y: screenOrigin.y + sel.minY,
            width: sel.width,
            height: sel.height
        )
        onFinish(.pin(image, pinFrame, captured.screen))
    }

    @objc private func saveClicked() { triggerSave() }
    @objc private func settingsClicked(_ sender: NSButton) {
        let menu = settingsMenuProvider()
        let pt = NSPoint(x: 0, y: sender.bounds.height + 4)
        menu.popUp(positioning: nil, at: pt, in: sender)
    }
    @objc private func copyClicked() { triggerCopy() }
    @objc private func cancelClicked() { onFinish(.cancel) }

    private func triggerCopy() {
        commitActiveTextField()
        guard let image = renderFinalSelection() else { return }
        onFinish(.copy(image, captured.screen))
    }

    private func triggerSave() {
        commitActiveTextField()
        guard let image = renderFinalSelection() else { return }
        onFinish(.save(image, captured.screen))
    }

    private func renderFinalSelection() -> CGImage? {
        guard let sel = selectionRect?.standardized, sel.width >= 2, sel.height >= 2 else {
            return nil
        }
        return AnnotationRenderer.renderCroppedImage(
            sourceImage: captured.cgImage,
            viewSize: bounds.size,
            scale: captured.scale,
            selectionRect: sel,
            annotations: annotations
        )
    }
}
