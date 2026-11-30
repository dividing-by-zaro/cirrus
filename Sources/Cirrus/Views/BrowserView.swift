import SwiftUI

private struct DayGroup: Identifiable {
    let day: Date
    var items: [SnapshotItem]
    var id: Date { day }
}

struct BrowserView: View {
    @Environment(BackupStore.self) private var store
    @Environment(MountManager.self) private var mounts

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rule()
            if store.browsedSnapshots.isEmpty { emptyState } else { list }
            if !mounts.mounts.isEmpty || mounts.error != nil {
                Rule()
                footer
            }
        }
        .frame(minWidth: 560, minHeight: 460)
        .foregroundStyle(Ink.black)
        .background(Ink.paper)
        .environment(\.colorScheme, .light)
        .preferredColorScheme(.light)
        .task { await store.refreshSnapshots() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                HStack(spacing: 8) {
                    CirrusMark(width: 22)
                    Text("Cirrus").font(Typo.text(15))
                }
                .frame(width: 220, alignment: .leading)
                Text("Open any moment in Finder,\nthen drag out what you need.")
                    .font(Typo.mono(10.5))
                    .lineSpacing(1.5)
                Spacer()
                if !store.browsedSnapshots.isEmpty {
                    Text("\(store.browsedSnapshots.count) versions").font(Typo.mono(10.5))
                }
            }
            .padding(.bottom, 34)
            Text("Your backups")
                .font(Typo.display(46)).kerning(-0.7)
            Text(subtitle)
                .font(Typo.display(46)).kerning(-0.7)
                .padding(.leading, 96)
                .lineLimit(1).minimumScaleFactor(0.5)
            if store.allSources.count > 1 {
                sourcePicker.padding(.top, 16)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 26)
        .padding(.bottom, 24)
    }

    /// Shown only when the repository holds more than one Mac's backups, e.g. on a replacement
    /// Mac restoring the old one's files.
    private var sourcePicker: some View {
        Menu {
            ForEach(store.allSources, id: \.self) { src in
                Button(store.label(for: src)) { Task { await store.browse(src) } }
            }
        } label: {
            Text("Backups from " + (store.currentBrowsedSource.map(store.label(for:)) ?? "…") + " ▾")
                .font(Typo.mono(10.5))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var subtitle: String {
        guard let oldest = store.browsedSnapshots.map(\.startTime).min() else { return "on their way." }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: oldest),
                                                   to: Calendar.current.startOfDay(for: .now)).day ?? 0
        switch days {
        case 0: return "from today."
        case 1: return "since yesterday."
        default: return "over \(days + 1) days."
        }
    }

    private var groups: [DayGroup] {
        let cal = Calendar.current
        var result: [DayGroup] = []
        for snap in store.browsedSnapshots.sorted(by: { $0.startTime > $1.startTime }) {
            let day = cal.startOfDay(for: snap.startTime)
            if result.last?.day == day {
                result[result.count - 1].items.append(snap)
            } else {
                result.append(DayGroup(day: day, items: [snap]))
            }
        }
        return result
    }

    /// Size change versus the previous (older) version, keyed by snapshot id.
    private var deltas: [String: Int64] {
        let sorted = store.browsedSnapshots.sorted { $0.startTime > $1.startTime }
        var out: [String: Int64] = [:]
        for (i, snap) in sorted.enumerated() where i + 1 < sorted.count {
            if let a = snap.summary?.size, let b = sorted[i + 1].summary?.size { out[snap.id] = a - b }
        }
        return out
    }

    private var list: some View {
        let changes = deltas
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.items) { snap in
                            SnapshotRow(snapshot: snap, delta: changes[snap.id])
                            Rectangle().fill(Ink.black).frame(height: 0.5)
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(dayTitle(group.day)).font(Typo.text(13, .medium))
                            Rule()
                        }
                        .padding(.top, 22)
                        .background(Ink.paper)
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(store.isBusy ? "The first backup" : "No backups")
                .font(Typo.display(30)).kerning(-0.5)
            Text(store.isBusy ? "is on its way." : "yet.")
                .font(Typo.display(30)).kerning(-0.5)
                .padding(.leading, 52)
            Text(store.isBusy
                 ? "It appears here as soon as it finishes. Every hour after that adds a version you can open."
                 : "Once the first backup finishes, every version is listed here.")
                .font(Typo.mono(10.5))
                .frame(maxWidth: 360, alignment: .leading)
                .padding(.top, 14)
            if store.isBusy, let f = store.fraction {
                VStack(alignment: .leading, spacing: 8) {
                    RuleBar(fraction: f)
                    Text("\(Fmt.percent(f)) · \(Fmt.size(store.doneBytes)) of \(Fmt.size(store.totalBytes))")
                        .font(Typo.mono(10.5)).monospacedDigit()
                }
                .frame(maxWidth: 360)
                .padding(.top, 22)
            }
            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let err = mounts.error {
                Text("Couldn't open: \(err)").lineLimit(2)
            } else {
                Text("Opened backups are read-only. Eject them when you're done.")
            }
            Spacer()
            if !mounts.mounts.isEmpty {
                Button("Eject all") { mounts.mounts.keys.forEach(mounts.unmount) }
                    .buttonStyle(TextLinkStyle())
            }
        }
        .font(Typo.mono(10.5))
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
    }

    private func dayTitle(_ day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "Today" }
        if cal.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
}

private struct SnapshotRow: View {
    let snapshot: SnapshotItem
    let delta: Int64?
    @Environment(MountManager.self) private var mounts
    @Environment(BackupStore.self) private var store

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            Text(snapshot.startTime.formatted(date: .omitted, time: .shortened))
                .font(Typo.display(22))
                .monospacedDigit()
                .frame(width: 124, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(meta).monospacedDigit()
                if let tags { Text(tags) }
            }
            .font(Typo.mono(10.5))
            Spacer(minLength: 12)
            controls
        }
        .padding(.vertical, 12)
    }

    private var meta: String {
        var parts = ["\(Fmt.size(snapshot.summary?.size))", "\(Fmt.count(snapshot.summary?.files)) files"]
        if let delta { parts.append(Fmt.delta(delta)) }
        return parts.joined(separator: " · ")
    }

    /// Kopia retention reasons look like "latest-1", "hourly-3", "daily-1".
    private var tags: String? {
        let reasons = snapshot.retention ?? []
        var out: [String] = []
        if reasons.contains("latest-1") { out.append("Latest") }
        for kind in ["daily", "weekly", "monthly", "annual"] where reasons.contains(where: { $0.hasPrefix(kind + "-") }) {
            out.append(kind == "annual" ? "yearly" : kind)
        }
        if let failed = snapshot.summary?.numFailed, failed > 0 { out.append("\(failed) skipped") }
        guard !out.isEmpty else { return nil }
        let joined = out.joined(separator: ", ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }

    @ViewBuilder private var controls: some View {
        if mounts.busyRoot == snapshot.rootID {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Opening").font(Typo.mono(10.5))
            }
        } else if mounts.isMounted(snapshot.rootID) {
            HStack(spacing: 14) {
                Button("Eject") { mounts.unmount(snapshot.rootID) }
                    .buttonStyle(TextLinkStyle())
                Button("Show in Finder") { mounts.reveal(snapshot.rootID) }
                    .buttonStyle(FrameButtonStyle(emphasized: true, compact: true))
            }
        } else {
            Button("Open in Finder →") { mounts.open(snapshot, config: store.config) }
                .buttonStyle(TextLinkStyle())
        }
    }
}
