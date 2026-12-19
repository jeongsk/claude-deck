#if os(macOS)
#if canImport(AppKit)
import AppKit
import ApplicationServices
import Foundation

/// Performs button actions on this Mac. Never used by tests.
public struct SystemButtonExecutor: ButtonExecutor {
    public init() {}

    public func perform(_ action: ButtonAction) async -> ButtonOutcome {
        switch action {
        case .openApp(let bundleId, let path):
            return await openApp(bundleId: bundleId, path: path)
        case .openURL(let s):
            guard let url = URL(string: s), url.scheme != nil else {
                return ButtonOutcome(ok: false, message: "잘못된 URL")
            }
            let ok = await MainActor.run { NSWorkspace.shared.open(url) }
            return ButtonOutcome(ok: ok, message: ok ? nil : "열지 못함")
        case .shortcut(let key, let modifiers):
            return Self.sendShortcut(key: key, modifiers: modifiers)
        case .command(let exe, let args, let timeout):
            return await CommandRunner.run(
                executable: exe, arguments: args,
                timeout: TimeInterval(min(max(timeout ?? 30, 1), 300))
            )
        }
    }

    private func openApp(bundleId: String?, path: String?) async -> ButtonOutcome {
        let url: URL? = path.map { URL(fileURLWithPath: $0) }
            ?? bundleId.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        guard let url else { return ButtonOutcome(ok: false, message: "앱을 찾지 못함") }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return ButtonOutcome(ok: true)
        } catch {
            return ButtonOutcome(ok: false, message: "앱 열기 실패")
        }
    }

    /// Whether this process may post keyboard events.
    public static var hasAccessibility: Bool { AXIsProcessTrusted() }

    static func sendShortcut(key: String, modifiers: [String]) -> ButtonOutcome {
        guard hasAccessibility else {
            return ButtonOutcome(ok: false, message: "손쉬운 사용 권한 필요")
        }
        guard let code = KeyCodes.code(for: key) else {
            return ButtonOutcome(ok: false, message: "모르는 키: \(key)")
        }
        var flags = CGEventFlags()
        for m in modifiers {
            switch m.lowercased() {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return ButtonOutcome(ok: false, message: "모르는 수정 키: \(m)")
            }
        }
        let src = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        else { return ButtonOutcome(ok: false, message: "이벤트 생성 실패") }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return ButtonOutcome(ok: true)
    }
}
#endif

/// ANSI virtual key codes for `shortcut` buttons.
public enum KeyCodes {
    static let table: [String: UInt16] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
        "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
        "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
        "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
        "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
        "return": 0x24, "enter": 0x24, "tab": 0x30, "space": 0x31, "delete": 0x33, "escape": 0x35, "esc": 0x35,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64,
        "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
        "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
        "home": 0x73, "end": 0x77, "pageup": 0x74, "pagedown": 0x79, "forwarddelete": 0x75,
    ]

    public static func code(for key: String) -> UInt16? { table[key.lowercased()] }
}

/// Runs a registered command without a shell, with a timeout.
public enum CommandRunner {
    public static let outputLimit = 500

    public static func run(executable: String, arguments: [String], timeout: TimeInterval) async -> ButtonOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        return await withCheckedContinuation { (cont: CheckedContinuation<ButtonOutcome, Never>) in
            let collector = OutputCollector()
            pipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if !d.isEmpty { collector.append(d) }
            }
            process.terminationHandler = { p in
                pipe.fileHandleForReading.readabilityHandler = nil
                collector.append(pipe.fileHandleForReading.readDataToEndOfFile())
                let tail = collector.tail(outputLimit)
                let timedOut = collector.timedOut
                let ok = p.terminationReason == .exit && p.terminationStatus == 0 && !timedOut
                let msg = timedOut ? "시간 초과" : (ok ? tail : "종료 코드 \(p.terminationStatus)\(tail.map { ": \($0)" } ?? "")")
                cont.resume(returning: ButtonOutcome(ok: ok, message: msg))
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                pipe.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: ButtonOutcome(ok: false, message: "실행 실패"))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning {
                    collector.markTimedOut()
                    process.terminate()
                }
            }
        }
    }
}

final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var _timedOut = false

    func append(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(d)
        if data.count > 64 * 1024 { data = data.suffix(8 * 1024) }
    }

    func markTimedOut() {
        lock.lock(); _timedOut = true; lock.unlock()
    }

    var timedOut: Bool {
        lock.lock(); defer { lock.unlock() }
        return _timedOut
    }

    func tail(_ n: Int) -> String? {
        lock.lock(); defer { lock.unlock() }
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        return s.count > n ? "…" + String(s.suffix(n)) : s
    }
}
#endif
