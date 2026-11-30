import AppKit
import Observation

enum BackupPhase: Equatable {
    case notInstalled
    case connecting
    case engineDown(String)
    case waitingFirst
    case pending
    case uploading
    case upToDate
    case overdue
    case failed(String)         // the latest scheduled or manual backup failed
    case noSource(String)       // the engine has no backup for this Mac (user@host)
}

struct HourBucket: Identifiable {
    enum State { case none, ok, warning, running }
    let start: Date
    let state: State
    let count: Int
    var id: Date { start }
}

/// All backup state the UI shows, refreshed by polling the engine.
@MainActor @Observable
final class BackupStore {
    static let shared = BackupStore()

    private(set) var phase: BackupPhase = .connecting
    private(set) var source: SourceInfo?
    private(set) var snapshots: [SnapshotItem] = []         // finished backups only (no checkpoints)
    private(set) var lastComplete: LastSnapshot?
    /// Every backup source in the repository (other Macs too), for the restore window.
    private(set) var allSources: [SourceID] = []
    /// The source the restore window shows; nil means this Mac's own.
    private(set) var browsedSource: SourceID?
    private var otherSnapshots: [SnapshotItem] = []
    private(set) var repo: RepoStatus?
    private(set) var lastUpdated: Date?
    private(set) var uploadRate: Double = 0      // network bytes/s
    private(set) var progressRate: Double = 0    // processed bytes/s (for the ETA)
    private(set) var actionError: String?
    private(set) var openAtLogin = LoginItem.isEnabled
    private(set) var keepAwake = UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true
    private(set) var showPercentInMenuBar = UserDefaults.standard.bool(forKey: "showPercentInMenuBar")

    let config: EngineConfig?
    private let client: KopiaClient?
    private let isPreview: Bool
    private var pollTask: Task<Void, Never>?
    private var samples: [(t: Date, uploaded: Int64, done: Int64)] = []
    private var snapshotsFetchedAt: Date?
    private var lastRawSnapshotID: String?
    private var lastSeenSnapshotID: String??          // outer nil = not loaded yet
    private var downSince: Date?
    private var notifiedDown = false
    private var notifiedOverdue = false
    private var notifiedFailedTask: String?
    private var lastFailedTask: EngineTask?
    private var lastLogHeal: Date?
    private let power = PowerAssertion()
    private let logTail: EngineLogTail?

    init() {
        isPreview = false
        config = EngineConfig.load()
        if let config {
            client = KopiaClient(config: config)
            logTail = EngineLogTail(path: config.logPath)
            Self.ensureLogDirectory(config)
        } else {
            client = nil
            logTail = nil
            phase = .notInstalled
        }
        startPolling()
    }

    /// Static state for rendering design previews.
    init(preview phase: BackupPhase, source: SourceInfo?, snapshots: [SnapshotItem],
         uploadRate: Double = 0, progressRate: Double = 0, otherSources: [SourceID] = []) {
        isPreview = true
        config = nil
        client = nil
        logTail = nil
        self.phase = phase
        self.source = source
        self.snapshots = snapshots.filter { $0.incomplete == nil }
        self.lastComplete = Self.completeSnapshot(from: source?.lastSnapshot, list: snapshots)
        self.uploadRate = uploadRate
        self.progressRate = progressRate
        self.repo = RepoStatus(connected: true, storage: "s3", description: "MacBook Pro backup")
        self.lastUpdated = .now
        self.allSources = (source.map { [$0.source] } ?? []) + otherSources
    }

    // MARK: Polling

    private func startPolling() {
        guard client != nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let busy = self.phase == .uploading || self.phase == .pending
                try? await Task.sleep(for: .seconds(busy ? 3 : 10))
            }
        }
    }

    private var refreshChain: Task<Void, Never>?

    /// Runs one status check at a time, in order, so a slow older check can never finish after a
    /// newer one and put stale state back (for example "All backed up" during an upload).
    func refresh() async {
        guard client != nil, !isPreview else { return }
        let previous = refreshChain
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.performRefresh()
        }
        refreshChain = task
        await task.value
    }

    private func performRefresh() async {
        guard let client else { return }
        do {
            if repo == nil || phase == .connecting || isDown {
                let status = try await client.repoStatus()
                repo = status
                guard status.connected else { throw KopiaError.http(0, "The engine isn't connected to the backup repository.") }
            }
            let resp = try await client.sources()
            // Only this Mac's own sources: never show another machine's backups as this Mac's.
            let own = resp.sources.filter { $0.source.userName == resp.localUsername && $0.source.host == resp.localHost }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let mine = own.first { $0.source.path == home } ?? own.first
            // A different source than last time: drop everything cached for the old one.
            if mine?.source != source?.source {
                snapshots = []
                snapshotsFetchedAt = nil
                lastRawSnapshotID = nil
                lastFailedTask = nil
                lastComplete = nil
            }
            // Read before deciding anything: if the results can't be read, that's an error, not success.
            let tasks = own.isEmpty ? [] : try await client.tasks()
            source = mine
            allSources = resp.sources.map(\.source)
            // A Mac that has no backup of its own yet (say, a replacement being restored) starts
            // out browsing the first one in the repository.
            if mine == nil, browsedSource == nil, let first = allSources.first {
                await browse(first)
            }
            recordSample(mine?.upload)
            if let mine {
                let stale = snapshotsFetchedAt.map { Date().timeIntervalSince($0) > 300 } ?? true
                let rawID = mine.lastSnapshot?.id
                if stale || rawID != lastRawSnapshotID {
                    if let list = try? await client.snapshots(for: mine.source) {
                        snapshots = list.filter { $0.incomplete == nil }
                        snapshotsFetchedAt = .now
                        lastRawSnapshotID = rawID
                    }
                }
            }
            lastComplete = Self.completeSnapshot(from: mine?.lastSnapshot, list: snapshots)
            lastFailedTask = Self.newestFailure(own: own, main: mine?.source, mainComplete: lastComplete, tasks: tasks)
            handleTransitions(mine)
            phase = mine == nil
                ? .noSource("Kopia has no backup for \(resp.localUsername ?? "you")@\(resp.localHost ?? "this Mac"). Run install.sh to set one up.")
                : computePhase(mine)
            lastUpdated = .now
            downSince = nil
            notifiedDown = false
        } catch {
            samples.removeAll()
            uploadRate = 0
            phase = .engineDown(error.localizedDescription)
            if downSince == nil { downSince = .now }
            if let since = downSince, Date().timeIntervalSince(since) > 120, !notifiedDown {
                notifiedDown = true
                Notifier.post("Backups are paused", "The backup engine isn't running. Open Cirrus to restart it.")
            }
        }
        forwardEngineNotifications()
        await healDetachedLog()
        let uploading = phase == .uploading || phase == .pending
        power.update(shouldHold: keepAwake && uploading && PowerAssertion.onACPower)
    }

    /// The newest failed backup, across every folder this Mac backs up, that came after that
    /// folder's last good backup. Failures in a folder other than the main one name the folder.
    static func newestFailure(own: [SourceInfo], main: SourceID?, mainComplete: LastSnapshot?,
                              tasks: [EngineTask]) -> EngineTask? {
        var failures: [EngineTask] = []
        for s in own {
            guard let latest = tasks.filter({ $0.isSnapshot(of: s.source) && $0.status != "RUNNING" })
                .max(by: { $0.startTime < $1.startTime }), latest.status == "FAILED" else { continue }
            let lastGood = s.source == main ? mainComplete?.startTime : s.lastSnapshot?.startTime
            guard latest.startTime > (lastGood ?? .distantPast) else { continue }
            var t = latest
            if s.source != main {
                t.errorMessage = "\(s.source.path): \(latest.errorMessage ?? "the backup didn't finish.")"
            }
            failures.append(t)
        }
        return failures.max { $0.startTime < $1.startTime }
    }

    /// Versions shown in the restore window.
    var browsedSnapshots: [SnapshotItem] { isBrowsingOwn ? snapshots : otherSnapshots }
    var currentBrowsedSource: SourceID? { browsedSource ?? source?.source }
    private var isBrowsingOwn: Bool { browsedSource == nil || browsedSource == source?.source }

    func browse(_ src: SourceID) async {
        browsedSource = src == source?.source ? nil : src
        guard !isBrowsingOwn, let client else { return }
        otherSnapshots = []
        if let list = try? await client.snapshots(for: src) {
            otherSnapshots = list.filter { $0.incomplete == nil }
        }
    }

    func label(for src: SourceID) -> String {
        let sameHost = allSources.filter { $0.host == src.host }.count > 1
        let name = sameHost ? "\(src.host) · \(src.path)" : src.host
        return src == source?.source ? "\(name) (this Mac)" : name
    }

    func refreshSnapshots() async {
        if !isBrowsingOwn, let other = browsedSource { await browse(other) }
        guard let client, let src = source?.source else { return }
        if let list = try? await client.snapshots(for: src) {
            snapshots = list.filter { $0.incomplete == nil }
            snapshotsFetchedAt = .now
            lastComplete = Self.completeSnapshot(from: source?.lastSnapshot, list: snapshots)
        }
    }

    /// The newest *finished* backup. During a long first backup Kopia saves "checkpoint"
    /// snapshots every 45 minutes; those are partial and don't count.
    static func completeSnapshot(from last: LastSnapshot?, list: [SnapshotItem]) -> LastSnapshot? {
        if let last, last.incomplete == nil { return last }
        guard let s = list.filter({ $0.incomplete == nil }).max(by: { $0.startTime < $1.startTime }) else { return nil }
        return LastSnapshot(id: s.id, startTime: s.startTime, endTime: s.endTime,
                            stats: SnapshotStats(totalSize: s.summary?.size, fileCount: s.summary?.files,
                                                 dirCount: s.summary?.dirs, errorCount: nil,
                                                 ignoredErrorCount: s.summary?.numFailed))
    }

    private var isDown: Bool {
        if case .engineDown = phase { return true }
        return false
    }

    private func computePhase(_ s: SourceInfo?) -> BackupPhase {
        guard let s else { return .waitingFirst }
        switch s.status {
        case "UPLOADING": return .uploading
        case "PENDING": return .pending
        default:
            // A failure counts only if it came after the newest finished backup.
            if let failed = lastFailedTask {
                return .failed(failed.errorMessage ?? "The last backup didn't finish.")
            }
            guard let last = lastComplete else { return .waitingFirst }
            let age = Date().timeIntervalSince(last.endTime ?? last.startTime)
            let interval = Double(s.schedule?.intervalSeconds ?? 3600)
            return age > max(interval * 3, 3 * 3600) ? .overdue : .upToDate
        }
    }

    private func recordSample(_ u: UploadCounters?) {
        guard let u else {
            samples.removeAll(); uploadRate = 0; progressRate = 0
            return
        }
        let now = Date()
        let done = (u.cachedBytes ?? 0) + (u.hashedBytes ?? 0)
        samples.append((now, u.uploadedBytes ?? 0, done))
        samples.removeAll { now.timeIntervalSince($0.t) > 60 }
        if let first = samples.first, let last = samples.last {
            let dt = last.t.timeIntervalSince(first.t)
            if dt >= 5 {
                uploadRate = max(0, Double(last.uploaded - first.uploaded) / dt)
                progressRate = max(0, Double(last.done - first.done) / dt)
            }
        }
    }

    private func handleTransitions(_ s: SourceInfo?) {
        let newID = lastComplete?.id
        if let previous = lastSeenSnapshotID, previous == nil, newID != nil, let snap = lastComplete {
            Notifier.post("First backup complete",
                          "\(Fmt.size(snap.stats?.totalSize)) of your files are now safely in the cloud.")
        }
        lastSeenSnapshotID = .some(newID)

        if case .failed(let why) = computePhase(s), let task = lastFailedTask, notifiedFailedTask != task.id {
            notifiedFailedTask = task.id
            Notifier.post("Backup failed", String(why.prefix(220)))
        }

        if computePhase(s) == .overdue {
            if !notifiedOverdue, let last = lastSnapshotDate {
                notifiedOverdue = true
                Notifier.post("Backup overdue", "The last backup finished \(Fmt.relative(last)).")
            }
        } else {
            notifiedOverdue = false
        }
    }

    private func forwardEngineNotifications() {
        guard let logTail else { return }
        for n in logTail.newNotifications() where n.severity >= 10 {
            let body = (n.body ?? "").split(separator: "\n").prefix(3).joined(separator: " ")
            Notifier.post(n.subject, String(body.prefix(220)))
        }
    }

    /// launchd can't start the engine if its log folder is gone, so recreate it before any start.
    private static func ensureLogDirectory(_ config: EngineConfig) {
        let dir = URL(fileURLWithPath: config.logPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private var lastLogCheck: Date?

    /// If the log was deleted or renamed while the engine runs, the engine keeps writing to the old
    /// file and its alerts never reach Cirrus. Restart it (when idle, at most every 30 minutes) so it
    /// opens a fresh log at the right path.
    private func healDetachedLog() async {
        guard let logTail, let config else { return }
        // Never from the preview renderer or the self-test: those only look, they don't fix.
        let args = CommandLine.arguments
        guard !args.contains("--render-previews"), !args.contains("--self-test") else { return }
        switch phase {
        case .upToDate, .overdue, .failed, .waitingFirst: break
        default: return
        }
        if let last = lastLogHeal, Date().timeIntervalSince(last) < 1800 { return }
        var detached = logTail.isMissing
        if !detached, lastLogCheck.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
            lastLogCheck = .now
            let label = config.label, path = config.logPath
            detached = await Task.detached { EngineLog.isDetached(label: label, logPath: path) }.value
        }
        guard detached else { return }
        lastLogHeal = .now
        restartEngine()
    }

    // MARK: Actions

    func backUpNow() async {
        guard let client, let src = source?.source else { return }
        actionError = nil
        do {
            try await client.startUpload(src)
            phase = .pending
            await refresh()
        } catch {
            actionError = error.localizedDescription
        }
    }

    func cancelBackup() async {
        guard let client, let src = source?.source else { return }
        do {
            try await client.cancelUpload(src)
            await refresh()
        } catch {
            actionError = error.localizedDescription
        }
    }

    func restartEngine() {
        guard let config else { return }
        Self.ensureLogDirectory(config)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "-k", "gui/\(getuid())/\(config.label)"]
        try? p.run()
        phase = .connecting
        Task {
            try? await Task.sleep(for: .seconds(3))
            await refresh()
        }
    }

    func revealLog() {
        guard let config else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: config.logPath)])
    }

    func setOpenAtLogin(_ on: Bool) {
        LoginItem.set(on)
        openAtLogin = LoginItem.isEnabled
    }

    func setKeepAwake(_ on: Bool) {
        keepAwake = on
        UserDefaults.standard.set(on, forKey: "keepAwake")
        power.update(shouldHold: on && phase == .uploading && PowerAssertion.onACPower)
    }

    func setShowPercentInMenuBar(_ on: Bool) {
        showPercentInMenuBar = on
        UserDefaults.standard.set(on, forKey: "showPercentInMenuBar")
    }

    // MARK: Derived values

    var upload: UploadCounters? { source?.upload }
    var isBusy: Bool { phase == .uploading || phase == .pending }
    var canBackUp: Bool {
        switch phase {
        case .upToDate, .overdue, .failed, .waitingFirst: source != nil
        default: false
        }
    }
    var doneBytes: Int64 { (upload?.cachedBytes ?? 0) + (upload?.hashedBytes ?? 0) }
    var totalBytes: Int64 { upload?.estimatedBytes ?? 0 }
    var filesDone: Int64 { (upload?.cachedFiles ?? 0) + (upload?.hashedFiles ?? 0) }
    var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1, Double(doneBytes) / Double(totalBytes))
    }
    var eta: TimeInterval? {
        guard progressRate > 1, totalBytes > doneBytes else { return nil }
        return Double(totalBytes - doneBytes) / progressRate
    }
    var lastSnapshotDate: Date? { lastComplete.map { $0.endTime ?? $0.startTime } }
    var nextSnapshot: Date? { KopiaDate.meaningful(source?.nextSnapshotTime) }
    var isFirstBackup: Bool { lastComplete == nil }
    var protectedBytes: Int64? { lastComplete?.stats?.totalSize }
    var storageLabel: String {
        switch repo?.storage {
        case "s3": "Amazon S3"
        case "b2": "Backblaze B2"
        case "filesystem": "Local disk"
        case .some(let s): s.uppercased()
        case .none: "Cloud"
        }
    }

    var skippedFiles: Int64 {
        if isBusy { return (upload?.ignoredErrors ?? 0) + (upload?.errors ?? 0) }
        let stats = lastComplete?.stats
        return (stats?.ignoredErrorCount ?? 0) + (stats?.errorCount ?? 0)
    }

    var menuBarSymbol: String {
        switch phase {
        case .uploading, .pending: "icloud.and.arrow.up"
        case .upToDate: "checkmark.icloud"
        case .overdue, .failed, .noSource, .engineDown, .notInstalled: "exclamationmark.icloud"
        case .connecting, .waitingFirst: "icloud"
        }
    }

    var needsAttention: Bool {
        switch phase {
        case .overdue, .failed, .noSource, .engineDown, .notInstalled: true
        default: false
        }
    }

    var menuBarVariant: MenuBarIcon.Variant {
        if needsAttention { return .attention }
        return isBusy ? .uploading : .idle
    }

    var menuBarPercent: String? {
        guard phase == .uploading, let f = fraction else { return nil }
        return Fmt.percent(f)
    }

    /// The two-line headline; the second line is set indented, editorial style.
    func heroLines(now: Date = .now) -> (String, String) {
        func ago(_ d: Date?) -> String {
            guard let d else { return "" }
            let r = Fmt.relative(d, now: now)
            return r.prefix(1).uppercased() + r.dropFirst() + "."
        }
        switch phase {
        case .notInstalled: return ("Engine not", "set up.")
        case .connecting: return ("Connecting", "to the engine.")
        case .engineDown: return ("Backups are", "paused.")
        case .waitingFirst: return ("Ready for the", "first backup.")
        case .pending: return ("Looking for", "changes.")
        case .uploading: return isFirstBackup ? ("First backup", "in progress.") : ("Backing up", "your changes.")
        case .upToDate: return ("All backed up.", ago(lastSnapshotDate))
        case .overdue: return ("Backup overdue.", ago(lastSnapshotDate))
        case .failed: return ("Last backup", "failed.")
        case .noSource: return ("No backup for", "this Mac.")
        }
    }

    /// One plain sentence under the headline.
    func heroDetail(now: Date = .now) -> String {
        switch phase {
        case .notInstalled:
            return "Run scripts/install-engine.sh to install the backup engine."
        case .connecting:
            return "Talking to the backup engine."
        case .engineDown(let why):
            return why
        case .waitingFirst:
            return nextSnapshot.map { "Starts \(Fmt.clock($0))." } ?? "Starts shortly."
        case .pending:
            return "Comparing your files with the last backup."
        case .uploading:
            if let last = lastSnapshotDate { return "Last backup finished \(Fmt.relative(last, now: now))." }
            return "This one takes a while. After it, only changes upload."
        case .upToDate:
            return "Every hour, only what changed is uploaded."
        case .overdue:
            return "Backups run hourly while the Mac is awake and online."
        case .failed(let why):
            let last = lastSnapshotDate.map { " Last good backup: \(Fmt.relative($0, now: now))." } ?? ""
            var reason = String(why.prefix(160)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let end = reason.last, !".!?".contains(end) { reason += "." }
            return reason + last
        case .noSource(let why):
            return why
        }
    }

    var heroTitle: String { heroLines().0 + " " + heroLines().1 }

    func hourlyBuckets(now: Date = .now) -> [HourBucket] {
        let cal = Calendar.current
        let thisHour = cal.dateInterval(of: .hour, for: now)?.start ?? now
        return (0..<24).map { i in
            let start = thisHour.addingTimeInterval(Double(i - 23) * 3600)
            let end = start.addingTimeInterval(3600)
            let inHour = snapshots.filter { $0.startTime >= start && $0.startTime < end }
            let state: HourBucket.State
            if inHour.isEmpty {
                state = (i == 23 && isBusy) ? .running : .none
            } else if inHour.contains(where: { ($0.summary?.numFailed ?? 0) > 0 }) {
                state = .warning
            } else {
                state = .ok
            }
            return HourBucket(start: start, state: state, count: inHour.count)
        }
    }
}
