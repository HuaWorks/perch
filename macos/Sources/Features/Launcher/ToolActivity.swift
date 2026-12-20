import Foundation
import SQLite3
import Darwin

enum ToolActivity: Int, Comparable {
    case closed, running, processing, waiting

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .closed: return "未启动"
        case .running: return "已启动"
        case .processing: return "执行中"
        case .waiting: return "待回复"
        }
    }
}

private func writerIsLive(_ url: URL) -> Bool {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    // F_GETLK inspects the writer's lock without taking or releasing it.
    var lock = flock()
    lock.l_type = Int16(F_WRLCK)
    lock.l_whence = Int16(SEEK_SET)
    return fcntl(fd, F_GETLK, &lock) == 0 && lock.l_type != Int16(F_UNLCK)
}

private func children(_ dir: URL, keys: [URLResourceKey] = []) -> [URL] {
    (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                   options: .skipsHiddenFiles)) ?? []
}

private func json(_ url: URL) -> Object? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? Object
}

actor LocalSessionActivity {
    private let home: URL
    private let codexDir: URL
    private let claudeDir: URL
    private var harnessCache: [URL: (Date, ToolActivity)] = [:]
    private var codexCache: [URL: CodexTurnCursor] = [:]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        codexDir = environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex")
        claudeDir = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude")
    }

    func snapshot(launched: [Tool: Date]) -> [Tool: ToolActivity] {
        var result: [Tool: ToolActivity] = [:]
        for tool in Tool.allCases {
            guard let launch = launched[tool] else {
                result[tool] = .closed
                if tool == .codex { codexCache.removeAll() }
                if tool == .deepSeek { harnessCache.removeAll() }
                continue
            }
            switch tool {
            case .claude: result[tool] = claude(launch)
            case .codex: result[tool] = codex(launch)
            case .deepSeek: result[tool] = harness(launch)
            case .cursor, .antigravity, .zcode, .vscode: result[tool] = .running
            }
        }
        return result
    }

    private func claude(_ launch: Date) -> ToolActivity {
        var state = ToolActivity.running
        for file in children(claudeDir.appendingPathComponent("sessions")) where file.pathExtension == "json" {
            guard let pid = Int32(file.deletingPathExtension().lastPathComponent), pid > 0,
                  kill(pid, 0) == 0, let session = json(file), session["pid"] as? Int32 == pid,
                  session["entrypoint"] as? String == "claude-desktop",
                  let started = session["startedAt"] as? Double, started / 1000 >= launch.timeIntervalSince1970 - 1 else { continue }
            switch session["status"] as? String {
            case "waiting": return .waiting
            case "busy": state = .processing
            default: break
            }
        }
        return state
    }

    private func harness(_ launch: Date) -> ToolActivity {
        let root = home.appendingPathComponent(".dsh")
        let directory = root.appendingPathComponent("storages/session_projcache/sessions")
        var active: [String: ToolActivity] = [:]
        let files = children(directory, keys: [.contentModificationDateKey])
        for file in files where file.pathExtension == "json" {
            guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified >= launch else { continue }
            if harnessCache[file]?.0 != modified {
                guard let rows = (json(file)?["record"] as? Object)?["rows"] as? Object else { continue }
                func value(_ key: String) -> Object? { (rows[key] as? Object)?["val"] as? Object }
                var state = ToolActivity.running
                if value("turnBoundary")?["openTurnStartSeq"] is NSNumber {
                    let questions = value("userQuestions")?["questions"] as? Object
                    state = (questions?["active"] as? [Any])?.isEmpty == false ? .waiting : .processing
                }
                harnessCache[file] = (modified, state)
            }
            if let state = harnessCache[file]?.1, state > .running {
                active[file.deletingPathExtension().lastPathComponent] = state
            }
        }
        guard !active.isEmpty else { return .running }
        // A checkpoint can outlive a crashed session. Only count sessions with an actual writer.
        let projects = children(root.appendingPathComponent("sessions"))
        return active.reduce(.running) { state, entry in
            let live = projects.contains { writerIsLive($0.appendingPathComponent(entry.key + "/session.lock")) }
            return live ? max(state, entry.value) : state
        }
    }

    private func codex(_ launch: Date) -> ToolActivity {
        let locks = children(codexDir.appendingPathComponent("thread-writer-locks"))
            .filter { $0.pathExtension == "lock" && writerIsLive($0) }
        guard !locks.isEmpty else { codexCache.removeAll(); return .running }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(codexDir.appendingPathComponent("state_5.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return .running }
        let sql = "SELECT rollout_path FROM threads WHERE id=? AND originator='Codex Desktop' AND coalesce(thread_source,'user')='user'"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .running }
        var liveFiles = Set<URL>()
        var state = ToolActivity.running
        for lock in locks {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, lock.deletingPathExtension().lastPathComponent, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW, let path = sqlite3_column_text(stmt, 0) else { continue }
            let url = URL(fileURLWithPath: String(cString: path))
            liveFiles.insert(url)
            state = max(state, rolloutActivity(url, since: launch))
        }
        codexCache = codexCache.filter { liveFiles.contains($0.key) }
        return state
    }

    private func rolloutActivity(_ url: URL, since launch: Date) -> ToolActivity {
        guard let file = try? FileHandle(forReadingFrom: url) else { return .running }
        defer { try? file.close() }
        do {
            let size = try file.seekToEnd()
            var cursor: CodexTurnCursor
            if let saved = codexCache[url], saved.launch == launch, saved.offset <= size {
                if saved.offset == size { return saved.activity }
                cursor = saved
            } else {
                cursor = try CodexTurnCursor(file: file, end: size, launch: launch)
            }
            try cursor.update(file: file, end: size)
            codexCache[url] = cursor
            return cursor.activity
        } catch { return .running }
    }
}
