import AppKit
import CoreGraphics

enum DrawTool: String, CaseIterable {
    case none
    case rect
    case arrow
    case pen
    case mosaic
    case text
}

enum StrokeWidthPreset: CGFloat, CaseIterable {
    case thin = 2.5
    case medium = 4.0
    case thick = 6.5

    var label: String {
        switch self {
        case .thin: return "细"
        case .medium: return "中"
        case .thick: return "粗"
        }
    }

    var fontSize: CGFloat {
        switch self {
        case .thin: return 16
        case .medium: return 22
        case .thick: return 30
        }
    }

    var mosaicBlockSize: CGFloat {
        switch self {
        case .thin: return 10
        case .medium: return 14
        case .thick: return 20
        }
    }
}

enum AnnotationItem {
    case rectangle(rect: CGRect, color: NSColor, lineWidth: CGFloat)
    case arrow(start: CGPoint, end: CGPoint, color: NSColor, lineWidth: CGFloat)
    case pen(points: [CGPoint], color: NSColor, lineWidth: CGFloat)
    case mosaic(points: [CGPoint], brushRadius: CGFloat, blockSize: CGFloat)
    case text(origin: CGPoint, content: String, color: NSColor, fontSize: CGFloat)
}

enum AnnotationRenderer {
    /// Draws a single annotation into the current CGContext using AppKit bottom-left view coordinates.
    static func draw(
        _ item: AnnotationItem,
        in ctx: CGContext,
        sourceImage: CGImage,
        viewSize: CGSize,
        mosaicImageCache: inout [Int: CGImage]
    ) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        switch item {
        case let .rectangle(rect, color, lineWidth):
            let normalized = rect.standardized
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineJoin(.round)
            ctx.stroke(normalized)

        case let .arrow(start, end, color, lineWidth):
            drawArrow(from: start, to: end, color: color, lineWidth: lineWidth, in: ctx)

        case let .pen(points, color, lineWidth):
            guard points.count > 1 else { return }
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.beginPath()
            ctx.move(to: points[0])
            if points.count == 2 {
                ctx.addLine(to: points[1])
            } else {
                for i in 1..<points.count {
                    let prev = points[i - 1]
                    let curr = points[i]
                    let mid = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
                    ctx.addQuadCurve(to: mid, control: prev)
                }
                ctx.addLine(to: points[points.count - 1])
            }
            ctx.strokePath()

        case let .mosaic(points, brushRadius, blockSize):
            guard !points.isEmpty else { return }
            let key = Int(blockSize)
            let pixelated: CGImage
            if let cached = mosaicImageCache[key] {
                pixelated = cached
            } else if let created = makePixelatedImage(from: sourceImage, blockSize: blockSize, viewSize: viewSize) {
                mosaicImageCache[key] = created
                pixelated = created
            } else {
                return
            }

            let strokePath = CGMutablePath()
            if points.count == 1 {
                let p = points[0]
                strokePath.addEllipse(in: CGRect(x: p.x - brushRadius, y: p.y - brushRadius, width: brushRadius * 2, height: brushRadius * 2))
            } else {
                strokePath.move(to: points[0])
                for p in points.dropFirst() {
                    strokePath.addLine(to: p)
                }
            }

            let clippedPath = points.count == 1
                ? strokePath
                : strokePath.copy(strokingWithWidth: brushRadius * 2, lineCap: .round, lineJoin: .round, miterLimit: 2)

            ctx.addPath(clippedPath)
            ctx.clip()
            ctx.interpolationQuality = .none
            ctx.draw(pixelated, in: CGRect(origin: .zero, size: viewSize))

        case let .text(origin, content, color, fontSize):
            guard !content.isEmpty else { return }
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: color,
                .shadow: shadow
            ]
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            (content as NSString).draw(at: origin, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private static func drawArrow(from start: CGPoint, to end: CGPoint, color: NSColor, lineWidth: CGFloat, in ctx: CGContext) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 2 else { return }

        let angle = atan2(dy, dx)
        let headLength = min(max(lineWidth * 4.5, 14), length * 0.45)
        let headWidth = headLength * 0.65

        let shaftEnd = CGPoint(
            x: end.x - cos(angle) * headLength * 0.72,
            y: end.y - sin(angle) * headLength * 0.72
        )

        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: start)
        ctx.addLine(to: shaftEnd)
        ctx.strokePath()

        let leftWing = CGPoint(
            x: end.x - cos(angle) * headLength - sin(angle) * (headWidth * 0.5),
            y: end.y - sin(angle) * headLength + cos(angle) * (headWidth * 0.5)
        )
        let rightWing = CGPoint(
            x: end.x - cos(angle) * headLength + sin(angle) * (headWidth * 0.5),
            y: end.y - sin(angle) * headLength - cos(angle) * (headWidth * 0.5)
        )

        ctx.beginPath()
        ctx.move(to: end)
        ctx.addLine(to: leftWing)
        ctx.addLine(to: rightWing)
        ctx.closePath()
        ctx.fillPath()
    }

    static func makePixelatedImage(from image: CGImage, blockSize: CGFloat, viewSize: CGSize) -> CGImage? {
        let cols = max(1, Int(round(viewSize.width / blockSize)))
        let rows = max(1, Int(round(viewSize.height / blockSize)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: cols,
            height: rows,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: cols, height: rows))
        return ctx.makeImage()
    }

    /// Renders the final Retina-resolution CGImage cropped to `selectionRect` (in AppKit bottom-left view coords).
    static func renderCroppedImage(
        sourceImage: CGImage,
        viewSize: CGSize,
        scale: CGFloat,
        selectionRect: CGRect,
        annotations: [AnnotationItem]
    ) -> CGImage? {
        let sel = selectionRect.standardized
        let pixelWidth = max(1, Int(round(sel.width * scale)))
        let pixelHeight = max(1, Int(round(sel.height * scale)))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -sel.minX, y: -sel.minY)
        ctx.interpolationQuality = .high
        ctx.draw(sourceImage, in: CGRect(origin: .zero, size: viewSize))

        var mosaicCache: [Int: CGImage] = [:]
        for item in annotations {
            draw(item, in: ctx, sourceImage: sourceImage, viewSize: viewSize, mosaicImageCache: &mosaicCache)
        }
        return ctx.makeImage()
    }
}
