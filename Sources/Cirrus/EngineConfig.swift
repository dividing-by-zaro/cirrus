import Foundation

/// Connection details for the background Kopia server ("the engine"),
/// written by scripts/install-engine.sh.
struct EngineConfig: Codable {
    var port: Int
    var username: String
    var password: String
    var label: String
    var kopiaPath: String
    var logPath: String
    /// The Kopia repository config the engine uses (absent in engine.json files from before it was recorded).
    var kopiaConfig: String?

    var kopiaConfigPath: String {
        kopiaConfig ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/kopia/repository.config").path
    }

    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Cirrus", isDirectory: true)

    static var fileURL: URL {
        if let override = ProcessInfo.processInfo.environment["CIRRUS_ENGINE_CONFIG"] {
            return URL(fileURLWithPath: override)
        }
        return directory.appendingPathComponent("engine.json")
    }

    static func load() -> EngineConfig? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(EngineConfig.self, from: data)
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }
}
