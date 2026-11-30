import AppKit
import SwiftUI

/// `Cirrus --render-previews <dir>` writes PNGs of the UI in sample states (light and dark),
/// so the design can be reviewed without clicking through the menu bar.
@MainActor
enum PreviewRenderer {
    static func renderAll(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mounts = MountManager()
        let samples: [(String, BackupStore)] = [
            ("first-backup", firstBackup()),
            ("up-to-date", upToDate()),
            ("overdue", overdue()),
            ("engine-down", engineDown()),
            ("failed", failed()),
            ("no-source", noSource()),
        ]
        // The design is always black on white, so render once with the system in dark mode
        // to prove nothing leaks through from the appearance.
        for (name, store) in samples {
            let view = PopoverView().environment(store).environment(mounts)
            render(view, size: nil, dark: true, to: dir.appendingPathComponent("popover-\(name).png"))
        }
        let browser = BrowserView().environment(upToDate()).environment(mounts)
        render(browser, size: CGSize(width: 640, height: 720), dark: true, to: dir.appendingPathComponent("browser.png"))
        let old = SourceID(host: "old-macbook-air", userName: me.userName, path: me.path)
        let twoMacs = upToDate()
        let shared = BackupStore(preview: .upToDate, source: twoMacs.source, snapshots: twoMacs.snapshots, otherSources: [old])
        render(BrowserView().environment(shared).environment(mounts), size: CGSize(width: 640, height: 560), dark: true,
               to: dir.appendingPathComponent("browser-two-macs.png"))
        // Menu bar icon states at 3×, tinted the way macOS tints template images on a dark
        // and a light menu bar.
        let states: [(String, BackupStore)] = [("idle", upToDate()), ("uploading", firstBackup()), ("attention", overdue())]
        let strip = VStack(spacing: 0) {
            ForEach([true, false], id: \.self) { dark in
                HStack(spacing: 28) {
                    ForEach(states, id: \.0) { _, store in
                        MenuBarLabel(store: store).foregroundStyle(dark ? Color.white : Color.black)
                    }
                }
                .frame(width: 140, height: 24)
                .background(dark ? Color(white: 0.16) : Color(white: 0.93))
            }
        }
        .scaleEffect(3).frame(width: 420, height: 144)
        render(strip, size: CGSize(width: 420, height: 144), dark: false, to: dir.appendingPathComponent("menubar.png"))
        let empty = BrowserView().environment(firstBackup()).environment(mounts)
        render(empty, size: CGSize(width: 640, height: 560), dark: true, to: dir.appendingPathComponent("browser-empty.png"))
    }

    static func renderPublic<V: View>(_ view: V, size: CGSize?, dark: Bool, to url: URL) {
        render(view, size: size, dark: dark, to: url)
    }

    private static func render<V: View>(_ view: V, size: CGSize?, dark: Bool, to url: URL) {
        let root = view
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        let fitting = size ?? host.fittingSize
        host.frame = CGRect(origin: .zero, size: fitting)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    // MARK: Sample data

    private static let me = SourceID(host: "macbook-pro", userName: "you", path: "/Users/you")
    private static let gb: Int64 = 1_000_000_000

    private static func snapshotHistory(hours: Int, endingAgo minutes: Double, warningAt: Set<Int> = []) -> [SnapshotItem] {
        (0..<hours).map { i in
            let start = Date().addingTimeInterval(-minutes * 60 - Double(i) * 3600)
            var retention = ["hourly-\(i + 1)"]
            if i == 0 { retention.append("latest-1") }
            if i % 24 == 0 { retention.append("daily-\(i / 24 + 1)") }
            return SnapshotItem(
                id: "snap\(i)", startTime: start, endTime: start.addingTimeInterval(95),
                summary: .init(size: 274_900_000_000 - Int64(i) * 40_000_000, files: 1_214_000, dirs: 180_000,
                               numFailed: warningAt.contains(i) ? 3 : 0),
                rootID: "k\(i)", retention: retention, incomplete: nil)
        }
    }

    private static func last(_ snaps: [SnapshotItem]) -> LastSnapshot? {
        guard let s = snaps.first else { return nil }
        return LastSnapshot(id: s.id, startTime: s.startTime, endTime: s.endTime,
                            stats: SnapshotStats(totalSize: s.summary?.size, fileCount: s.summary?.files,
                                                 dirCount: s.summary?.dirs, errorCount: 0, ignoredErrorCount: 0))
    }

    static func firstBackup() -> BackupStore {
        let upload = UploadCounters(cachedBytes: 0, hashedBytes: 61_400_000_000, uploadedBytes: 58_000_000_000,
                                    estimatedBytes: 274_900_000_000, cachedFiles: 0, hashedFiles: 311_000,
                                    estimatedFiles: 1_214_000, errors: 0, ignoredErrors: 0,
                                    directory: "Documents/github/random/voice-studio/assets/takes",
                                    lastErrorPath: nil, lastError: nil)
        let src = SourceInfo(source: me, status: "UPLOADING", schedule: .init(intervalSeconds: 3600),
                             lastSnapshot: nil, nextSnapshotTime: nil, upload: upload, currentTask: "2")
        return BackupStore(preview: .uploading, source: src, snapshots: [],
                           uploadRate: 2_700_000, progressRate: 2_850_000)
    }

    static func upToDate() -> BackupStore {
        let snaps = snapshotHistory(hours: 30, endingAgo: 12, warningAt: [9])
        let next = Calendar.current.dateInterval(of: .hour, for: .now)!.end
        let src = SourceInfo(source: me, status: "IDLE", schedule: .init(intervalSeconds: 3600),
                             lastSnapshot: last(snaps), nextSnapshotTime: next, upload: nil, currentTask: nil)
        return BackupStore(preview: .upToDate, source: src, snapshots: snaps)
    }

    static func overdue() -> BackupStore {
        let snaps = snapshotHistory(hours: 14, endingAgo: 7 * 60)
        let src = SourceInfo(source: me, status: "IDLE", schedule: .init(intervalSeconds: 3600),
                             lastSnapshot: last(snaps), nextSnapshotTime: Date().addingTimeInterval(-6 * 3600),
                             upload: nil, currentTask: nil)
        return BackupStore(preview: .overdue, source: src, snapshots: snaps)
    }

    static func failed() -> BackupStore {
        let snaps = snapshotHistory(hours: 14, endingAgo: 70)
        let src = SourceInfo(source: me, status: "IDLE", schedule: .init(intervalSeconds: 3600),
                             lastSnapshot: last(snaps), nextSnapshotTime: Date().addingTimeInterval(40 * 60),
                             upload: nil, currentTask: nil)
        return BackupStore(preview: .failed("unable to write blob: Access Denied: the access key was revoked"),
                           source: src, snapshots: snaps)
    }

    static func noSource() -> BackupStore {
        BackupStore(preview: .noSource("Kopia has no backup for me@my-mac. Run install.sh to set one up."),
                    source: nil, snapshots: [])
    }

    static func engineDown() -> BackupStore {
        BackupStore(preview: .engineDown("The backup engine isn't responding."), source: nil, snapshots: [])
    }
}
