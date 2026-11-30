import AppKit
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement
import UserNotifications

// MARK: - Formatting

enum Fmt {
    private static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f
    }()

    static func size(_ b: Int64?) -> String {
        guard let b else { return "—" }
        return bytes.string(fromByteCount: b)
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        bytes.string(fromByteCount: Int64(bytesPerSecond)) + "/s"
    }

    static func count(_ n: Int64?) -> String {
        guard let n else { return "—" }
        return Int(n).formatted(.number.notation(.compactName))
    }

    static func percent(_ f: Double) -> String {
        let p = f * 100
        return p < 10 ? String(format: "%.1f%%", p) : String(format: "%.0f%%", p)
    }

    static func relative(_ d: Date, now: Date = .now) -> String {
        if now.timeIntervalSince(d) < 60 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: d, relativeTo: now)
    }

    static func clock(_ d: Date) -> String {
        let t = d.formatted(date: .omitted, time: .shortened)
        let cal = Calendar.current
        if cal.isDateInToday(d) { return t }
        if cal.isDateInTomorrow(d) { return "tomorrow \(t)" }
        return d.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    static func duration(_ s: TimeInterval) -> String {
        if s < 60 { return "<1 min" }
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.maximumUnitCount = s >= 86_400 ? 2 : 1
        f.allowedUnits = s >= 86_400 ? [.day, .hour] : (s >= 3600 ? [.hour] : [.minute])
        // Round to the shown unit so "20 hr, 48 min" reads as "21 hr".
        let rounded = s >= 86_400 ? (s / 3600).rounded() * 3600 : (s >= 3600 ? (s / 3600).rounded() * 3600 : (s / 60).rounded() * 60)
        return f.string(from: rounded) ?? ""
    }

    static func delta(_ bytes: Int64) -> String {
        if bytes == 0 { return "no changes" }
        return (bytes > 0 ? "+" : "−") + size(abs(bytes))
    }
}

// MARK: - Notifications (silent banners only)

enum Notifier {
    static var enabled: Bool { Bundle.main.bundlePath.hasPrefix("/Applications/") }

    static func requestAuthorization() {
        guard enabled else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

// MARK: - Open at login

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Cirrus: login item change failed: \(error)")
        }
    }

    /// Turn on Open at Login the first time the installed app runs.
    static func registerOnFirstLaunch() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        let key = "didRegisterLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        set(true)
        UserDefaults.standard.set(true, forKey: key)
    }
}

// MARK: - Keep the Mac awake while uploading (on power adapter only)

final class PowerAssertion {
    private var assertionID: IOPMAssertionID = 0
    private(set) var held = false

    func update(shouldHold: Bool) {
        if shouldHold, !held {
            let result = IOPMAssertionCreateWithName(
                "PreventUserIdleSystemSleep" as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Cirrus is uploading a backup" as CFString,
                &assertionID)
            held = result == kIOReturnSuccess
        } else if !shouldHold, held {
            IOPMAssertionRelease(assertionID)
            held = false
        }
    }

    static var onACPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (type as String) == "AC Power"
    }
}

// MARK: - Engine log tail (Kopia's NOTIFICATION lines)

final class EngineLogTail {
    private let url: URL
    private var offset: UInt64
    private var fileNumber: UInt64?
    private var remainder = ""
    /// True while the log file is gone (a cleaner deleted it). The engine then writes into the
    /// deleted file and its notifications can't be read until it restarts.
    private(set) var isMissing = false

    init(path: String) {
        url = URL(fileURLWithPath: path)
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        offset = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        fileNumber = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    func newNotifications() -> [EngineNotification] {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let attrs, let handle = try? FileHandle(forReadingFrom: url) else {
            isMissing = true
            return []
        }
        defer { try? handle.close() }
        isMissing = false
        let number = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        if number != fileNumber {            // a new log file: read it from the start
            fileNumber = number
            offset = 0
            remainder = ""
        }
        let end = (try? handle.seekToEnd()) ?? 0
        if end < offset { offset = 0; remainder = "" }  // log was truncated
        guard end > offset else { return [] }
        try? handle.seek(toOffset: offset)
        let data = (try? handle.read(upToCount: Int(end - offset))) ?? Data()
        offset += UInt64(data.count)
        let text = remainder + String(decoding: data, as: UTF8.self)
        var lines = text.components(separatedBy: "\n")
        remainder = lines.removeLast()
        let prefix = "NOTIFICATION: "
        return lines.compactMap { line in
            guard line.hasPrefix(prefix) else { return nil }
            return try? JSONDecoder().decode(EngineNotification.self, from: Data(line.dropFirst(prefix.count).utf8))
        }
    }
}

/// Whether the engine's output (fd 1) is still the file at the log path.
enum EngineLog {
    /// True only when the engine is running and writes to a file other than the one at `logPath`
    /// (the log was renamed or deleted). Any doubt (no pid, lsof failed) counts as not detached.
    static func isDetached(label: String, logPath: String) -> Bool {
        guard let pid = enginePID(label: label),
              let engineInode = run("/usr/sbin/lsof", ["-a", "-p", String(pid), "-d", "1", "-Fi", "-n", "-P"])?
                .split(separator: "\n").first(where: { $0.hasPrefix("i") }).flatMap({ UInt64($0.dropFirst()) })
        else { return false }
        let attrs = try? FileManager.default.attributesOfItem(atPath: logPath)
        guard let fileInode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value else { return true }
        return fileInode != engineInode
    }

    private static func enginePID(label: String) -> Int? {
        // `launchctl list <label>` prints a plist-like dictionary with "PID" = 123;
        guard let out = run("/bin/launchctl", ["list", label]),
              let line = out.split(separator: "\n").first(where: { $0.contains("\"PID\"") }) else { return nil }
        return Int(line.filter(\.isNumber))
    }

    private static func run(_ tool: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}

// MARK: - Thread-safe output buffer for child processes

final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ d: Data) {
        lock.lock(); data.append(d); lock.unlock()
    }

    var lastLine: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n").last.map(String.init) ?? ""
    }
}
