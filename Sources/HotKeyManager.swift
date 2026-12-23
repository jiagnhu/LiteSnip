import Foundation

enum HotKeyPreset: String, CaseIterable {
    case altA = "alt_a"
    case ctrlCmdA = "ctrl_cmd_a"
    case altS = "alt_s"
    case shiftCmdA = "shift_cmd_a"
    case f1 = "f1"

    var title: String {
        switch self {
        case .altA: return "Alt + A（⌥A，Windows 键盘微信同款）"
        case .ctrlCmdA: return "Ctrl + Win + A（⌃⌘A，Mac 微信同款）"
        case .altS: return "Alt + S（⌥S）"
        case .shiftCmdA: return "Shift + Win + A（⇧⌘A）"
        case .f1: return "F1"
        }
    }

    var shortLabel: String {
        switch self {
        case .altA: return "⌥A"
        case .ctrlCmdA: return "⌃⌘A"
        case .altS: return "⌥S"
        case .shiftCmdA: return "⇧⌘A"
        case .f1: return "F1"
        }
    }

    static var prefURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.litesnip.app.hotkey")
    }

    static func loadCurrent() -> HotKeyPreset {
        guard let raw = try? String(contentsOf: prefURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let preset = HotKeyPreset(rawValue: raw) else {
            return .altA
        }
        return preset
    }

    static func save(_ preset: HotKeyPreset, daemonPid: pid_t?) {
        let dir = prefURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? (preset.rawValue + "\n").write(to: prefURL, atomically: true, encoding: .utf8)
        if let pid = daemonPid, pid > 1 {
            kill(pid, SIGUSR1)
        }
    }
}
