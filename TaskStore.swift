import Foundation
import SQLite3

final class SQLiteTaskStore: TaskTracker {
    private static let busyTimeoutMs: Int32 = 400
    private let dbPathProvider: () -> String?

    init(dbPath: String? = nil) {
        if let dbPath {
            self.dbPathProvider = { dbPath }
        } else {
            self.dbPathProvider = SQLiteTaskStore.discoverDatabasePath
        }
    }

    static func discoverDatabasePath() -> String? {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.openai.sky.dive/Tasks")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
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

    private func withReadOnlyDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        guard let path = dbPathProvider() else {
            throw TaskStoreError.notFound
        }
        let uri = "file:\(path)?mode=ro"
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close(db) }
            throw TaskStoreError.openFailed(rc)
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, SQLiteTaskStore.busyTimeoutMs)
        return try body(handle)
    }

    private func decodeTask(id: Int, blob: Data) -> SkydiveTask? {
        guard let obj = try? JSONSerialization.jsonObject(with: blob) as? [String: Any],
              let rawState = obj["state"] as? String else {
            return nil
        }
        return SkydiveTask(
            id: id,
            state: NativeTaskState(state: rawState, reason: obj["reason"] as? String),
            source: obj["source"] as? String ?? "",
            request: obj["request"] as? String ?? "",
            created: obj["created"] as? Double,
            deactivated: obj["deactivated"] as? Double
        )
    }

    private func queryInt(_ db: OpaquePointer, sql: String) throws -> Int {
        var stmt: OpaquePointer?
        let prep = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prep == SQLITE_OK, let stmt else {
            throw TaskStoreError.queryFailed(prep)
        }
        defer { sqlite3_finalize(stmt) }

        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else {
            throw TaskStoreError.queryFailed(step)
        }
        let value = Int(sqlite3_column_int64(stmt, 0))
        let done = sqlite3_step(stmt)
        guard done == SQLITE_DONE else {
            throw TaskStoreError.queryFailed(done)
        }
        return value
    }

    private func queryTasks(_ db: OpaquePointer, sql: String, bindInt: Int? = nil) throws -> (tasks: [SkydiveTask], decodeFailures: Int) {
        var stmt: OpaquePointer?
        let prep = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prep == SQLITE_OK, let stmt else {
            throw TaskStoreError.queryFailed(prep)
        }
        defer { sqlite3_finalize(stmt) }

        if let bindInt {
            sqlite3_bind_int64(stmt, 1, sqlite3_int64(bindInt))
        }

        var results: [SkydiveTask] = []
        var failures = 0
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let id = Int(sqlite3_column_int64(stmt, 0))
                let bytes = sqlite3_column_bytes(stmt, 1)
                guard bytes > 0, let ptr = sqlite3_column_blob(stmt, 1) else {
                    failures += 1
                    continue
                }
                let data = Data(bytes: ptr, count: Int(bytes))
                if let task = decodeTask(id: id, blob: data) {
                    results.append(task)
                } else {
                    failures += 1
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw TaskStoreError.queryFailed(rc)
            }
        }
        return (results, failures)
    }

    func snapshot() throws -> StoreSnapshot {
        try withReadOnlyDB { db in
            // Use a read transaction so MAX(id) and the active scan share a single SQLite snapshot.
            let begin = sqlite3_exec(db, "BEGIN DEFERRED", nil, nil, nil)
            guard begin == SQLITE_OK else { throw TaskStoreError.queryFailed(begin) }
            defer { _ = sqlite3_exec(db, "COMMIT", nil, nil, nil) }

            let maxId = try queryInt(db, sql: "SELECT COALESCE(MAX(id), 0) FROM tasks")
            let (allTasks, failures) = try queryTasks(db, sql: "SELECT id, record FROM tasks ORDER BY id ASC")
            let active = allTasks.filter { $0.isActive }
            return StoreSnapshot(maxTaskId: maxId, activeTasks: active, decodeFailures: failures)
        }
    }

    func tasks(after id: Int) throws -> [SkydiveTask] {
        try withReadOnlyDB { db in
            try queryTasks(db, sql: "SELECT id, record FROM tasks WHERE id > ? ORDER BY id ASC", bindInt: id).tasks
        }
    }

    func task(id: Int) throws -> SkydiveTask? {
        try withReadOnlyDB { db in
            try queryTasks(db, sql: "SELECT id, record FROM tasks WHERE id = ? LIMIT 1", bindInt: id).tasks.first
        }
    }
}
