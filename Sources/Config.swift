import Foundation

/// the engine's own global config file, read and written from the app: connectors, custom agents and pinned notes live in it
extension Store {
    /// where the engine keeps its global config, as the engine itself reports it
    func configFolder() async -> URL? {
        guard let dirs = try? await engine.call("/api/config") as? [[String: Any]],
              let dir = dirs.first(where: { $0["type"] as? String == "directory" })?["path"] as? String else { return nil }
        return URL(fileURLWithPath: dir, isDirectory: true)
    }

    func configFile() async -> URL? {
        let folder: URL?
        if let configDir { folder = configDir } else { folder = await configFolder() }
        return folder.map { $0.appendingPathComponent($0.lastPathComponent + ".json") }
    }

    func readConfig() async -> [String: Any] {
        guard let file = await configFile(), let d = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }

    /// change the config and write it back; the engine picks the file up on its own. a file that is not plain JSON
    /// (a hand edit with comments, a broken save) is left alone rather than overwritten
    @discardableResult
    func editConfig(_ change: (inout [String: Any]) -> Void) async -> Bool {
        guard let file = await configFile() else { toast("The engine's settings are not reachable."); return false }
        let old = try? Data(contentsOf: file)
        var config: [String: Any] = [:]
        if let old {
            guard let parsed = try? JSONSerialization.jsonObject(with: old) as? [String: Any] else {
                toast("The engine's settings file is not plain JSON. Fix it by hand: \(Store.short(file.path))")
                return false
            }
            config = parsed
        }
        change(&config)
        guard let out = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) else { return false }
        if out == old { return true }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try out.write(to: file, options: .atomic)
            return true
        } catch { toast(error.localizedDescription); return false }
    }

    /// the folder engine calls are made for when no session is open: connectors and agents are the same everywhere
    var anywhere: String { directory ?? FileManager.default.homeDirectoryForCurrentUser.path }
    func here(_ dir: String? = nil) -> [(String, String)] { [("location[directory]", dir ?? anywhere)] }
}

/// one short command on this Mac, off the main thread: git and gh for the pull request panel
enum Run {
    struct Result { let status: Int32; let out: String; let err: String; var ok: Bool { status == 0 } }

    /// GUI apps start with a bare PATH; the usual homes of developer tools are added so git, gh and node are found
    static let path: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let have = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":").filter { !$0.isEmpty }
        var seen = Set<String>()
        return (have + extra).filter { seen.insert($0).inserted }.joined(separator: ":")
    }()

    static func find(_ tool: String) -> String? {
        path.components(separatedBy: ":").map { $0 + "/" + tool }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func tool(_ exe: String, _ args: [String], in dir: String?, limit: TimeInterval = 30) async -> Result {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                if let dir { p.currentDirectoryURL = URL(fileURLWithPath: dir) }
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = path
                env["GH_PROMPT_DISABLED"] = "1"; env["NO_COLOR"] = "1"; env["GIT_TERMINAL_PROMPT"] = "0"; env["GH_NO_UPDATE_NOTIFIER"] = "1"
                p.environment = env
                let out = Pipe(), err = Pipe()
                p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { cont.resume(returning: Result(status: -1, out: "", err: error.localizedDescription)); return }
                let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: timer)
                // read both pipes while the process runs, or a chatty one fills its pipe and never exits
                var o = Data(), e = Data()
                let group = DispatchGroup()
                group.enter(); DispatchQueue.global().async { o = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                group.enter(); DispatchQueue.global().async { e = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                p.waitUntilExit(); group.wait(); timer.cancel()
                cont.resume(returning: Result(status: p.terminationStatus, out: String(data: o, encoding: .utf8) ?? "", err: String(data: e, encoding: .utf8) ?? ""))
            }
        }
    }
}
