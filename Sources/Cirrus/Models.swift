import Foundation

// Shapes of the Kopia server's /api/v1 responses (only the fields Cirrus uses).

struct SourceID: Codable, Hashable {
    var host: String
    var userName: String
    var path: String

    var queryItems: [URLQueryItem] {
        [URLQueryItem(name: "userName", value: userName),
         URLQueryItem(name: "host", value: host),
         URLQueryItem(name: "path", value: path)]
    }
}

struct SourcesResponse: Decodable {
    var localUsername: String?
    var localHost: String?
    var sources: [SourceInfo]
}

struct SourceInfo: Decodable {
    var source: SourceID
    var status: String
    var schedule: Schedule?
    var lastSnapshot: LastSnapshot?
    var nextSnapshotTime: Date?
    var upload: UploadCounters?
    var currentTask: String?

    struct Schedule: Decodable {
        var intervalSeconds: Int?
    }
}

struct LastSnapshot: Decodable {
    var id: String
    var startTime: Date
    var endTime: Date?
    var stats: SnapshotStats?
    var incomplete: String?      // "checkpoint" while a long backup is still running
}

struct SnapshotStats: Decodable {
    var totalSize: Int64?
    var fileCount: Int64?
    var dirCount: Int64?
    var errorCount: Int64?
    var ignoredErrorCount: Int64?
}

struct UploadCounters: Decodable {
    var cachedBytes: Int64?
    var hashedBytes: Int64?
    var uploadedBytes: Int64?
    var estimatedBytes: Int64?
    var cachedFiles: Int64?
    var hashedFiles: Int64?
    var estimatedFiles: Int64?
    var errors: Int64?
    var ignoredErrors: Int64?
    var directory: String?
    var lastErrorPath: String?
    var lastError: String?
}

struct SnapshotsResponse: Decodable {
    var snapshots: [SnapshotItem]
}

struct SnapshotItem: Decodable, Identifiable, Hashable {
    var id: String
    var startTime: Date
    var endTime: Date?
    var summary: Summary?
    var rootID: String
    var retention: [String]?
    var incomplete: String?

    struct Summary: Decodable, Hashable {
        var size: Int64?
        var files: Int64?
        var dirs: Int64?
        var numFailed: Int64?
    }
}

/// One entry of the engine's task list (`/api/v1/tasks`). Snapshot tasks are described as
/// "user@host:/path at <time>"; failed ones carry the error.
struct EngineTask: Decodable {
    var id: String
    var kind: String
    var description: String
    var status: String          // RUNNING, SUCCESS, FAILED, CANCELED
    var startTime: Date
    var endTime: Date?
    var errorMessage: String?

    func isSnapshot(of source: SourceID) -> Bool {
        kind == "Snapshot" && description.hasPrefix("\(source.userName)@\(source.host):\(source.path) at ")
    }
}

struct TasksResponse: Decodable {
    var tasks: [EngineTask]
}

struct RepoStatus: Decodable {
    var connected: Bool
    var storage: String?
    var description: String?
}

/// Kopia's notification lines in the engine log: `NOTIFICATION: {"subject":…,"severity":…,"body":…}`.
struct EngineNotification: Decodable {
    var subject: String
    var severity: Int
    var body: String?
}

enum KopiaDate {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Kopia emits RFC 3339 with up to nanosecond precision; Foundation handles milliseconds.
    static func parse(_ raw: String) -> Date? {
        var s = raw
        if let dot = s.firstIndex(of: ".") {
            var end = s.index(after: dot)
            while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
            let digits = String(s[s.index(after: dot)..<end].prefix(3))
            let padded = digits.padding(toLength: 3, withPad: "0", startingAt: 0)
            s = String(s[..<dot]) + "." + padded + String(s[end...])
        }
        return withFraction.date(from: s) ?? plain.date(from: s)
    }

    static func decode(_ decoder: Decoder) throws -> Date {
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        guard let d = parse(s) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unrecognized date \(s)")
        }
        return d
    }

    /// Kopia uses Go's zero time for "never".
    static func meaningful(_ d: Date?) -> Date? {
        guard let d, d.timeIntervalSince1970 > 946_684_800 else { return nil }
        return d
    }
}
