import SwiftUI

/// The Cirrus cloud mark for the menu bar, as template images so macOS tints them to match the
/// menu bar (white on dark, black on light). State is cut out of the mark itself, keeping the item narrow.
enum MenuBarIcon {
    enum Variant { case idle, uploading, attention }

    private static let cache: [Variant: NSImage] = [
        .idle: make(.idle), .uploading: make(.uploading), .attention: make(.attention),
    ]

    static func image(_ v: Variant) -> NSImage { cache[v]! }

    private static func make(_ variant: Variant) -> NSImage {
        let size = NSSize(width: 21, height: 14)
        let image = NSImage(size: size, flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let s = rect.width / 24   // the mark is drawn on a 24×16 grid
            func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: rect.minX + x * s, y: rect.minY + y * s, width: w * s, height: h * s)
            }
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(CirrusMarkShape().path(in: rect).cgPath)
            ctx.fillPath()

            // Knock the state glyph out of the large hump so it shows the menu bar through it.
            ctx.setBlendMode(.clear)
            switch variant {
            case .idle:
                break
            case .uploading:   // upward arrow
                ctx.fill(r(14.2, 7.2, 1.6, 6.4))
                ctx.move(to: CGPoint(x: rect.minX + 15 * s, y: rect.minY + 3.2 * s))
                ctx.addLine(to: CGPoint(x: rect.minX + 18.6 * s, y: rect.minY + 7.6 * s))
                ctx.addLine(to: CGPoint(x: rect.minX + 11.4 * s, y: rect.minY + 7.6 * s))
                ctx.closePath()
                ctx.fillPath()
            case .attention:   // exclamation mark
                ctx.fill(r(14.2, 3.4, 1.6, 6.8))
                ctx.fill(r(14.2, 11.6, 1.6, 1.8))
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Cirrus"
        return image
    }
}

struct MenuBarLabel: View {
    let store: BackupStore

    var body: some View {
        let mark = Image(nsImage: MenuBarIcon.image(store.menuBarVariant)).renderingMode(.template)
        if store.showPercentInMenuBar, let pct = store.menuBarPercent {
            Text("\(mark) \(pct)").monospacedDigit()
        } else {
            mark
        }
    }
}

struct PopoverView: View {
    @Environment(BackupStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Header(openAdvanced: { show("advanced") })
                .padding(.bottom, 30)
            Hero()
                .padding(.bottom, 26)
            if store.isBusy {
                ProgressBlock().padding(.bottom, 26)
            }
            if showsDetails {
                Stats().padding(.bottom, 24)
                if !store.snapshots.isEmpty {
                    Timeline(buckets: store.hourlyBuckets()).padding(.bottom, 24)
                }
            }
            if let err = store.actionError {
                Text(err).font(Typo.mono()).padding(.bottom, 12)
            }
            Actions(openBrowser: { show("browser") })
        }
        .padding(22)
        .frame(width: 384)
        .foregroundStyle(Ink.black)
        .background(Ink.paper)
        .environment(\.colorScheme, .light)
        .task { await store.refresh() }
    }

    private var showsDetails: Bool {
        switch store.phase {
        case .notInstalled, .connecting, .engineDown, .noSource: false
        default: true
        }
    }

    private func show(_ id: String) {
        openWindow(id: id)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct Header: View {
    @Environment(BackupStore.self) private var store
    let openAdvanced: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            HStack(spacing: 8) {
                CirrusMark(width: 22)
                Text("Cirrus").font(Typo.text(15, .regular))
            }
            Spacer(minLength: 8)
            SettingsMenu(openAdvanced: openAdvanced)
        }
    }
}

private struct SettingsMenu: View {
    @Environment(BackupStore.self) private var store
    let openAdvanced: () -> Void

    var body: some View {
        Menu {
            Toggle("Open at Login", isOn: Binding(get: { store.openAtLogin }, set: { store.setOpenAtLogin($0) }))
            Toggle("Keep Mac Awake While Backing Up", isOn: Binding(get: { store.keepAwake }, set: { store.setKeepAwake($0) }))
            Toggle("Show Percentage in Menu Bar", isOn: Binding(get: { store.showPercentInMenuBar }, set: { store.setShowPercentInMenuBar($0) }))
            Divider()
            Button("Kopia Settings…", action: openAdvanced)
            Button("Show Engine Log") { store.revealLog() }
            Button("Restart Backup Engine") { store.restartEngine() }
            Divider()
            Text("Backups keep running if you quit")
            Button("Quit Cirrus") { NSApp.terminate(nil) }
        } label: {
            Text("Settings").font(Typo.mono(10)).foregroundStyle(Ink.black).underline()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

private struct Hero: View {
    @Environment(BackupStore.self) private var store

    private var showsReason: Bool {
        switch store.phase {
        case .failed, .noSource, .engineDown, .notInstalled: true
        default: false
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let lines = store.heroLines(now: context.date)
            VStack(alignment: .leading, spacing: 0) {
                Text(lines.0)
                    .font(Typo.display(34)).kerning(-0.5)
                    .lineLimit(1).minimumScaleFactor(0.6)
                if !lines.1.isEmpty {
                    Text(lines.1)
                        .font(Typo.display(34)).kerning(-0.5)
                        .lineLimit(1).minimumScaleFactor(0.6)
                        .padding(.leading, 52)
                }
                if showsReason {
                    // Why backups need attention, e.g. the error from a failed backup.
                    Text(store.heroDetail(now: context.date))
                        .font(Typo.mono(10.5))
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 14)
                } else if store.skippedFiles > 0 {
                    Text("\(store.skippedFiles) file\(store.skippedFiles == 1 ? "" : "s") couldn't be read.")
                        .font(Typo.mono(10.5))
                        .padding(.top, 14)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ProgressBlock: View {
    @Environment(BackupStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .lastTextBaseline) {
                // Until Kopia finishes estimating the total, show how much it has checked.
                Text(store.fraction.map(Fmt.percent) ?? Fmt.size(store.doneBytes))
                    .font(Typo.display(store.fraction == nil ? 44 : 56)).kerning(-1.5)
                    .monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    if store.totalBytes > 0 {
                        Text("\(Fmt.size(store.doneBytes)) of")
                        Text(Fmt.size(store.totalBytes))
                    } else {
                        Text("Checked so far,")
                        Text("still measuring")
                    }
                }
                .font(Typo.mono(10.5))
                .monospacedDigit()
                .padding(.bottom, 8)
            }
            RuleBar(fraction: store.fraction)
            HStack {
                Text("↑ " + (store.uploadRate > 0 ? Fmt.rate(store.uploadRate) : "measuring"))
                Spacer()
                Text(store.eta.map { "\(Fmt.duration($0)) left" } ?? "estimating")
                Spacer()
                Text("\(Fmt.count(store.filesDone)) files")
            }
            .font(Typo.mono(10.5))
            .monospacedDigit()
            if let dir = store.upload?.directory, !dir.isEmpty {
                Text(dir)
                    .font(Typo.mono(10))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

private struct Stats: View {
    @Environment(BackupStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Rule()
            HStack(alignment: .top, spacing: 12) {
                if let size = store.protectedBytes {
                    stat("Protected", Fmt.size(size))
                    stat("Versions", "\(store.snapshots.count)")
                    stat("Next backup", nextValue)
                } else {
                    stat("To back up", store.totalBytes > 0 ? Fmt.size(store.totalBytes) : "—")
                    stat("Files", Fmt.count(store.upload?.estimatedFiles))
                    stat("Sent", Fmt.size(store.upload?.uploadedBytes))
                }
            }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(Typo.text(11))
            Text(value)
                .font(Typo.display(22))
                .monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var nextValue: String {
        if store.isBusy { return "After this" }
        guard let next = store.nextSnapshot else { return "—" }
        if next.timeIntervalSinceNow < 60 { return "Now" }
        return next.formatted(date: .omitted, time: .shortened)
    }
}

private struct Timeline: View {
    let buckets: [HourBucket]
    private var backups: Int { buckets.reduce(0) { $0 + $1.count } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Last 24 hours").font(Typo.text(11))
                Spacer()
                Text(backups == 1 ? "1 backup" : "\(backups) backups").font(Typo.mono(10))
            }
            HStack(spacing: 0) {
                ForEach(Array(buckets.enumerated()), id: \.element.id) { index, bucket in
                    HourGlyph(state: bucket.state).help(tooltip(bucket))
                    if index < buckets.count - 1 { Spacer(minLength: 2) }
                }
            }
        }
    }

    private func tooltip(_ b: HourBucket) -> String {
        let t = b.start.formatted(date: .omitted, time: .shortened)
        switch b.state {
        case .ok: return "\(t): backed up"
        case .warning: return "\(t): backed up, some files skipped"
        case .running: return "\(t): backing up now"
        case .none: return "\(t): no backup"
        }
    }
}

private struct Actions: View {
    @Environment(BackupStore.self) private var store
    let openBrowser: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            switch store.phase {
            case .engineDown, .connecting:
                Button("Restart engine") { store.restartEngine() }
                    .buttonStyle(FrameButtonStyle(emphasized: true))
            case .uploading, .pending:
                Button("Stop backup") { Task { await store.cancelBackup() } }
                    .buttonStyle(FrameButtonStyle())
            default:
                Button("Back up now") { Task { await store.backUpNow() } }
                    .buttonStyle(FrameButtonStyle(emphasized: true))
                    .disabled(!store.canBackUp)
            }
            Button("Restore files", action: openBrowser)
                .buttonStyle(FrameButtonStyle())
        }
    }
}

