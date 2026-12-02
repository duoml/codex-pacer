import Foundation
import SQLite3

/// Read-only, bounded access to an app's SQLite database, for a reader that
/// must never change the file or hold up its writer: the snapshot of a quiet
/// file or a live WAL, no file ever created, and a budget on every query.
struct LocalSQLiteReader {
    enum Failure: Error { case missing, unavailable, incompatible, retrySoon }

    let files: any PlatformFileSystem
    init(files: any PlatformFileSystem) { self.files = files }

    /// Reads `url` in one consistent state. Without WAL sidecars the file is
    /// opened immutable; with both it is opened so the shared map stays read-only.
    /// A file that changes identity under the read is retried by the caller.
    func snapshot<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard files.metadata(url.deletingLastPathComponent())?.isDirectory == true,
              let before = files.metadata(url), before.isRegularFile else { throw Failure.missing }
        let wal = URL(fileURLWithPath: url.path + "-wal"), shm = URL(fileURLWithPath: url.path + "-shm")
        switch (files.metadata(wal), files.metadata(shm)) {
        case (nil, nil):
            let journal = URL(fileURLWithPath: url.path + "-journal")
            guard files.metadata(journal) == nil else { throw Failure.retrySoon }
            let result = Result { try read(url.absoluteString + "?immutable=1", body) }
            guard files.metadata(url) == before, files.metadata(wal) == nil, files.metadata(shm) == nil,
                  files.metadata(journal) == nil else { throw Failure.retrySoon }
            return try result.get()
        case let (walStamp?, shmStamp?) where walStamp.isRegularFile && shmStamp.isRegularFile:
            let result = Result { try read(url.absoluteString + "?readonly_shm=1", body) }
            guard files.metadata(url)?.identity == before.identity, files.metadata(wal)?.identity == walStamp.identity,
                  files.metadata(shm)?.identity == shmStamp.identity else { throw Failure.retrySoon }
            return try result.get()
        default:
            throw Failure.retrySoon
        }
    }

    // SQLite opens the WAL with CREATE even for a read-only main database. Use the
    // platform VFS for normal locking, but forbid creating a WAL if the writer closes
    // between the metadata check and SQLite's open. readonly_shm covers its shared map.
    private static let platformVFS = sqlite3_vfs_find(nil)
    private static let readOnlyVFS: String? = {
        let name: StaticString = "pacer-local-readonly"
        guard let platform = platformVFS else { return nil }
        let vfs = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
        vfs.initialize(to: platform.pointee)
        vfs.pointee.zName = UnsafeRawPointer(name.utf8Start).assumingMemoryBound(to: CChar.self)
        vfs.pointee.xOpen = { _, path, file, flags, actual in
            guard let platform = LocalSQLiteReader.platformVFS, let open = platform.pointee.xOpen else { return SQLITE_CANTOPEN }
            guard flags & (SQLITE_OPEN_MAIN_DB | SQLITE_OPEN_WAL) != 0 else { return SQLITE_READONLY }
            let readOnly = (flags & ~(SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE)) | SQLITE_OPEN_READONLY
            return open(platform, path, file, readOnly, actual)
        }
        vfs.pointee.xDelete = { _, _, _ in SQLITE_READONLY }
        guard sqlite3_vfs_register(vfs, 0) == SQLITE_OK else { vfs.deallocate(); return nil }
        return name.description
    }()

    private func read<T>(_ uri: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard let vfs = Self.readOnlyVFS else { throw Failure.unavailable }
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_URI
        let result = sqlite3_open_v2(uri, &connection, flags, vfs)
        defer { sqlite3_close(connection) }
        guard result == SQLITE_OK, let db = connection else { throw Failure.unavailable }
        sqlite3_busy_timeout(db, 25)
        guard sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN", nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
        var budget = Budget()
        return try withUnsafeMutablePointer(to: &budget) { pointer in
            sqlite3_progress_handler(db, 1000, { context in
                guard let budget = context?.assumingMemoryBound(to: Budget.self) else { return 1 }
                budget.pointee.remaining -= 1
                return budget.pointee.remaining <= 0 || ProcessInfo.processInfo.systemUptime >= budget.pointee.deadline ? 1 : 0
            }, pointer)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            return try body(db)
        }
    }

    private struct Budget { let deadline = ProcessInfo.processInfo.systemUptime + 0.05; var remaining = 250 }

    /// Reject views (which could read unrelated columns) and virtual/FTS tables.
    static func requireTables(_ tables: [String], db: OpaquePointer) throws {
        for table in tables {
            let types = try query(db, "SELECT type FROM pragma_table_list WHERE schema='main' AND name='\(table)'") { text($0, 0) }
            guard types == ["table"] else { throw Failure.incompatible }
        }
    }

    /// Runs `sql`, keeping the rows `project` returns. `bind` supplies the
    /// statement's arguments in order: a string, an integer, or nothing for NULL.
    static func query<T>(_ db: OpaquePointer, _ sql: String, bind: [Binding] = [], _ project: (OpaquePointer) throws -> T?) throws -> [T] {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard result == SQLITE_OK, let statement else { throw result == SQLITE_ERROR ? Failure.incompatible : Failure.unavailable }
        for (index, value) in bind.enumerated() {
            switch value {
            case .text(let string): sqlite3_bind_text(statement, Int32(index + 1), string, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .integer(let number): sqlite3_bind_int64(statement, Int32(index + 1), number)
            case .null: sqlite3_bind_null(statement, Int32(index + 1))
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: if let row = try project(statement) { rows.append(row) }
            case SQLITE_DONE: return rows
            default: throw Failure.unavailable
            }
        }
    }

    enum Binding { case text(String), integer(Int64), null }

    /// A TEXT column as Swift string, or nil for any other type or an oversized value.
    static func text(_ statement: OpaquePointer, _ column: Int32, limit: Int = 256) -> String? {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT, sqlite3_column_bytes(statement, column) <= limit,
              let bytes = sqlite3_column_text(statement, column) else { return nil }
        return String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), encoding: .utf8)
    }

    /// An INTEGER column, or nil for NULL and any other type.
    static func integer(_ statement: OpaquePointer, _ column: Int32) -> Int64? {
        guard sqlite3_column_type(statement, column) == SQLITE_INTEGER else { return nil }
        return sqlite3_column_int64(statement, column)
    }

    /// A REAL or INTEGER column, or nil for NULL and any other type.
    static func real(_ statement: OpaquePointer, _ column: Int32) -> Double? {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_FLOAT, SQLITE_INTEGER: sqlite3_column_double(statement, column)
        default: nil
        }
    }
}
