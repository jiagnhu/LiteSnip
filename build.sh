#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="LiteSnip"
BUNDLE_ID="com.litesnip.app"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
INSTALL_PATH="/Applications/$APP_NAME.app"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"

rm -rf "$BUILD_DIR"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

echo "==> Generating AppIcon.icns..."
ICONSET="$BUILD_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"
swift - "$ICONSET" <<'SWIFT'
import AppKit
import CoreGraphics

let iconsetPath = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, filename) in sizes {
    let size = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    let inset = size * 0.08
    let rect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = size * 0.22
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        NSColor(calibratedRed: 0.08, green: 0.52, blue: 0.98, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.04, green: 0.74, blue: 0.76, alpha: 1.0).cgColor
    ] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size), end: CGPoint(x: size, y: 0), options: [])

    let cropRect = rect.insetBy(dx: size * 0.16, dy: size * 0.16)
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
    ctx.setLineWidth(max(1.5, size * 0.045))
    ctx.setLineDash(phase: 0, lengths: [size * 0.09, size * 0.06])
    ctx.stroke(cropRect)

    if let sym = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size * 0.34, weight: .semibold)
        if let tinted = sym.withSymbolConfiguration(cfg) {
            let imgRect = CGRect(x: size * 0.28, y: size * 0.28, width: size * 0.44, height: size * 0.44)
            NSColor.white.set()
            tinted.draw(in: imgRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }
    }

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try! png.write(to: URL(fileURLWithPath: "\(iconsetPath)/\(filename)"))
    }
}
SWIFT
iconutil -c icns "$ICONSET" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

echo "==> Compiling ultra-lightweight C Daemon ($APP_NAME, arm64, -O2)..."
clang \
    -O2 \
    -arch arm64 \
    -mmacosx-version-min=14.0 \
    -Wall -Wextra \
    -framework Carbon \
    -framework CoreFoundation \
    "$ROOT_DIR/Sources/Daemon.c" \
    -o "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
strip -x "$APP_BUNDLE/Contents/MacOS/$APP_NAME" || true

echo "==> Compiling ephemeral Swift Capture Worker (LiteSnipCapture, arm64, -O)..."
swiftc \
    -O \
    -target arm64-apple-macosx14.0 \
    -framework AppKit \
    -framework CoreGraphics \
    -framework ScreenCaptureKit \
    -framework Vision \
    -framework UniformTypeIdentifiers \
    "$ROOT_DIR/Sources/HotKeyManager.swift" \
    "$ROOT_DIR/Sources/ScreenCapture.swift" \
    "$ROOT_DIR/Sources/AnnotationModels.swift" \
    "$ROOT_DIR/Sources/ToastHUD.swift" \
    "$ROOT_DIR/Sources/PinWindow.swift" \
    "$ROOT_DIR/Sources/OverlayWindow.swift" \
    "$ROOT_DIR/Sources/main.swift" \
    -o "$APP_BUNDLE/Contents/MacOS/LiteSnipCapture"
strip -x "$APP_BUNDLE/Contents/MacOS/LiteSnipCapture" || true

cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

echo "==> Codesigning bundle..."
codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"

echo "==> Installing to $INSTALL_PATH..."
pkill -x "$APP_NAME" 2>/dev/null || true
pkill -x "LiteSnipCapture" 2>/dev/null || true
rm -rf "$INSTALL_PATH"
cp -R "$APP_BUNDLE" "$INSTALL_PATH"

echo "==> Configuring LaunchAgent for auto-start at login..."
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$LAUNCH_AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$BUNDLE_ID</string>
    <key>ProgramArguments</key>
    <array>
        <string>$INSTALL_PATH/Contents/MacOS/$APP_NAME</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
PLIST

echo "==> Binary sizes:"
ls -lh "$INSTALL_PATH/Contents/MacOS/$APP_NAME" "$INSTALL_PATH/Contents/MacOS/LiteSnipCapture"
du -sh "$INSTALL_PATH"
echo "BUILD_AND_INSTALL_OK"
