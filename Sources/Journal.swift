import Foundation
import sqlite3

enum JournalError: Error, CustomStringConvertible {
    case dbOpen(String)
    case badLayout(String)
    var description: String {
        switch self {
        case .dbOpen(let m): return "cannot open journal: \(m)"
        case .badLayout(let m): return "journal layout changed: \(m)"
        }
    }
}

/// The current result row of a running statement.
struct SQLiteRow {
    fileprivate let stmt: OpaquePointer

    var columns: Int { Int(sqlite3_column_count(stmt)) }
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
    func byteCount(_ i: Int32) -> Int { Int(sqlite3_column_bytes(stmt, i)) }

    /// The id in column `i`, nil when it is NULL.
    func entryID(_ i: Int32, _ codec: IDCodec) -> EntryID? {
        guard let bytes = sqlite3_column_text(stmt, i) else { return nil }
        return codec.id(bytes: bytes, count: byteCount(i))
    }

    /// 64-bit digest of the raw bytes in `range`, for noticing that a row
    /// changed without keeping or decoding it. Every step is a bijection of the
    /// running value, so a change confined to one 8-byte word always shows.
    func digest(_ range: ClosedRange<Int32>) -> UInt64 {
        var h: UInt64 = 0x9E37_79B9_7F4A_7C15
        func mix(_ word: UInt64) {
            h = (h ^ word) &* 0xBF58_476D_1CE4_E5B9
            h ^= h >> 29
        }
        for i in range {
            if sqlite3_column_type(stmt, i) == SQLITE_NULL {
                mix(.max)
                continue
            }
            let blob = sqlite3_column_blob(stmt, i)
            let n = byteCount(i)
            mix(UInt64(n))
            guard let blob else { continue }
            var at = 0
            while at + 8 <= n {
                mix(blob.loadUnaligned(fromByteOffset: at, as: UInt64.self))
                at += 8
            }
            if at < n {
                var tail: UInt64 = 0
                memcpy(&tail, blob + at, n - at)
                mix(tail)
            }
        }
        return h
    }
}

/// Minimal read-only SQLite wrapper. WAL-safe: prefers a read-only URI open; falls back to a
/// read-write handle with `PRAGMA query_only = ON` (still write-free) when the former fails.
final class SQLiteRO {
    private var h: OpaquePointer?

    init(dbPath: String) throws {
        var hh: OpaquePointer?
        let code = sqlite3_open_v2("file:" + dbPath + "?mode=ro", &hh,
                                   Int32(SQLITE_OPEN_READONLY | SQLITE_OPEN_URI), nil)
        if code == SQLITE_OK, let hh {
            self.h = hh
            return
        }
        let msg = hh.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
        if let hh { sqlite3_close(hh) }
        let c2 = sqlite3_open_v2(dbPath, &hh, SQLITE_OPEN_READWRITE, nil)
        guard c2 == SQLITE_OK, let hh else { throw JournalError.dbOpen(msg) }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(hh, "PRAGMA query_only = ON", -1, &stmt, nil)
        if let stmt { sqlite3_finalize(stmt) }
        self.h = hh
    }

    deinit {
        if let h { sqlite3_close(h) }
    }

    /// Runs `sql`, handing each result row to `body`, which returns false to
    /// stop early. Throws if the statement fails part-way, so that a short
    /// result is never mistaken for deleted rows.
    func each(_ sql: String, bind: String? = nil, _ body: (SQLiteRow) -> Bool) throws {
        guard let h else { throw JournalError.dbOpen("not open") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw JournalError.dbOpen(String(cString: sqlite3_errmsg(h)))
        }
        defer { sqlite3_finalize(stmt) }
        if let bind {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, bind, -1, transient)
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                if !body(SQLiteRow(stmt: stmt)) { return }
            case SQLITE_DONE:
                return
            default:
                throw JournalError.dbOpen(String(cString: sqlite3_errmsg(h)))
            }
        }
    }

    /// Like `each`, running one statement once per key; `body` gets the key's
    /// row, or nil when it has none.
    func lookup(_ sql: String, _ keys: [String], _ body: (String, SQLiteRow?) -> Void) throws {
        guard let h else { throw JournalError.dbOpen("not open") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw JournalError.dbOpen(String(cString: sqlite3_errmsg(h)))
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for key in keys {
            sqlite3_bind_text(stmt, 1, key, -1, transient)
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: body(key, SQLiteRow(stmt: stmt))
            case SQLITE_DONE: body(key, nil)
            default: throw JournalError.dbOpen(String(cString: sqlite3_errmsg(h)))
            }
            sqlite3_reset(stmt)
        }
    }

    func rows(_ sql: String) throws -> [[String?]] {
        var out: [[String?]] = []
        try each(sql) { r in
            out.append((0..<r.columns).map { r.text(Int32($0)) })
            return true
        }
        return out
    }

    /// First column of the first row, 0 when there is none.
    func int(_ sql: String) throws -> Int64 {
        var out: Int64 = 0
        try each(sql) { r in
            out = r.int(0)
            return false
        }
        return out
    }
}

struct SessionInfo: Equatable {
    var id: String
    var head: String?
    var updated: Int64
    var parent: String?
    var transient: Bool
    var model: String?
}

/// A journal entry id as two words. The 36-character String it replaces costs
/// 80 bytes of heap and a longer hash, and the cache holds one or two per entry.
///
/// Ids the journal writes are lowercase UUIDs, which convert both ways. Anything
/// else (none has been seen) is kept by the cache's `IDCodec`, which numbers it;
/// the first word of such an id is 0, as it is for none of the UUIDs (see `parse`).
struct EntryID: Hashable {
    var hi: UInt64
    var lo: UInt64

    /// "", and the previous or redirect id of a row where that is NULL.
    static let none = EntryID(hi: 0, lo: 0)
    /// The id of a row where that is NULL.
    static let null = EntryID(hi: 0, lo: .max)

    var isEmpty: Bool { self == .none }
}

/// Converts ids between `String` and `EntryID`. One per journal, since it holds
/// the numbers for ids that aren't plain UUIDs.
final class IDCodec {
    private static let hexDigits = Array("0123456789abcdef".utf8)
    private var spilled: [String] = []
    /// Keyed by UTF-8 bytes, because Swift treats "e\u{301}" and "\u{e9}" as the
    /// same String and SQLite compares them as different ids.
    private var spillNumber: [[UInt8]: UInt64] = [:]

    /// Ids that needed a number. Zero while the journal only holds UUIDs.
    var spillCount: Int { spilled.count }

    func id(of s: String?) -> EntryID {
        guard var s, !s.isEmpty else { return .none }
        if let id = s.withUTF8({ $0.count == 36 ? IDCodec.parse($0.baseAddress!) : nil }) { return id }
        return spill(s)
    }

    /// `bytes` as SQLite hands them over: `count` bytes of text.
    func id(bytes: UnsafePointer<UInt8>, count: Int) -> EntryID {
        if count == 36, let id = IDCodec.parse(bytes) { return id }
        // Read as a C string, which is how ids were read before.
        return spill(String(cString: bytes))
    }

    func string(_ id: EntryID) -> String {
        if id.hi == 0 {
            // Numbers are 1-based. 0 is "", and `.null` has no string.
            let i = Int(truncatingIfNeeded: id.lo) - 1
            return spilled.indices.contains(i) ? spilled[i] : ""
        }
        return String(unsafeUninitializedCapacity: 36) { out in
            var o = 0
            for nibble in 0..<32 {
                if o == 8 || o == 13 || o == 18 || o == 23 {
                    out[o] = UInt8(ascii: "-")
                    o += 1
                }
                let word = nibble < 16 ? id.hi : id.lo
                out[o] = IDCodec.hexDigits[Int((word >> UInt64(60 - 4 * (nibble & 15))) & 0xF)]
                o += 1
            }
            return 36
        }
    }

    /// 36 bytes, lowercase hex with dashes after the 8th, 12th, 16th and 20th
    /// digit. nil for anything else, and for a first word of 0, which is left to
    /// the numbered ids so that no two ids share a value.
    private static func parse(_ p: UnsafePointer<UInt8>) -> EntryID? {
        var hi: UInt64 = 0
        var lo: UInt64 = 0
        var digits = 0
        for i in 0..<36 {
            let c = p[i]
            if i == 8 || i == 13 || i == 18 || i == 23 {
                guard c == UInt8(ascii: "-") else { return nil }
                continue
            }
            let v: UInt64
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): v = UInt64(c - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): v = UInt64(c - UInt8(ascii: "a") + 10)
            default: return nil
            }
            if digits < 16 { hi = hi << 4 | v } else { lo = lo << 4 | v }
            digits += 1
        }
        return hi == 0 ? nil : EntryID(hi: hi, lo: lo)
    }

    private func spill(_ s: String) -> EntryID {
        if s.isEmpty { return .none }
        let key = Array(s.utf8)
        if let n = spillNumber[key] { return EntryID(hi: 0, lo: n) }
        spilled.append(s)
        let n = UInt64(spilled.count)
        spillNumber[key] = n
        return EntryID(hi: 0, lo: n)
    }
}

/// An entry's place in the chain plus what live status and speed need from it,
/// in 40 bytes. Message text stays in the journal (see `JournalCache.parts`).
struct EntryRecord {
    enum Kind: UInt8 { case invalid, other, message, redirect }
    enum Role: UInt8 { case none, user, assistant, tool, other }

    var prev: EntryID = .none
    var rowid: Int64 = 0
    private var created: Int64 = .min
    /// Bionic's token count for a reply a model actually produced; 0 on other
    /// entries, including the copies made when history is rewritten.
    var tokens: UInt32 = 0
    /// `invalid` when the row's JSON isn't an object.
    var kind: Kind = .invalid
    var role: Role = .none
    var hasToolCall = false

    var ts: Int64? { created == .min ? nil : created }
    var generatedTokens: Int? { tokens > 0 ? Int(tokens) : nil }

    init(rowid: Int64) { self.rowid = rowid }

    /// nil when `json` isn't a JSON object. `prev` and `rowid` are left to the caller.
    init?(json: String) {
        guard let j = jsonObject(json) else { return nil }
        let type = j["type"] as? String ?? ""
        if let n = j["createdTimestamp"] as? NSNumber { created = n.int64Value }
        kind = type == "message" ? .message : type == "redirect" ? .redirect : .other
        if kind == .message, let m = j["message"] as? [String: Any] {
            switch m["role"] as? String {
            case nil: role = .none
            case "user": role = .user
            case "assistant": role = .assistant
            case "tool": role = .tool
            default: role = .other
            }
            hasToolCall = messageParts(j).contains { ($0["type"] as? String) == "toolCallRequest" }
        }
        if role == .assistant, let context = j["context"] as? [String: Any],
           let n = (context["self"] as? NSNumber)?.intValue, n > 0 {
            tokens = UInt32(min(n, Int(UInt32.max)))
        }
    }
}

private func jsonObject(_ s: String) -> [String: Any]? {
    guard let data = s.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func messageParts(_ entry: [String: Any]) -> [[String: Any]] {
    guard entry["type"] as? String == "message",
          let m = entry["message"] as? [String: Any] else { return [] }
    return (m["parts"] as? [[String: Any]]) ?? []
}

/// Model parsed from each session's JSON, kept while the JSON is unchanged.
typealias SessionModels = [String: (digest: UInt64, model: String?)]

final class JournalReader {
    let db: SQLiteRO
    private(set) var models: SessionModels

    init(dbPath: String, models: SessionModels = [:]) throws {
        db = try SQLiteRO(dbPath: dbPath)
        self.models = models
    }

    private func require(_ need: Set<String>, in table: String) throws {
        let cols = try db.rows("PRAGMA table_info(\(table))")
        // table_info row: (cid, name, type, notnull, dflt_value, pk) — name is column 1
        let names = Set(cols.compactMap { row -> String? in row[1] })
        guard names.isSuperset(of: need) else {
            throw JournalError.badLayout("\(table) table missing columns (got \(names.sorted()))")
        }
    }

    func sessions() throws -> [SessionInfo] {
        try require(["session_id", "committed_head_entry_id", "updated_timestamp",
                     "parent_session_id", "session_json"], in: "sessions")
        var out: [SessionInfo] = []
        var seen: SessionModels = [:]
        try db.each("""
            SELECT session_id, committed_head_entry_id, updated_timestamp,
                   parent_session_id, is_transient, session_json
            FROM sessions
            """) { r in
            guard let id = r.text(0) else { return true }
            let digest = r.digest(5...5)
            let model: String?
            if let known = models[id], known.digest == digest {
                model = known.model
            } else {
                model = r.text(5).flatMap { JournalReader.model(fromSession: $0) }
            }
            seen[id] = (digest, model)
            out.append(SessionInfo(
                id: id,
                head: r.text(1),
                updated: Int64(r.text(2) ?? "0") ?? 0,
                parent: r.text(3),
                transient: (r.text(4) ?? "0") == "1",
                model: model))
            return true
        }
        models = seen
        return out
    }

    private static func model(fromSession json: String) -> String? {
        autoreleasepool {
            guard let ms = jsonObject(json)?["modelSpecifier"] else { return nil }
            if let d = ms as? [String: Any] {
                return d["indexedModelIdentifier"] as? String
                    ?? d["identifier"] as? String
                    ?? d["id"] as? String
            }
            return ms as? String
        }
    }

    func checkEntryLayout() throws {
        try require(["id", "previous_id", "redirect_to_id", "entry_json"], in: "chat_entries")
    }

    /// Parses every entry once (`--doctor`; the app keeps a `JournalCache`), and
    /// checks that each id, previous id and redirect id comes back unchanged from
    /// `EntryID`. `spilled` is how many of them needed a number, expected 0.
    func checkEntries() throws -> (entries: Int, spilled: Int, mismatched: Int) {
        try checkEntryLayout()
        let codec = IDCodec()
        var entries = 0
        var mismatched = 0
        try db.each("SELECT id, previous_id, redirect_to_id, entry_json FROM chat_entries") { r in
            autoreleasepool {
                for i in Int32(0)..<3 {
                    if let text = r.text(i), let id = r.entryID(i, codec), codec.string(id) != text {
                        mismatched += 1
                    }
                }
                if r.text(0) != nil, let json = r.text(3), EntryRecord(json: json) != nil {
                    entries += 1
                }
            }
            return true
        }
        return (entries, codec.spillCount, mismatched)
    }
}

/// One journal's sessions and entry records, held in memory and brought up to
/// date incrementally over one long-lived connection (`PRAGMA data_version`
/// only means something when compared on the same one). While that is
/// unchanged, nothing is read.
///
/// Journals are not append-only, so after a commit:
/// - new rows, and deleted or reused newest rowids: the newest `tailRows` rows
///   are re-read;
/// - rows deleted further back: the row count disagrees, so all ids are compared;
/// - `redirect_to_id`: compared in full (its index holds only redirects);
/// - any other in-place edit: every row is re-read in rolling slices of
///   `sweepBytes`, one per refresh, until all have been checked since the last
///   commit. Bionic's own statements never edit an entry, so this is a backstop.
///
/// Until the sweep gets there, such an edit shows late in live figures; walks
/// that feed saved usage check the rows they use first (`checkedWalk`).
///
/// A schema change (VACUUM renumbers rows, migrations rewrite them), a replaced
/// file, or a file written without a new data version (a lone checkpoint, a
/// copy over it) gets every row re-read at once. Rows are compared by id and
/// digest, so only those that differ are parsed again.
final class JournalCache {
    static var tailRows = 200
    static var sweepBytes = 4 << 20
    /// A full read of at least this many rows counts for `takeFullRead`.
    static let fullReadRows = 5_000

    private struct Row {
        /// `.null` when the id column is NULL.
        var id: EntryID
        var digest: UInt64
    }

    private struct FileStamp: Equatable {
        var device: dev_t
        var inode: ino_t
        var size: off_t
        var seconds: Int
        var nanoseconds: Int

        init(_ path: String) throws {
            var s = stat()
            guard stat(path, &s) == 0 else { throw JournalError.dbOpen(String(cString: strerror(errno))) }
            device = s.st_dev
            inode = s.st_ino
            size = s.st_size
            seconds = s.st_mtimespec.tv_sec
            nanoseconds = s.st_mtimespec.tv_nsec
        }

        func isSameFile(as other: FileStamp) -> Bool { device == other.device && inode == other.inode }
    }

    private static var lastRevision = 0
    private static let select = "SELECT rowid, id, previous_id, redirect_to_id, entry_json FROM chat_entries "

    let path: String
    private(set) var sessions: [SessionInfo] = []
    /// Every row that has an id, by id. A row whose JSON isn't an object is here
    /// too, as `.invalid`, so that its id still maps to its row.
    private var entries: [EntryID: EntryRecord] = [:]
    /// Ids of replies carrying a token count, so that finding them doesn't mean
    /// going through all entries.
    private(set) var replyIDs: Set<EntryID> = []
    let codec = IDCodec()
    /// Changes whenever `sessions` or `entries` do. Unique across caches.
    private(set) var revision = 0

    private var reader: JournalReader?
    private var models: SessionModels = [:]
    private var inSnapshot = false
    private var stamp: FileStamp?
    private var dataVersion: Int64 = 0
    private var schemaVersion: Int64 = 0
    private var rows: [Int64: Row] = [:]
    private var redirects: [Int64: EntryID] = [:]
    /// No cached row has a higher rowid.
    private var maxRowid = Int64.min
    private var fullRead = false
    private var sweepFrom = Int64.min
    /// Rows still to be re-read before all have been checked since the last commit.
    private var unswept = 0

    init(path: String) {
        self.path = path
        bump()
    }

    /// Opens the journal unless it is open already; false if it can't be.
    func connect() -> Bool {
        if reader == nil { reader = try? JournalReader(dbPath: path, models: models) }
        return reader != nil
    }

    /// Starts a read snapshot and brings the cache up to date with it. The
    /// snapshot stays open, so that `parts` agrees with the cache, until
    /// `release`.
    func refresh() throws {
        do {
            try update()
        } catch {
            // Reconnecting re-reads every row, so nothing half-applied survives.
            disconnect()
            throw error
        }
    }

    func release() {
        guard inSnapshot else { return }
        inSnapshot = false
        do { try reader?.db.each("COMMIT") { _ in true } } catch { disconnect() }
    }

    /// `walk`, with every record it consults checked against the journal
    /// first. For walks whose results are kept: those must not rest on a row the
    /// rolling re-read hasn't reached yet.
    func checkedWalk(head: EntryID, frontier: EntryID?) throws -> [EntryID] {
        while true {
            var visited: [EntryID] = []
            let chain = walk(head: head, frontier: frontier) { visited.append($0) }
            guard unswept > 0, try reread(ids: visited) else { return chain }
        }
    }

    func id(_ s: String?) -> EntryID { codec.id(of: s) }
    func string(_ id: EntryID) -> String { codec.string(id) }

    /// The entry, unless there is none or its JSON wasn't an object.
    func record(_ id: EntryID) -> EntryRecord? {
        guard let e = entries[id], e.kind != .invalid else { return nil }
        return e
    }

    /// Where a redirect entry points; nil for any other entry, and for a
    /// redirect without a target.
    private func redirectTarget(_ e: EntryRecord) -> EntryID? {
        guard e.kind == .redirect, let to = redirects[e.rowid], !to.isEmpty else { return nil }
        return to
    }

    /// Walks the chain backwards from `head` applying the redirect splice rule
    /// (BUILD-PROMPT 3.1, verified 2026-11-25): a redirect node R splices a replaced
    /// entry — the effective entry is R.redirect_to_id, and the walk continues from
    /// the target's predecessor (the old `from` entry is dead and never emitted).
    /// Returns effective entry ids in REVERSE-chronological order, stopping at
    /// `frontier` (exclusive) or the start of the chain. `visit` is told every id
    /// whose record the walk consults.
    func walk(head: EntryID, frontier: EntryID?, visit: (EntryID) -> Void = { _ in }) -> [EntryID] {
        var out: [EntryID] = []
        var seen = Set<EntryID>()
        var cur = head
        while !cur.isEmpty, !seen.contains(cur) {
            if cur == frontier { break }
            seen.insert(cur)
            visit(cur)
            guard let e = record(cur) else { break }
            if let to = redirectTarget(e) {
                var target = to
                var hops = 0
                visit(target)
                while let t = record(target), let next = redirectTarget(t), hops < 8 {
                    target = next
                    hops += 1
                    visit(target)
                }
                if target != frontier, !seen.contains(target) {
                    out.append(target)
                    seen.insert(target)
                }
                cur = record(target)?.prev ?? .none
            } else {
                out.append(cur)
                cur = e.prev
            }
        }
        return out
    }

    /// The most recent `message` entry in a chain (for the live-status FSM), redirect-aware.
    func lastMessage(from head: EntryID) -> EntryRecord? {
        var cur = head
        var hops = 0
        while !cur.isEmpty, hops < 200 {
            hops += 1
            guard let e = record(cur) else { return nil }
            if let to = redirectTarget(e) {
                cur = to
                continue
            }
            if e.kind == .message { return e }
            cur = e.prev
        }
        return nil
    }

    /// Message parts of one entry, read from the journal on demand.
    func parts(of id: EntryID) throws -> [[String: Any]]? {
        guard let reader else { throw JournalError.dbOpen("not open") }
        var json: String?
        try reader.db.each("SELECT entry_json FROM chat_entries WHERE id = ?", bind: codec.string(id)) { r in
            json = r.text(0)
            return false
        }
        return json.flatMap { jsonObject($0) }.map { messageParts($0) }
    }

    private func disconnect() {
        if let reader { models = reader.models }
        reader = nil
        inSnapshot = false
        stamp = nil
    }

    private enum Pass { case nothing, changes, everything }

    private func update() throws {
        var now = try FileStamp(path)
        var pass = Pass.nothing
        // `stamp` is nil until this connection has filled or checked the cache.
        if let stamp, stamp != now {
            // The main file was written: by a commit, a checkpoint, or something
            // that bypassed SQLite (replaced, copied over). Reconnect whichever
            // it was, because a connection left open across the last keeps stale
            // pages and a stale WAL index. The old one must be gone before the
            // new one opens, or they share that index.
            let committed = stamp.isSameFile(as: now)
                && (try? snapshot()).map { $0 != dataVersion } == true
            disconnect()
            now = try FileStamp(path)
            pass = committed ? .changes : .everything
        } else if stamp == nil {
            pass = .everything
        }
        let version = try snapshot()
        if pass == .nothing, version != dataVersion { pass = .changes }
        let db = reader!
        let schema = try db.db.int("PRAGMA schema_version")
        if pass == .everything || schema != schemaVersion {
            try db.checkEntryLayout()
            try readSessions(db)
            try readEverything(db.db)
        } else if pass == .changes {
            try readSessions(db)
            try readNewest(db.db)
            try compareRedirects(db.db)
            try compareCount(db.db)
            unswept = rows.count
        }
        stamp = now
        dataVersion = version
        schemaVersion = schema
        if unswept > 0 { try sweep(db.db) }
    }

    /// Begins a read transaction and returns its data version.
    private func snapshot() throws -> Int64 {
        release()
        if reader == nil { reader = try JournalReader(dbPath: path, models: models) }
        try reader!.db.each("BEGIN") { _ in true }
        inSnapshot = true
        return try reader!.db.int("PRAGMA data_version")
    }

    private func readSessions(_ r: JournalReader) throws {
        let list = try r.sessions()
        if list != sessions {
            sessions = list
            bump()
        }
    }

    private func readEverything(_ db: SQLiteRO) throws {
        if rows.isEmpty {
            let n = Int(try db.int("SELECT count(*) FROM chat_entries"))
            rows.reserveCapacity(n)
            entries.reserveCapacity(n)
        }
        try read(db, "", covering: Int64.min...Int64.max)
        maxRowid = rows.keys.max() ?? .min
        sweepFrom = .min
        unswept = 0
        if rows.count >= JournalCache.fullReadRows { fullRead = true }
    }

    /// Whether every row was read since the last call, which leaves a lot of freed
    /// memory behind for the caller to hand back.
    func takeFullRead() -> Bool {
        defer { fullRead = false }
        return fullRead
    }

    private func readNewest(_ db: SQLiteRO) throws {
        // Find a row far enough back that is still where it was: everything
        // inserted since the last refresh then has a higher rowid.
        var back = JournalCache.tailRows
        var from = Int64.min
        while true {
            var found: (rowid: Int64, id: EntryID)?
            try db.each("SELECT rowid, id FROM chat_entries ORDER BY rowid DESC LIMIT 1 OFFSET \(back)") { r in
                found = (r.int(0), r.entryID(1, codec) ?? .null)
                return false
            }
            guard let found else { break }
            if rows[found.rowid]?.id == found.id {
                from = found.rowid
                break
            }
            back = max(1, back) * 4
        }
        if from == .min {
            try read(db, "", covering: from...Int64.max)
        } else {
            try read(db, "WHERE rowid >= \(from)", covering: from...max(from, maxRowid))
        }
    }

    private func compareRedirects(_ db: SQLiteRO) throws {
        var seen = Set<Int64>()
        var stale: [Int64] = []
        try db.each("SELECT rowid, redirect_to_id FROM chat_entries WHERE redirect_to_id IS NOT NULL") { r in
            let rowid = r.int(0)
            seen.insert(rowid)
            if redirects[rowid] != r.entryID(1, codec) { stale.append(rowid) }
            return true
        }
        stale += redirects.keys.filter { !seen.contains($0) }
        for rowid in stale { try reread(db, rowid) }
    }

    private func compareCount(_ db: SQLiteRO) throws {
        guard try db.int("SELECT count(*) FROM chat_entries") != rows.count else { return }
        var seen = Set<Int64>(minimumCapacity: rows.count)
        var stale: [Int64] = []
        try db.each("SELECT rowid, id FROM chat_entries") { r in
            let rowid = r.int(0)
            seen.insert(rowid)
            if rows[rowid]?.id != (r.entryID(1, codec) ?? .null) { stale.append(rowid) }
            return true
        }
        forget(in: Int64.min...Int64.max, except: seen)
        for rowid in stale { try reread(db, rowid) }
    }

    private func sweep(_ db: SQLiteRO) throws {
        var seen = Set<Int64>()
        var bytes = 0
        var last = sweepFrom
        var more = false
        let from = sweepFrom == .min ? "" : "WHERE rowid >= \(sweepFrom) "
        try db.each(JournalCache.select + from + "ORDER BY rowid") { r in
            if bytes >= JournalCache.sweepBytes, !seen.isEmpty {
                more = true
                return false
            }
            last = r.int(0)
            seen.insert(last)
            bytes += r.byteCount(4)
            take(r)
            return true
        }
        let upper = more ? last : max(sweepFrom, maxRowid)
        forget(in: sweepFrom...upper, except: seen)
        let wholeTable = !more && sweepFrom == .min
        unswept = wholeTable || rows.isEmpty ? 0 : max(0, unswept - seen.count)
        sweepFrom = more ? last + 1 : .min
    }

    /// Whether any of these entries differed from the cache.
    private func reread(ids: [EntryID]) throws -> Bool {
        guard let reader else { throw JournalError.dbOpen("not open") }
        let before = revision
        try reader.db.lookup(JournalCache.select + "WHERE id = ?", ids.map { codec.string($0) }) { key, r in
            if let r {
                take(r)
            } else if let rowid = entries[codec.id(of: key)]?.rowid {
                forget(rowid)
            }
        }
        return revision != before
    }

    private func reread(_ db: SQLiteRO, _ rowid: Int64) throws {
        try read(db, "WHERE rowid = \(rowid)", covering: rowid...rowid)
    }

    /// Takes in the rows `clause` selects, and forgets cached rows in `range`
    /// that are not among them.
    private func read(_ db: SQLiteRO, _ clause: String, covering range: ClosedRange<Int64>) throws {
        var seen = Set<Int64>()
        try db.each(JournalCache.select + clause) { r in
            seen.insert(r.int(0))
            take(r)
            return true
        }
        forget(in: range, except: seen)
    }

    /// Row columns as in `select`.
    private func take(_ r: SQLiteRow) {
        let rowid = r.int(0)
        let id = r.entryID(1, codec)
        let digest = r.digest(2...4)
        if let old = rows[rowid], old.id == (id ?? .null), old.digest == digest { return }
        forget(rowid)
        if let id, let elsewhere = entries[id]?.rowid { forget(elsewhere) }
        rows[rowid] = Row(id: id ?? .null, digest: digest)
        redirects[rowid] = r.entryID(3, codec)
        maxRowid = max(maxRowid, rowid)
        bump()
        guard let id else { return }
        var record = EntryRecord(rowid: rowid)
        autoreleasepool {
            if let json = r.text(4), var parsed = EntryRecord(json: json) {
                parsed.rowid = rowid
                parsed.prev = r.entryID(2, codec) ?? .none
                record = parsed
            }
        }
        entries[id] = record
        if record.tokens > 0 { replyIDs.insert(id) }
    }

    private func forget(_ rowid: Int64) {
        guard let row = rows.removeValue(forKey: rowid) else { return }
        redirects[rowid] = nil
        bump()
        if row.id != .null, entries[row.id]?.rowid == rowid {
            entries[row.id] = nil
            replyIDs.remove(row.id)
        }
    }

    private func forget(in range: ClosedRange<Int64>, except seen: Set<Int64>) {
        let (width, overflow) = range.upperBound.subtractingReportingOverflow(range.lowerBound)
        // Go through whichever is smaller: the rowid range or the cache.
        if !overflow, width < Int64(rows.count) {
            for rowid in range where !seen.contains(rowid) { forget(rowid) }
        } else {
            let gone = rows.keys.filter { range.contains($0) && !seen.contains($0) }
            for rowid in gone { forget(rowid) }
        }
    }

    private func bump() {
        JournalCache.lastRevision += 1
        revision = JournalCache.lastRevision
    }
}
