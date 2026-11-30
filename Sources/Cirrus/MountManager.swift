import AppKit
import Observation

/// Opens a snapshot in Finder by running `kopia mount --webdav` (no FUSE needed).
/// Each open snapshot is a read-only volume backed by one child process.
@MainActor @Observable
final class MountManager {
    static let shared = MountManager()

    struct Mount {
        let rootID: String
        let path: URL
        let process: Process
    }

    private(set) var mounts: [String: Mount] = [:]
    private(set) var busyRoot: String?
    /// The `kopia mount` still starting up (not yet in `mounts`), so quitting can stop it too.
    private var pending: Process?
    var error: String?

    private static let folderFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, yyyy 'at' h.mm.ss a"
        return f
    }()

    func isMounted(_ root: String) -> Bool { mounts[root] != nil }

    func reveal(_ root: String) {
        if let m = mounts[root] { NSWorkspace.shared.open(m.path) }
    }

    func open(_ snapshot: SnapshotItem, config: EngineConfig?) {
        guard let config else { error = "The backup engine isn't set up."; return }
        if let m = mounts[snapshot.rootID] { NSWorkspace.shared.open(m.path); return }
        guard busyRoot == nil else { return }
        error = nil
        busyRoot = snapshot.rootID

        // Seconds plus a bit of the snapshot ID keep names unique even when the clock repeats an
        // hour (end of daylight saving time) or two backups start in the same minute.
        let name = "Backup " + Self.folderFormatter.string(from: snapshot.startTime) + " (\(snapshot.id.prefix(8)))"
        let dir = Self.mountsDirectory.appendingPathComponent(name, isDirectory: true)
        // A volume left mounted by a Cirrus that was killed would otherwise be taken for this one.
        if Self.isMountPoint(dir.path) { Self.forceUnmount(dir.path) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            fail(error.localizedDescription); return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: config.kopiaPath)
        process.arguments = ["mount", snapshot.rootID, dir.path, "--webdav", "--no-browse",
                             "--config-file=\(config.kopiaConfigPath)"]
        var env = ProcessInfo.processInfo.environment
        env["KOPIA_CHECK_FOR_UPDATES"] = "false"
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let output = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in output.append(handle.availableData) }

        let root = snapshot.rootID
        process.terminationHandler = { _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                MountManager.shared.mounts[root] = nil
                rmdir(dir.path)  // removes the folder only if it is unmounted and empty
            }
        }

        do { try process.run() } catch {
            fail("Couldn't start Kopia: \(error.localizedDescription)"); return
        }
        pending = process

        Task {
            for _ in 0..<120 {
                if Self.isMountPoint(dir.path) {
                    self.pending = nil
                    self.mounts[root] = Mount(rootID: root, path: dir, process: process)
                    self.busyRoot = nil
                    NSWorkspace.shared.open(dir)
                    return
                }
                if !process.isRunning {
                    self.pending = nil
                    let line = output.lastLine
                    self.fail(line.isEmpty ? "Kopia couldn't open this backup." : line)
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            process.interrupt()
            self.pending = nil
            self.fail("Opening the backup timed out.")
        }
    }

    func unmount(_ root: String) {
        mounts[root]?.process.interrupt()
    }

    func unmountAll() {
        let running = mounts.values.map(\.process) + (pending.map { [$0] } ?? [])
        running.forEach { $0.interrupt() }
        let deadline = Date().addingTimeInterval(3)
        while running.contains(where: \.isRunning), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    static var mountsDirectory: URL { EngineConfig.directory.appendingPathComponent("Mounts", isDirectory: true) }

    /// At launch: close anything a previous Cirrus left open (it was killed or crashed before it
    /// could eject): stop its `kopia mount` processes, unmount their volumes, remove empty folders.
    static func cleanUpLeftovers() {
        let base = mountsDirectory.path
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-INT", "-f", "kopia mount .* \(base)/"]
        try? pkill.run()
        pkill.waitUntilExit()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: base) else { return }
        for name in names {
            let path = (base as NSString).appendingPathComponent(name)
            if isMountPoint(path) { forceUnmount(path) }
            rmdir(path)   // removes the folder only if it is unmounted and empty
        }
    }

    static func forceUnmount(_ path: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/umount")
        p.arguments = ["-f", path]
        try? p.run()
        p.waitUntilExit()
    }

    private func fail(_ message: String) {
        busyRoot = nil
        error = message
    }

    static func isMountPoint(_ path: String) -> Bool {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return false }
        for i in 0..<Int(count) {
            var entry = buffer[i]
            let mountedOn = withUnsafePointer(to: &entry.f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if mountedOn == path { return true }
        }
        return false
    }
}
