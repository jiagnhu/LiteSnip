import AppKit
import CoreGraphics
import ScreenCaptureKit
import Vision

/// Raw capture result, produced off the main thread before AppKit is ready.
struct CapturedFrame: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let cgImage: CGImage
}

struct CapturedDisplay {
    let screen: NSScreen
    let cgImage: CGImage
    let scale: CGFloat
}

enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case displayNotFound
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "尚未授予“录屏与系统录音”权限。"
        case .displayNotFound:
            return "未能找到当前鼠标所在的显示器。"
        case .captureFailed(let reason):
            return "截屏失败：\(reason)"
        }
    }
}

enum ScreenCaptureService {
    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    static func activeScreen() -> NSScreen {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    private static func displayUnderCursor() -> CGDirectDisplayID {
        let fallback = CGMainDisplayID()
        guard let location = CGEvent(source: nil)?.location else { return fallback }
        var displayID = fallback
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(location, 1, &displayID, &count) == .success, count > 0 else {
            return fallback
        }
        return displayID
    }

    /// Starts capturing immediately. Uses no AppKit API, so it can run while NSApplication is still launching.
    static func beginCapture() -> Task<CapturedFrame, Error> {
        // Resolved synchronously: pins the display at hotkey time and sets up the WindowServer connection.
        let displayID = displayUnderCursor()
        return Task.detached(priority: .userInitiated) {
            try await captureFrame(displayID: displayID)
        }
    }

    private static func captureFrame(displayID: CGDirectDisplayID) async throws -> CapturedFrame {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            if !hasPermission() {
                throw ScreenCaptureError.permissionDenied
            }
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }

        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw ScreenCaptureError.displayNotFound
        }

        // This process has no windows yet, so there is nothing of ours to exclude.
        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let scale = CGFloat(filter.pointPixelScale)

        let config = SCStreamConfiguration()
        config.width = Int(round(filter.contentRect.width * scale))
        config.height = Int(round(filter.contentRect.height * scale))
        config.scalesToFit = false
        config.showsCursor = false
        config.captureResolution = .best

        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return CapturedFrame(displayID: scDisplay.displayID, cgImage: image)
        } catch {
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }
    }

    @MainActor
    static func resolveDisplay(for frame: CapturedFrame) throws -> CapturedDisplay {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == frame.displayID
        }) else {
            throw ScreenCaptureError.displayNotFound
        }
        return CapturedDisplay(screen: screen, cgImage: frame.cgImage, scale: screen.backingScaleFactor)
    }

    static func recognizeText(in cgImage: CGImage) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                request.usesLanguageCorrection = true

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                    continuation.resume(returning: lines.joined(separator: "\n"))
                } catch {
                    continuation.resume(returning: "")
                }
            }
        }
    }
}
