import Foundation
import SQLite3

/// SQLite storage for a library's catalog: one row per photo, so a flag or rating writes one row
/// instead of rewriting the whole catalog. Lives in the library's meta folder, which is always on
/// this Mac (a NAS library keeps it in ~/Library/Caches), so SQLite never runs over SMB.
/// Not thread-safe on its own: Catalog uses it from its serial writer queue (and `load` after a flush).
final class CatalogStore: @unchecked Sendable {
    static let schemaVersion = 1
    private var db: OpaquePointer?
    let url: URL

    init?(directory: URL) {
        url = directory.appendingPathComponent("catalog.sqlite")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db); return nil
        }
        sqlite3_busy_timeout(db, 5000)
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=NORMAL")
        exec("""
            CREATE TABLE IF NOT EXISTS records (rel TEXT PRIMARY KEY, folder TEXT NOT NULL, data BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS records_folder ON records(folder);
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
            """)
        exec("INSERT OR IGNORE INTO meta(key, value) VALUES('schema', '\(Self.schemaVersion)')")
    }

    deinit { sqlite3_close(db) }

    var isEmpty: Bool { count == 0 }

    var count: Int {
        var n = 0
        query("SELECT COUNT(*) FROM records") { n = Int(sqlite3_column_int64($0, 0)) }
        return n
    }

    /// Every record, decoded in one pass (the rows' JSON joined into one array is much faster than per-row decoding).
    func loadAll() -> [PhotoRecord] {
        var joined = Data("[".utf8)
        var first = true
        query("SELECT data FROM records") { stmt in
            guard let p = sqlite3_column_blob(stmt, 0) else { return }
            if !first { joined.append(0x2C) }   // ","
            joined.append(p.assumingMemoryBound(to: UInt8.self), count: Int(sqlite3_column_bytes(stmt, 0)))
            first = false
        }
        joined.append(0x5D)   // "]"
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let all = try? dec.decode([PhotoRecord].self, from: joined) { return all }
        // A damaged row shouldn't hide the rest: fall back to row by row.
        var out: [PhotoRecord] = []
        query("SELECT data FROM records") { stmt in
            guard let p = sqlite3_column_blob(stmt, 0) else { return }
            let d = Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 0)))
            if let r = try? dec.decode(PhotoRecord.self, from: d) { out.append(r) }
        }
        return out
    }

    /// Writes changed rows and deletes removed ones in one transaction.
    @discardableResult
    func write(upserts: [PhotoRecord], deletes: [String]) -> Bool {
        guard !upserts.isEmpty || !deletes.isEmpty else { return true }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.sortedKeys]
        exec("BEGIN IMMEDIATE")
        var ok = true
        if !upserts.isEmpty {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO records(rel, folder, data) VALUES(?, ?, ?)", -1, &stmt, nil) == SQLITE_OK {
                for r in upserts {
                    guard let data = try? enc.encode(r) else { continue }
                    sqlite3_bind_text(stmt, 1, r.rel, -1, Self.transient)
                    sqlite3_bind_text(stmt, 2, r.folder, -1, Self.transient)
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), Self.transient) }
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                    sqlite3_reset(stmt)
                }
            } else { ok = false }
            sqlite3_finalize(stmt)
        }
        if !deletes.isEmpty {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM records WHERE rel = ?", -1, &stmt, nil) == SQLITE_OK {
                for rel in deletes {
                    sqlite3_bind_text(stmt, 1, rel, -1, Self.transient)
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                    sqlite3_reset(stmt)
                }
            } else { ok = false }
            sqlite3_finalize(stmt)
        }
        exec(ok ? "COMMIT" : "ROLLBACK")
        return ok
    }

    // MARK: Helpers

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    @discardableResult
    private func exec(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }

    private func query(_ sql: String, row: (OpaquePointer) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return }
        while sqlite3_step(s) == SQLITE_ROW { row(s) }
        sqlite3_finalize(s)
    }
}
