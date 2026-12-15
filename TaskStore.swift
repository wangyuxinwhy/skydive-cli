import Foundation
import SQLite3

struct SkydiveTask: Equatable {
    let id: Int
    let state: String
    let source: String
    let request: String
    let reason: String?
    let created: Double?
    let deactivated: Double?

    var isActive: Bool { state != "done" }
}

struct StoreSnapshot: Equatable {
    let maxTaskId: Int
    let activeTasks: [SkydiveTask]
}

protocol TaskTracker {
    var available: Bool { get }
    func snapshot() -> StoreSnapshot?
    func tasks(after id: Int) -> [SkydiveTask]
    func task(id: Int) -> SkydiveTask?
}

final class SQLiteTaskStore: TaskTracker {
    private let dbPath: String?

    init(dbPath: String? = SQLiteTaskStore.discoverDatabasePath()) {
        self.dbPath = dbPath
    }

    var available: Bool { dbPath != nil }

    static func discoverDatabasePath() -> String? {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.openai.sky.dive/Tasks")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return nil }

        let candidates: [(String, Date)] = entries.compactMap { dir in
            let db = dir.appendingPathComponent("primary.sqlite3")
            guard FileManager.default.isReadableFile(atPath: db.path) else { return nil }
            let wal = dir.appendingPathComponent("primary.sqlite3-wal")
            let dbDate = (try? db.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let walDate = (try? wal.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (db.path, max(dbDate, walDate))
        }
        return candidates.max(by: { $0.1 < $1.1 })?.0
    }

    private func withReadOnlyDB<T>(_ body: (OpaquePointer) -> T?) -> T? {
        guard let path = dbPath else { return nil }
        let uri = "file:\(path)?mode=ro"
        var db: OpaquePointer?
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let handle = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 400)
        return body(handle)
    }

    private func decodeTask(id: Int, blob: Data) -> SkydiveTask? {
        guard let obj = try? JSONSerialization.jsonObject(with: blob) as? [String: Any],
              let state = obj["state"] as? String else { return nil }
        return SkydiveTask(
            id: id,
            state: state,
            source: obj["source"] as? String ?? "",
            request: obj["request"] as? String ?? "",
            reason: obj["reason"] as? String,
            created: obj["created"] as? Double,
            deactivated: obj["deactivated"] as? Double
        )
    }

    private func queryTasks(sql: String, bindInt: Int? = nil) -> [SkydiveTask]? {
        withReadOnlyDB { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            if let bindInt { sqlite3_bind_int64(stmt, 1, sqlite3_int64(bindInt)) }
            var results: [SkydiveTask] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Int(sqlite3_column_int64(stmt, 0))
                let bytes = sqlite3_column_bytes(stmt, 1)
                guard bytes > 0, let ptr = sqlite3_column_blob(stmt, 1) else { continue }
                let data = Data(bytes: ptr, count: Int(bytes))
                if let task = decodeTask(id: id, blob: data) {
                    results.append(task)
                }
            }
            return results
        }
    }

    func snapshot() -> StoreSnapshot? {
        guard let recent = queryTasks(sql: "SELECT id, record FROM tasks ORDER BY id DESC LIMIT 50") else {
            return nil
        }
        let maxId = recent.first?.id ?? 0
        let active = recent.filter { $0.isActive }.reversed()
        return StoreSnapshot(maxTaskId: maxId, activeTasks: Array(active))
    }

    func tasks(after id: Int) -> [SkydiveTask] {
        queryTasks(sql: "SELECT id, record FROM tasks WHERE id > ? ORDER BY id ASC", bindInt: id) ?? []
    }

    func task(id: Int) -> SkydiveTask? {
        queryTasks(sql: "SELECT id, record FROM tasks WHERE id = ? LIMIT 1", bindInt: id)?.first
    }
}
