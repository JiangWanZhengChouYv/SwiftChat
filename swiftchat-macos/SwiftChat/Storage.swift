import Foundation
import Security
import SQLite3

// MARK: - 通用工具

func nowMs() -> UInt64 {
    UInt64(Date().timeIntervalSince1970 * 1000)
}

func randomData(_ bytes: Int) -> Data {
    var data = Data(count: bytes)
    _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
    return data
}

func randomHex(_ bytes: Int) -> String {
    randomData(bytes).map { String(format: "%02x", $0) }.joined()
}

func randInt(_ range: ClosedRange<Int>) -> Int {
    Int.random(in: range)
}

/// 全局文件读写锁（Settings/Keys/Chats/Relay 文件）。
let storageLock = NSRecursiveLock()

// MARK: - 数据模型（字段与 Rust 版 JSON 对齐）

struct PeerRecord: Codable {
    var id: String = ""
    var nick: String = ""
    var ip: String = ""
    var port: UInt16 = 0
    var trusted: Bool = false
    var last_seen: UInt64 = 0

    init(id: String = "", nick: String = "", ip: String = "", port: UInt16 = 0,
         trusted: Bool = false, last_seen: UInt64 = 0) {
        self.id = id; self.nick = nick; self.ip = ip; self.port = port
        self.trusted = trusted; self.last_seen = last_seen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        nick = try c.decodeIfPresent(String.self, forKey: .nick) ?? ""
        ip = try c.decodeIfPresent(String.self, forKey: .ip) ?? ""
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 0
        trusted = try c.decodeIfPresent(Bool.self, forKey: .trusted) ?? false
        last_seen = try c.decodeIfPresent(UInt64.self, forKey: .last_seen) ?? 0
    }
}

struct ContactMeta: Codable {
    var domain: String = ""
    var last_seen: UInt64 = 0
    var nick: String = ""

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? ""
        last_seen = try c.decodeIfPresent(UInt64.self, forKey: .last_seen) ?? 0
        nick = try c.decodeIfPresent(String.self, forKey: .nick) ?? ""
    }
}

struct DomainRecord: Codable {
    var name: String = ""
    var peers: [String] = []
    var first_seen: UInt64 = 0
    var last_seen: UInt64 = 0

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        peers = try c.decodeIfPresent([String].self, forKey: .peers) ?? []
        first_seen = try c.decodeIfPresent(UInt64.self, forKey: .first_seen) ?? 0
        last_seen = try c.decodeIfPresent(UInt64.self, forKey: .last_seen) ?? 0
    }
}

struct Settings: Codable {
    var device_id: String = ""
    var nick: String = ""
    var port_group: Int = 0
    var save_dir: String = ""
    var broadcast_ms: UInt64 = 1500
    var peers: [PeerRecord] = []
    var rank: UInt64 = 0
    var domain_owner_id: String = ""
    var domain_owner_nick: String = ""
    var domains: [String: String] = [:]
    var contacts_meta: [String: ContactMeta] = [:]
    var domain_history: [String: DomainRecord] = [:]

    init() {}

    enum CodingKeys: String, CodingKey {
        case device_id, nick, port_group, save_dir, broadcast_ms, peers, rank
        case domain_owner_id, domain_owner_nick, domains, contacts_meta, domain_history
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        device_id = try c.decodeIfPresent(String.self, forKey: .device_id) ?? ""
        nick = try c.decodeIfPresent(String.self, forKey: .nick) ?? ""
        port_group = try c.decodeIfPresent(Int.self, forKey: .port_group) ?? 0
        save_dir = try c.decodeIfPresent(String.self, forKey: .save_dir) ?? ""
        broadcast_ms = try c.decodeIfPresent(UInt64.self, forKey: .broadcast_ms) ?? 1500
        peers = try c.decodeIfPresent([PeerRecord].self, forKey: .peers) ?? []
        rank = try c.decodeIfPresent(UInt64.self, forKey: .rank) ?? 0
        domain_owner_id = try c.decodeIfPresent(String.self, forKey: .domain_owner_id) ?? ""
        domain_owner_nick = try c.decodeIfPresent(String.self, forKey: .domain_owner_nick) ?? ""
        domains = try c.decodeIfPresent([String: String].self, forKey: .domains) ?? [:]
        contacts_meta = try c.decodeIfPresent([String: ContactMeta].self, forKey: .contacts_meta) ?? [:]
        domain_history = try c.decodeIfPresent([String: DomainRecord].self, forKey: .domain_history) ?? [:]
    }
}

struct GroupMember: Codable {
    var id: String = ""
    var nick: String = ""
    var ip: String = ""
    var port: UInt16 = 0
    var role: String = "member"
    var last_seen: UInt64 = 0

    init() {}
    init(id: String, nick: String, ip: String, port: UInt16, role: String = "member", last_seen: UInt64 = 0) {
        self.id = id; self.nick = nick; self.ip = ip; self.port = port
        self.role = role; self.last_seen = last_seen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        nick = try c.decodeIfPresent(String.self, forKey: .nick) ?? ""
        ip = try c.decodeIfPresent(String.self, forKey: .ip) ?? ""
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 0
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? "member"
        last_seen = try c.decodeIfPresent(UInt64.self, forKey: .last_seen) ?? 0
    }
}

struct ChatGroup: Codable {
    var id: String = ""
    var name: String = ""
    var owner_id: String = ""
    var owner_nick: String = ""
    var members: [GroupMember] = []
    var visibility: String = "invite"
    var restrict_dm: Bool = false
    var key: String = ""
    var created_at: UInt64 = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        owner_id = try c.decodeIfPresent(String.self, forKey: .owner_id) ?? ""
        owner_nick = try c.decodeIfPresent(String.self, forKey: .owner_nick) ?? ""
        members = try c.decodeIfPresent([GroupMember].self, forKey: .members) ?? []
        visibility = try c.decodeIfPresent(String.self, forKey: .visibility) ?? "invite"
        restrict_dm = try c.decodeIfPresent(Bool.self, forKey: .restrict_dm) ?? false
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? ""
        created_at = try c.decodeIfPresent(UInt64.self, forKey: .created_at) ?? 0
    }
}

struct RelayItem: Codable {
    var to_key: String = ""
    var to: String = ""
    var from_id: String = ""
    var from_nick: String = ""
    var cipher: String = ""
    var nonce: String = ""
    var msg_id: String = ""
    var ts: UInt64 = 0
    var holders: [String] = []
    var depth: UInt64 = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        to_key = try c.decodeIfPresent(String.self, forKey: .to_key) ?? ""
        to = try c.decodeIfPresent(String.self, forKey: .to) ?? ""
        from_id = try c.decodeIfPresent(String.self, forKey: .from_id) ?? ""
        from_nick = try c.decodeIfPresent(String.self, forKey: .from_nick) ?? ""
        cipher = try c.decodeIfPresent(String.self, forKey: .cipher) ?? ""
        nonce = try c.decodeIfPresent(String.self, forKey: .nonce) ?? ""
        msg_id = try c.decodeIfPresent(String.self, forKey: .msg_id) ?? ""
        ts = try c.decodeIfPresent(UInt64.self, forKey: .ts) ?? 0
        holders = try c.decodeIfPresent([String].self, forKey: .holders) ?? []
        depth = try c.decodeIfPresent(UInt64.self, forKey: .depth) ?? 0
    }
}

struct RelayListStore: Codable {
    var lists: [String: [String]] = [:]
    var since: [String: UInt64] = [:]
}

struct StorageEntry: Identifiable {
    let id: String
    let kind: String      // dm | group | relay
    let name: String
    let size: UInt64
    let count: Int
    let detail: String
}

struct StorageSummary {
    let total: UInt64
    let entries: [StorageEntry]
}

struct OutboxItem: Codable {
    var id: String = ""
    var peer_id: String = ""
    var peer_nick: String = ""
    var ip: String = ""
    var port: UInt16 = 0
    var text: String = ""
    var files: [String] = []
    var ts: UInt64 = 0

}

extension OutboxItem {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        peer_id = try c.decode(String.self, forKey: .peer_id)
        peer_nick = try c.decode(String.self, forKey: .peer_nick)
        ip = try c.decode(String.self, forKey: .ip)
        port = try c.decode(UInt16.self, forKey: .port)
        text = try c.decode(String.self, forKey: .text)
        files = try c.decodeIfPresent([String].self, forKey: .files) ?? []
        ts = try c.decode(UInt64.self, forKey: .ts)
    }
}

// MARK: - 数据目录与文件读写

enum Storage {
    /// 与 Rust 版一致：SWIFTCHAT_DATA_DIR 优先，其次 ~/.swiftchat（副本按实例名区分）。
    static let baseDir: URL = {
        let env = ProcessInfo.processInfo.environment
        if let d = env["SWIFTCHAT_DATA_DIR"], !d.trimmingCharacters(in: .whitespaces).isEmpty {
            return URL(fileURLWithPath: d)
        }
        let home = env["HOME"] ?? NSHomeDirectory()
        if let key = instanceKey() {
            return URL(fileURLWithPath: home).appendingPathComponent(".swiftchat-\(key)")
        }
        return URL(fileURLWithPath: home).appendingPathComponent(".swiftchat")
    }()

    static func instanceKey() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let v = env["SWIFTSEND_INSTANCE"]?.trimmingCharacters(in: .whitespaces), !v.isEmpty {
            return sanitize(v)
        }
        guard let exe = Bundle.main.executablePath else { return nil }
        if let range = exe.range(of: ".app/Contents/MacOS/") {
            let prefix = String(exe[..<range.lowerBound])
            let name = prefix.split(separator: "/").last.map(String.init) ?? ""
            if !name.isEmpty && name != "SwiftChat" && name != "SWIFTSEND" {
                return sanitize(name)
            }
            return nil
        }
        let stem = URL(fileURLWithPath: exe).deletingPathExtension().lastPathComponent
        let lower = stem.lowercased()
        if lower != "swiftchat" && lower != "swiftsend" { return sanitize(stem) }
        return nil
    }

    private static func sanitize(_ s: String) -> String {
        String(s.map { ch in
            (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") ? ch : "_"
        })
    }

    static func file(_ name: String) -> URL {
        baseDir.appendingPathComponent(name)
    }

    static func chatsDir() -> URL {
        baseDir.appendingPathComponent("chats")
    }

    static func chatFile(_ id: String) -> URL {
        chatsDir().appendingPathComponent("\(id).json")
    }

    static func ensureDir(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func readJSON(_ url: URL) -> Any? {
        storageLock.lock(); defer { storageLock.unlock() }
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }

    @discardableResult
    static func writeJSON(_ url: URL, _ obj: Any) -> Bool {
        storageLock.lock(); defer { storageLock.unlock() }
        ensureDir(url.deletingLastPathComponent())
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return false }
        do { try d.write(to: url, options: .atomic); return true } catch { return false }
    }

    static func writePretty<T: Encodable>(_ url: URL, _ value: T) {
        storageLock.lock(); defer { storageLock.unlock() }
        ensureDir(url.deletingLastPathComponent())
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let d = try? enc.encode(value) { try? d.write(to: url, options: .atomic) }
    }

    // MARK: 设置

    static func loadSettings() -> Settings {
        var s = Settings()
        if let data = try? Data(contentsOf: file("settings.json")),
           let v = try? JSONDecoder().decode(Settings.self, from: data) {
            s = v
        }
        var changed = false
        if s.device_id.isEmpty {
            s.device_id = "dev-\(randomHex(8))"
            changed = true
        }
        if s.rank == 0 {
            s.rank = nowMs()
            changed = true
        }
        if changed { saveSettings(s) }
        return s
    }

    static func saveSettings(_ s: Settings) {
        writePretty(file("settings.json"), s)
    }

    static func upsertPeer(_ s: inout Settings, _ p: PeerRecord) {
        if let i = s.peers.firstIndex(where: { $0.id == p.id }) {
            s.peers[i] = p
        } else {
            s.peers.append(p)
        }
    }

    static func removePeerRecord(_ s: inout Settings, id: String) {
        s.peers.removeAll { $0.id == id }
    }

    // MARK: 聊天记录（保留任意字段，与 Rust 版 JSON 结构一致）

    static func loadChat(_ id: String) -> [[String: Any]] {
        chatPage(id, before: nil, limit: Int.max)
    }

    static func chatPage(_ id: String, before: Int64? = nil, limit: Int = 50) -> [[String: Any]] {
        HistoryDB.readPage(id, before: before, limit: limit)
    }

    @discardableResult
    static func appendChat(_ id: String, items: [[String: Any]]) -> Bool {
        HistoryDB.transaction { db in
            for item in items { try db.insert(id, item) }
        }
    }

    // 实时推送与补拉可能同时到达，只报告本次事务真正新增的群消息。
    static func appendNewGroupMessages(_ gid: String, _ items: [[String: Any]]) -> [[String: Any]]? {
        var added = [[String: Any]]()
        let ok = HistoryDB.transaction { db in
            for item in items {
                guard let mid = item["msg_id"] as? String, !mid.isEmpty,
                      try !db.contains(gid, mid) else { continue }
                try db.insert(gid, item)
                added.append(item)
            }
        }
        return ok ? added : nil
    }

    static func hasMessage(_ id: String, _ messageID: String) -> Bool {
        var found = false
        _ = HistoryDB.transaction { db in
            found = try db.contains(id, messageID)
        }
        return found
    }

    static func chatAfter(_ id: String, after: Int64, limit: Int = 128) -> [[String: Any]] {
        HistoryDB.after(id, after: after, limit: limit)
    }

    static func chatStats() -> [(String, UInt64, Int)] {
        var result: [(String, UInt64, Int)] = []
        _ = HistoryDB.transaction { db in result = try db.stats() }
        return result
    }

    static func lastChat(_ id: String) -> [String: Any]? {
        chatPage(id, limit: 1).first
    }

    static func lastChats(_ ids: [String]) -> [String: [String: Any]] {
        HistoryDB.lastChats(ids)
    }

    @discardableResult
    static func appendChatWithOutbox(_ id: String, message: [String: Any], item: OutboxItem) -> Bool {
        HistoryDB.transaction { db in
            var queue = try db.queue()
            if !queue.contains(where: { $0["id"] as? String == item.id }) {
                let data = try JSONEncoder().encode(item)
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw HistoryDB.Failure() }
                queue.append(obj)
                try db.setQueue(queue)
            }
            try db.insert(id, message)
        }
    }

    static func loadOutbox() -> [OutboxItem] {
        var result: [OutboxItem] = []
        _ = HistoryDB.transaction { db in
            result = try JSONDecoder().decode([OutboxItem].self, from: JSONSerialization.data(withJSONObject: db.queue()))
        }
        return result
    }

    @discardableResult
    static func saveOutbox(_ items: [OutboxItem]) -> Bool {
        HistoryDB.transaction { db in
            guard let q = try JSONSerialization.jsonObject(with: JSONEncoder().encode(items)) as? [[String: Any]] else { throw HistoryDB.Failure() }
            try db.setQueue(q)
        }
    }

    @discardableResult
    static func removeOutbox(_ id: String) -> Bool {
        HistoryDB.transaction { db in
            try db.setQueue(db.queue().filter { $0["id"] as? String != id })
        }
    }

    @discardableResult
    static func updateDelivery(_ id: String, messageID: String, delivery: String) -> Bool {
        HistoryDB.transaction { db in
            try db.run("UPDATE messages SET body=json_set(body,'$.delivery',?) WHERE chat=? AND mid=? AND body IS NOT NULL", [delivery,id,messageID])
            guard db.changes > 0 else { throw HistoryDB.Failure() }
        }
    }

    static func retention() -> (mode: String, value: Int) {
        var result = (mode: "forever", value: 0)
        _ = HistoryDB.transaction { db in
            if let s = try db.meta("policy"), let obj = try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] {
                result = (obj["mode"] as? String ?? "forever", obj["value"] as? Int ?? 0)
            }
        }
        return result
    }

    @discardableResult
    static func setRetention(mode: String, value: Int) -> Bool {
        guard mode == "forever" || (["days","count"].contains(mode) && value > 0 && value <= Int(Int32.max)) else { return false }
        let ok = HistoryDB.transaction { db in
            let data = try JSONSerialization.data(withJSONObject: ["mode": mode, "value": value])
            try db.setMeta("policy", String(decoding: data, as: UTF8.self))
        }
        if ok { HistoryDB.scheduleCleanup() }
        return ok
    }

    static func clearChat(_ id: String) {
        _ = HistoryDB.transaction { db in try db.run("UPDATE messages SET body=NULL WHERE chat=?", [id]) }
    }

    static func deleteChat(_ id: String) { clearChat(id) }

    static func chatExists(_ id: String, ts: UInt64?, text: String?) -> Bool {
        let all = loadChat(id)
        return all.contains { m in
            if let ts {
                let mts = (m["ts"] as? NSNumber)?.uint64Value ?? 0
                if mts != ts { return false }
                if let text {
                    return (m["text"] as? String) == text
                }
                return true
            }
            return false
        }
    }
}

// SQLite history format shared with the desktop Rust core.
private final class HistoryDB {
    struct Failure: Error {}
    private var db: OpaquePointer?
    private static let lock = NSLock()
    private static let worker = DispatchQueue(label: "swiftchat.history.cleanup", qos: .utility)
    private static var started = false
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() throws {
        try FileManager.default.createDirectory(at: Storage.baseDir, withIntermediateDirectories: true)
        guard sqlite3_open(Storage.file("history.sqlite3").path, &db) == SQLITE_OK else { throw Failure() }
        sqlite3_busy_timeout(db, 30000)
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;")
        if (try? meta("version")) == nil { try migrate() }
    }
    deinit { sqlite3_close(db) }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure() }
    }
    private func statement(_ sql: String, _ args: [String]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Failure() }
        for (i, arg) in args.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i+1), arg, -1, Self.transient) == SQLITE_OK else {
                sqlite3_finalize(stmt); throw Failure()
            }
        }
        return stmt
    }
    fileprivate func run(_ sql: String, _ args: [String] = []) throws {
        let s = try statement(sql, args); defer { sqlite3_finalize(s) }
        guard sqlite3_step(s) == SQLITE_DONE else { throw Failure() }
    }
    private func rows(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        let s = try statement(sql, args); defer { sqlite3_finalize(s) }
        var result: [[String]] = []
        while true {
            let step = sqlite3_step(s)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw Failure() }
            result.append((0..<sqlite3_column_count(s)).map { col in
                guard let p = sqlite3_column_text(s, col) else { return "" }
                return String(cString: p)
            })
        }
    }
    fileprivate var changes: Int { Int(sqlite3_changes(db)) }
    fileprivate func contains(_ chat: String, _ id: String) throws -> Bool {
        try !rows("SELECT 1 FROM messages WHERE chat=? AND mid=? LIMIT 1", [chat,id]).isEmpty
    }
    fileprivate func stats() throws -> [(String, UInt64, Int)] {
        try rows("SELECT chat,sum(length(cast(body as blob))),count(*) FROM messages WHERE body IS NOT NULL GROUP BY chat").compactMap {
            guard let size = UInt64($0[1]), let count = Int($0[2]) else { return nil }
            return ($0[0],size,count)
        }
    }
    static func after(_ id: String, after: Int64, limit: Int) -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        do {
            let db = try HistoryDB()
            return try db.rows("SELECT seq,body FROM messages WHERE chat=? AND body IS NOT NULL AND seq>CAST(? AS INTEGER) ORDER BY seq LIMIT CAST(? AS INTEGER)", [id,String(after),String(max(1,min(500,limit)))]).compactMap { row in
                guard let seq = Int64(row[0]), var obj = (try? JSONSerialization.jsonObject(with: Data(row[1].utf8))) as? [String: Any] else { return nil }
                obj["_seq"] = seq
                return obj
            }
        } catch { return [] }
    }

    fileprivate func meta(_ key: String) throws -> String? {
        try rows("SELECT v FROM metadata WHERE k=?", [key]).first?.first
    }
    fileprivate func setMeta(_ key: String, _ value: String) throws {
        try run("INSERT OR REPLACE INTO metadata(k,v) VALUES(?,?)", [key,value])
    }
    fileprivate func queue() throws -> [[String: Any]] {
        guard let s = try meta("outbox") else { return [] }
        guard let q = try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [[String: Any]] else { throw Failure() }
        return q
    }
    fileprivate func setQueue(_ q: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: q)
        try setMeta("outbox", String(decoding: data, as: UTF8.self))
    }
    private func encodedRecord(_ item: [String: Any]) throws -> (String, String) {
        var record = item
        record.removeValue(forKey: "_seq")
        let body = String(decoding: try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        let key: String
        if let id = [record["msg_id"] as? String, record["id"] as? String].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            key = id
        } else {
            let stmt = try statement("SELECT fullkey,type,atom FROM json_tree(?) ORDER BY fullkey", [body])
            defer { sqlite3_finalize(stmt) }
            var parts: [[String]] = []
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw Failure() }
                let path = String(cString: sqlite3_column_text(stmt, 0))
                var kind = String(cString: sqlite3_column_text(stmt, 1))
                let atom: String
                switch kind {
                case "integer": kind = "number"; atom = String(sqlite3_column_int64(stmt, 2))
                case "real":
                    kind = "number"
                    let f = sqlite3_column_double(stmt, 2)
                    if f >= Double(Int64.min), f < -Double(Int64.min), f.rounded(.towardZero) == f {
                        atom = String(Int64(f))
                    } else { atom = String(format: "f%016llx", f.bitPattern) }
                case "text": atom = String(cString: sqlite3_column_text(stmt, 2))
                case "true": atom = "1"
                case "false": atom = "0"
                default: atom = ""
                }
                parts.append([path,kind,atom])
            }
            let canonical = String(decoding: try JSONSerialization.data(withJSONObject: parts, options: [.withoutEscapingSlashes]), as: UTF8.self)
            key = "legacy:\(canonical)"
        }
        return (key, body)
    }
    fileprivate func insert(_ chat: String, _ item: [String: Any]) throws {
        let (key, body) = try encodedRecord(item)
        let ts = (item["ts"] as? NSNumber)?.stringValue ?? "0"
        try run("INSERT INTO messages(chat,mid,ts,body) VALUES(?,?,?,?) ON CONFLICT(chat,mid) DO NOTHING", [chat,key,ts,body])
    }
    private func migrate() throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try exec("""
            CREATE TABLE IF NOT EXISTS messages(seq INTEGER PRIMARY KEY AUTOINCREMENT,chat TEXT NOT NULL,mid TEXT,ts INTEGER NOT NULL,body TEXT,UNIQUE(chat,mid));
            CREATE INDEX IF NOT EXISTS history_page ON messages(chat,seq) WHERE body IS NOT NULL;
            CREATE INDEX IF NOT EXISTS history_age ON messages(ts) WHERE body IS NOT NULL;
            CREATE TABLE IF NOT EXISTS metadata(k TEXT PRIMARY KEY,v TEXT NOT NULL);
            """)
            if try meta("version") == nil {
                func backup(_ url: URL, relative: String) throws -> Data {
                    let data = try Data(contentsOf: url)
                    let dest = Storage.file("history-backup").appendingPathComponent(relative)
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: dest, options: .atomic)
                    guard try Data(contentsOf: dest) == data else { throw Failure() }
                    return data
                }
                if FileManager.default.fileExists(atPath: Storage.chatsDir().path) {
                    for url in try FileManager.default.contentsOfDirectory(at: Storage.chatsDir(), includingPropertiesForKeys: nil) where url.pathExtension == "json" {
                        let data = try backup(url, relative: "chats/" + url.lastPathComponent)
                        guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw Failure() }
                        let id = url.deletingPathExtension().lastPathComponent
                        for item in items { try insert(id, item) }
                        var keys = Set<String>()
                        var expected = 0
                        for item in items {
                            if keys.insert(try encodedRecord(item).0).inserted { expected += 1 }
                        }
                        guard try rows("SELECT count(*) FROM messages WHERE chat=?", [id]).first?.first == String(expected) else { throw Failure() }
                    }
                }
                let outbox = Storage.file("outbox.json")
                if FileManager.default.fileExists(atPath: outbox.path) {
                    let data = try backup(outbox, relative: "outbox.json")
                    guard let q = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw Failure() }
                    try setQueue(q)
                }
                try setMeta("version", "1")
            }
            try exec("COMMIT")
        } catch { try? exec("ROLLBACK"); throw error }
    }
    @discardableResult
    static func transaction(_ work: (HistoryDB) throws -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        do {
            let db = try HistoryDB()
            if !started {
                started = true
                worker.async { cleanup() }
                let timer = DispatchSource.makeTimerSource(queue: worker)
                timer.schedule(deadline: .now()+60, repeating: 60)
                timer.setEventHandler { cleanup() }
                timer.resume()
                cleanupTimer = timer
            }
            try db.exec("BEGIN IMMEDIATE")
            do { try work(db); try db.exec("COMMIT") }
            catch { try? db.exec("ROLLBACK"); throw error }
            return true
        } catch { NSLog("SwiftChat history: %@", String(describing: error)); return false }
    }
    private static var cleanupTimer: DispatchSourceTimer?
    static func lastChats(_ ids: [String]) -> [String: [String: Any]] {
        guard !ids.isEmpty else { return [:] }
        lock.lock(); defer { lock.unlock() }
        do {
            let db = try HistoryDB()
            try db.exec("BEGIN")
            defer { try? db.exec("ROLLBACK") }
            let stmt = try db.statement("SELECT seq,body FROM messages WHERE chat=? AND body IS NOT NULL ORDER BY seq DESC LIMIT 1", [])
            defer { sqlite3_finalize(stmt) }
            var result: [String: [String: Any]] = [:]
            for id in Set(ids) {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                guard sqlite3_bind_text(stmt, 1, id, -1, transient) == SQLITE_OK else { throw Failure() }
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { continue }
                guard step == SQLITE_ROW else { throw Failure() }
                guard let body = sqlite3_column_text(stmt, 1),
                      var item = (try? JSONSerialization.jsonObject(with: Data(String(cString: body).utf8))) as? [String: Any] else { continue }
                item["_seq"] = sqlite3_column_int64(stmt, 0)
                result[id] = item
            }
            return result
        } catch { NSLog("SwiftChat history: %@", String(describing: error)); return [:] }
    }

    static func readPage(_ id: String, before: Int64?, limit: Int) -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        do {
            let db = try HistoryDB()
            let n = limit == Int.max ? -1 : max(1, min(500, limit))
            let rows = try db.rows("SELECT seq,body FROM messages WHERE chat=? AND body IS NOT NULL AND seq<CAST(? AS INTEGER) ORDER BY seq DESC LIMIT CAST(? AS INTEGER)", [id,String(before ?? Int64.max),String(n)])
            return rows.reversed().compactMap { row in
                guard let seq = Int64(row[0]), var obj = (try? JSONSerialization.jsonObject(with: Data(row[1].utf8))) as? [String: Any] else { return nil }
                obj["_seq"] = seq
                return obj
            }
        } catch { return [] }
    }
    static func scheduleCleanup() { worker.async { cleanup() } }
    private static func cleanup() {
        var policy = ""
        var jobs: [(String, String)] = []
        var mode = ""
        _ = transaction { db in
            guard let raw = try db.meta("policy"),
                  let p = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                  let n = p["value"] as? Int, n > 0, n <= Int(Int32.max) else { return }
            policy = raw
            mode = p["mode"] as? String ?? ""
            if mode == "days" {
                let cutoff = Int64(Date().timeIntervalSince1970 * 1000) - Int64(n) * 86400000
                jobs = [("", String(cutoff))]
            } else if mode == "count" {
                jobs = try db.rows("SELECT chat, (SELECT seq FROM messages m WHERE m.chat=c.chat AND body IS NOT NULL ORDER BY seq DESC LIMIT 1 OFFSET CAST(? AS INTEGER)) FROM (SELECT DISTINCT chat FROM messages WHERE body IS NOT NULL) c", [String(n-1)])
                    .filter { !$0[1].isEmpty }.map { ($0[0], $0[1]) }
            }
        }
        for (chat, bound) in jobs {
            while true {
                var count = 0
                let ok = transaction { db in
                    guard try db.meta("policy") == policy else { return }
                    if mode == "days" {
                        try db.run("UPDATE messages SET body=NULL WHERE seq IN (SELECT seq FROM messages WHERE body IS NOT NULL AND coalesce(json_extract(CASE WHEN json_valid(body) THEN body ELSE '{}' END,'$.delivery'),'') NOT IN ('pending','relayed') AND ts<CAST(? AS INTEGER) LIMIT 500)", [bound])
                    } else {
                        try db.run("UPDATE messages SET body=NULL WHERE seq IN (SELECT seq FROM messages WHERE body IS NOT NULL AND coalesce(json_extract(CASE WHEN json_valid(body) THEN body ELSE '{}' END,'$.delivery'),'') NOT IN ('pending','relayed') AND chat=? AND seq<CAST(? AS INTEGER) LIMIT 500)", [chat,bound])
                    }
                    count = Int(sqlite3_changes(db.db))
                }
                if !ok || count < 500 { break }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }
}
