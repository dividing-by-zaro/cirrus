import AppKit
import SwiftUI

/// `Cirrus --self-test [dir] [--trigger] [--mount]` exercises the real engine connection:
/// reads status, optionally starts a backup and opens the latest snapshot, prints what it saw,
/// and renders the live popover into `dir`.
@MainActor
enum SelfTest {
    static func run(trigger: Bool, mount: Bool, renderTo dir: URL?) async {
        let store = BackupStore.shared
        await store.refresh()
        report("initial", store)

        if trigger {
            await store.backUpNow()
            for _ in 0..<6 {
                try? await Task.sleep(for: .seconds(2))
                await store.refresh()
                report("after trigger", store)
                if !store.isBusy { break }
            }
        }

        if mount, let latest = store.snapshots.max(by: { $0.startTime < $1.startTime }) {
            let mounts = MountManager.shared
            mounts.open(latest, config: store.config)
            for _ in 0..<60 where !mounts.isMounted(latest.rootID) && mounts.error == nil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            print("mount:", mounts.isMounted(latest.rootID) ? "mounted" : "failed — \(mounts.error ?? "timeout")")
            mounts.unmount(latest.rootID)
            for _ in 0..<20 where mounts.isMounted(latest.rootID) {
                try? await Task.sleep(for: .milliseconds(250))
            }
            print("unmount:", mounts.isMounted(latest.rootID) ? "still mounted" : "done")
        }

        if let dir {
            PreviewRenderer.renderLive(store, to: dir)
            print("rendered live popover to \(dir.path)")
        }
    }

    private static func report(_ label: String, _ s: BackupStore) {
        var parts = ["[\(label)] phase=\(s.phase)", "title=\(s.heroTitle)", "detail=\(s.heroDetail())"]
        parts.append("status=\(s.source?.status ?? "-")")
        parts.append("snapshots=\(s.snapshots.count)")
        if let f = s.fraction { parts.append("progress=\(Fmt.percent(f)) \(Fmt.size(s.doneBytes))/\(Fmt.size(s.totalBytes))") }
        if let last = s.lastSnapshotDate { parts.append("last=\(Fmt.relative(last))") }
        if let next = s.nextSnapshot { parts.append("next=\(Fmt.clock(next))") }
        if let err = s.actionError { parts.append("actionError=\(err)") }
        print(parts.joined(separator: " | "))
    }
}

extension PreviewRenderer {
    static func renderLive(_ store: BackupStore, to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let view = PopoverView().environment(store).environment(MountManager.shared)
        renderPublic(view, size: nil, dark: false, to: dir.appendingPathComponent("live-popover.png"))
        let browser = BrowserView().environment(store).environment(MountManager.shared)
        renderPublic(browser, size: CGSize(width: 620, height: 460), dark: false, to: dir.appendingPathComponent("live-browser.png"))
    }
}
