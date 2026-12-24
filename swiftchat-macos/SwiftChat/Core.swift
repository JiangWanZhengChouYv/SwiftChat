import Foundation
import Darwin

struct PendingRequest: Identifiable {
    let key: String
    let peerId: String
    let peerNick: String
    let ip: String
    let code: String
    let kind: String      // pair | group
    let groupName: String
    var id: String { key }
}

struct PairResultInfo {
    let peerId: String
    let peerNick: String
    let ok: Bool
    let code: String
    let error: String
}

struct InboxEvent {
    let peerId: String
    let text: String
    let ts: UInt64
}

struct ConversationItem: Identifiable {
    let id: String
    let nick: String
    let kind: String      // dm | group
    let last: String
    let ts: UInt64
}

struct ContactItem: Identifiable {
    let id: String
    let nick: String
    let online: Bool
    let ip: String
    let port: UInt16
    let lastSeen: UInt64
}

struct DomainPeerInfo: Identifiable {
    let id: String
    let nick: String
    let online: Bool
    let lastSeen: UInt64
}

struct DomainInfo: Identifiable {
    let id: String
    let name: String
    let custom: Bool
    let peers: [DomainPeerInfo]
    let firstSeen: UInt64
    let lastSeen: UInt64
    let isCurrent: Bool
}

struct GraphNodeInfo: Identifiable {
    let id: String
    let nick: String
    let kind: String      // self | peer | online
    let online: Bool
}

struct GraphEdgeInfo: Identifiable {
    let id: String
    let from: String
    let to: String
    let kind: String      // friend | domain | relay
    let count: Int
}

struct GraphData {
    let nodes: [GraphNodeInfo]
    let edges: [GraphEdgeInfo]
}

/// 等待 UI 对配对/入群请求做决定。
final class DecisionStore {
    private let cond = NSCondition()
    private var decisions: [String: Bool] = [:]

    func submit(_ key: String, accept: Bool) {
        cond.lock()
        decisions[key] = accept
        cond.broadcast()
        cond.unlock()
    }

    func wait(_ key: String, timeout: TimeInterval) -> Bool? {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock(); defer { cond.unlock() }
        while decisions[key] == nil {
            if !cond.wait(until: deadline) { break }
        }
        return decisions.removeValue(forKey: key)
    }
}

struct TransferItem {
    let id: String
    let peerId: String
    let name: String
    let size: UInt64
    let dir: String
    var done: Bool
}

final class ChatCore {
    static let shared = ChatCore()

    let lock = NSLock()
    let decisions = DecisionStore()

    var settings = Settings()
    var myID = ""
    var myNick = ""
    var myPort: UInt16 = 0
    var saveDir = ""
    var discovery: Discovery?

    /// 收到新私聊/群消息时回调（在主线程），用于界面通知与未读。
    var onGroupCatchUp: ((String, String, String, Int) -> Void)?
    var onIncoming: ((_ peerId: String, _ title: String, _ body: String) -> Void)?
    /// 配对完成回调（在主线程）。
    var onPairResult: (() -> Void)?

    private var pending: [PendingRequest] = []
    private var pairResults: [PairResultInfo] = []
    private var inboxEvents: [InboxEvent] = []
    private var seen = Set<String>()
    private var items: [TransferItem] = []
    private var running = false
    var listenFD: Int32 = -1

    init() {}

    // MARK: - 启动 / 停止

    func start() {
        storageLock.lock()
        var s = Storage.loadSettings()
        if s.nick.trimmingCharacters(in: .whitespaces).isEmpty {
            s.nick = "Mac \(Int.random(in: 100...999))"
            Storage.saveSettings(s)
        }
        if s.save_dir.isEmpty {
            s.save_dir = (ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) + "/Downloads"
            Storage.saveSettings(s)
        }
        settings = s
        myID = s.device_id
        myNick = s.nick
        saveDir = s.save_dir
        storageLock.unlock()

        _ = Crypto.loadKeys()
        backfillPeerNicks()

        let picked: (Int, [UInt16])
        if s.port_group == 0 {
            picked = autoPickGroup() ?? (1, [portRanges[0].0])
        } else if let ports = manualGroup(s.port_group) {
            picked = (s.port_group, ports)
        } else {
            picked = autoPickGroup() ?? (1, [portRanges[0].0])
        }
        myPort = picked.1.first ?? portRanges[0].0

        startReceiver(port: myPort)

        let interval = s.broadcast_ms == 0 ? 1500 : s.broadcast_ms
        let d = Discovery(id: myID, nick: myNick, port: myPort, intervalMs: interval, rank: s.rank)
        d.friendsProvider = { [weak self] in
            self?.trustedPeersSnapshot().map { $0.id } ?? []
        }
        d.relaysProvider = { Relay.relayTargets() }
        d.onPeerOnline = { [weak self] id, relays, isNew in
            self?.onPeerOnline(id: id, relays: relays, isNew: isNew)
        }
        if !d.start() {
            NSLog("[SwiftChat] UDP 发现启动失败，端口 \(myPort) 可能被占用")
        }
        discovery = d
        running = true
        Thread.detachNewThread { [weak self] in self?.maintenanceLoop() }
        Thread.detachNewThread { [weak self] in self?.outboxRetryLoop() }
    }

    /// 离线待发队列：只要有待发消息且收件人在线，就每 3 秒尝试补发一次，不必等 300 秒巡检。
    private func outboxRetryLoop() {
        Thread.sleep(forTimeInterval: 2)
        while running {
            let pending = loadOutbox()
            if !pending.isEmpty {
                let online = discovery?.visiblePeersSnapshot() ?? []
                for p in online where pending.contains(where: { $0.peer_id == p.id }) {
                    _ = flushOutbox(peerId: p.id, ip: p.ip, port: p.port)
                }
            }
            Thread.sleep(forTimeInterval: 3)
        }
    }

    func stop() {
        running = false
        discovery?.stop()
    }

    private func maintenanceLoop() {
        // 与 Rust 版一致：启动 10 秒后做一次对账，之后每 300 秒一次
        Thread.sleep(forTimeInterval: 10)
        while running {
            let online = discovery?.visiblePeersSnapshot() ?? []
            for p in online {
                if outboxHas(peerId: p.id) || !Crypto.hasKey(p.id) {
                    _ = flushOutbox(peerId: p.id, ip: p.ip, port: p.port)
                }
            }
            _ = fullSync()
            let groups = loadGroups()
            for g in groups where g.owner_id == myID {
                broadcastMembers(groupId: g.id)
            }
            Thread.sleep(forTimeInterval: 300)
        }
    }

    // MARK: - 内存状态

    func setNick(_ nick: String) {
        let trimmed = nick.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return }
        storageLock.lock()
        var s = Storage.loadSettings()
        s.nick = trimmed
        Storage.saveSettings(s)
        settings = s
        storageLock.unlock()
        lock.lock(); myNick = trimmed; lock.unlock()
        discovery?.updateNick(trimmed)
    }

    func reloadSettings() -> Settings {
        storageLock.lock()
        let s = Storage.loadSettings()
        storageLock.unlock()
        return s
    }

    /// 保存设置页：昵称立即生效；端口段需重启后生效；接收目录立即生效。
    /// 返回是否需要重启。
    @discardableResult
    func applySettings(nick: String, portGroup: Int, saveDir dir: String) -> Bool {
        let n = nick.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty && n != myNick { setNick(n) }
        storageLock.lock(); defer { storageLock.unlock() }
        var s = Storage.loadSettings()
        var restart = false
        if s.port_group != portGroup {
            s.port_group = portGroup
            restart = true
        }
        let d = dir.trimmingCharacters(in: .whitespaces)
        let resolved = d.isEmpty
            ? ((ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) + "/Downloads")
            : d
        if s.save_dir != resolved {
            s.save_dir = resolved
            saveDir = resolved
        }
        Storage.saveSettings(s)
        settings = s
        return restart
    }

    // MARK: - 联系人 / 会话清理

    func deleteContact(_ peerId: String) {
        storageLock.lock()
        var s = Storage.loadSettings()
        Storage.removePeerRecord(&s, id: peerId)
        Storage.saveSettings(s)
        settings = s
        storageLock.unlock()
        Storage.deleteChat(peerId)
    }

    /// 删除配对：只移除信任/好友记录，保留聊天记录；之后需重新输入验证码配对。
    func unpairPeer(_ peerId: String) {
        storageLock.lock()
        var s = Storage.loadSettings()
        Storage.removePeerRecord(&s, id: peerId)
        Storage.saveSettings(s)
        settings = s
        storageLock.unlock()
    }

    func clearChatHistory(_ id: String) {
        Storage.clearChat(id)
    }

    /// 用已有数据（群成员、中继缓存、好友列表）补齐历史设备的昵称。
    private func backfillPeerNicks() {
        for g in loadGroups() {
            for m in g.members { rememberPeerNick(m.id, m.nick) }
        }
        for it in Relay.loadRelayAll() {
            rememberPeerNick(it.from_id, it.from_nick)
        }
        for p in reloadSettings().peers {
            rememberPeerNick(p.id, p.nick)
        }
    }

    /// 记住某设备最近一次对外显示的昵称（离线后域、存储、中继里仍能显示名字而不是设备 ID）。
    func rememberPeerNick(_ id: String, _ nick: String, authenticated: Bool = false) {
        let n = nick.trimmingCharacters(in: .whitespaces)
        if id.isEmpty || n.isEmpty || id == myID { return }
        storageLock.lock(); defer { storageLock.unlock() }
        var s = Storage.loadSettings()
        var meta = s.contacts_meta[id] ?? ContactMeta()
        var changed = false
        if authenticated, let i = s.peers.firstIndex(where: { $0.id == id && $0.trusted }),
           s.peers[i].nick != n, n != id {
            s.peers[i].nick = n
            changed = true
        }
        if !changed && meta.nick == n { return }
        meta.nick = n
        s.contacts_meta[id] = meta
        Storage.saveSettings(s)
        settings = s
    }

    // MARK: - 域历史

    func currentDomain() -> String {
        let parts = Net.localIPv4().split(separator: ".")
        guard parts.count == 4 else { return "" }
        return "\(parts[0]).\(parts[1]).\(parts[2])"
    }

    func touchDomainHistory() {
        let dom = currentDomain()
        let online = discovery?.visiblePeersSnapshot() ?? []
        if dom.isEmpty { return }
        storageLock.lock(); defer { storageLock.unlock() }
        var st = Storage.loadSettings()
        let now = nowMs()
        var changed = false
        for p in online {
            var meta = st.contacts_meta[p.id] ?? ContactMeta()
            if meta.domain != dom { meta.domain = dom; changed = true }
            meta.last_seen = now
            st.contacts_meta[p.id] = meta
        }
        // 即使当前域没有在线设备也记录：换到新网段后域列表立即出现新域并标为「当前」
        var rec = st.domain_history[dom] ?? DomainRecord()
        if rec.first_seen == 0 { rec.first_seen = now; changed = true }
        let stale = now > rec.last_seen + 30_000 || rec.last_seen > now
        if stale { rec.last_seen = now; changed = true }
        for p in online where !rec.peers.contains(p.id) { rec.peers.append(p.id); changed = true }
        st.domain_history[dom] = rec
        if changed { Storage.saveSettings(st) }
    }

    func domainsSnapshot() -> [DomainInfo] {
        touchDomainHistory()
        let s = reloadSettings()
        let online = discovery?.visiblePeersSnapshot() ?? []
        let cur = currentDomain()
        let now = nowMs()
        var hist = s.domain_history
        if !cur.isEmpty && !online.isEmpty {
            var rec = hist[cur] ?? DomainRecord()
            if rec.last_seen == 0 { rec.last_seen = now }
            for p in online where !rec.peers.contains(p.id) { rec.peers.append(p.id) }
            hist[cur] = rec
        }
        let peerByID = Dictionary(s.peers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [DomainInfo] = []
        for (id, rec) in hist {
            var ps: [DomainPeerInfo] = [
                DomainPeerInfo(id: myID, nick: myNick, online: true, lastSeen: now)
            ]
            for pid in rec.peers where pid != myID {
                if let on = online.first(where: { $0.id == pid }) {
                    ps.append(DomainPeerInfo(id: pid, nick: on.nick, online: true, lastSeen: on.seen))
                } else {
                    let nick: String = {
                        if let p = peerByID[pid], !p.nick.isEmpty { return p.nick }
                        let remembered = s.contacts_meta[pid]?.nick ?? ""
                        if !remembered.isEmpty { return remembered }
                        return pid.count > 10 ? String(pid.prefix(10)) + "…" : pid
                    }()
                    let seen = s.contacts_meta[pid]?.last_seen ?? 0
                    ps.append(DomainPeerInfo(id: pid, nick: nick, online: false, lastSeen: seen))
                }
            }
            ps.sort { ($0.online ? 1 : 0, $0.lastSeen) > ($1.online ? 1 : 0, $1.lastSeen) }
            let custom = s.domains[id] ?? ""
            out.append(DomainInfo(
                id: id,
                name: custom.isEmpty ? id : custom,
                custom: !custom.isEmpty,
                peers: ps,
                firstSeen: rec.first_seen,
                lastSeen: rec.last_seen,
                isCurrent: id == cur
            ))
        }
        out.sort { ($0.isCurrent ? 1 : 0, $0.lastSeen) > ($1.isCurrent ? 1 : 0, $1.lastSeen) }
        return out
    }

    func renameDomain(_ domain: String, name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        storageLock.lock(); defer { storageLock.unlock() }
        var s = Storage.loadSettings()
        if n.isEmpty { s.domains.removeValue(forKey: domain) } else { s.domains[domain] = n }
        Storage.saveSettings(s)
        settings = s
    }

    // MARK: - 关系图

    func graphData() -> GraphData {
        let s = reloadSettings()
        let online = discovery?.visiblePeersSnapshot() ?? []
        var nodes: [GraphNodeInfo] = [
            GraphNodeInfo(id: myID, nick: myNick, kind: "self", online: true)
        ]
        var edges: [GraphEdgeInfo] = []
        // 只认本机自己的已配对列表；未配对（含只配对了对方一侧）的在线设备画虚线
        let trustedPeers = s.peers.filter { $0.trusted }
        let trustedIDs = Set(trustedPeers.map { $0.id })
        for p in trustedPeers where p.id != myID {
            let on = online.contains { $0.id == p.id }
            let nick = !p.nick.isEmpty ? p.nick : (s.contacts_meta[p.id]?.nick ?? p.id)
            nodes.append(GraphNodeInfo(id: p.id, nick: nick, kind: "peer", online: on))
            edges.append(GraphEdgeInfo(id: "\(myID)->\(p.id)", from: myID, to: p.id, kind: "friend", count: 0))
        }
        for p in online where p.id != myID && !trustedIDs.contains(p.id) {
            let nick = !p.nick.isEmpty ? p.nick : (s.contacts_meta[p.id]?.nick ?? p.id)
            nodes.append(GraphNodeInfo(id: p.id, nick: nick, kind: "online", online: true))
            edges.append(GraphEdgeInfo(id: "\(myID)->\(p.id)", from: myID, to: p.id, kind: "domain", count: 0))
        }
        // 中继声明不等于配对。只展示涉及本机或本机好友的代收关系。
        let discovered = discovery?.peersSnapshot() ?? []
        var ids = Set(nodes.map(\.id))
        func endpoint(_ id: String) {
            guard ids.insert(id).inserted else { return }
            let peer = discovered.first { $0.id == id }
            let name = peer?.nick ?? s.contacts_meta[id]?.nick ?? ""
            nodes.append(GraphNodeInfo(id: id, nick: name.isEmpty ? "设备 " + id.suffix(4) : name,
                                       kind: "relay", online: peer != nil))
        }
        func route(_ holder: String, _ target: String, _ count: Int) {
            guard !target.isEmpty, holder != target else { return }
            endpoint(holder)
            endpoint(target)
            edges.append(GraphEdgeInfo(id: "relay-\(holder)->\(target)", from: holder,
                                       to: target, kind: "relay", count: count))
        }
        for peer in discovered where peer.protocolVersion == 2 && peer.id != myID {
            for target in Set(peer.relays) where target == myID ||
                (trustedIDs.contains(peer.id) && trustedIDs.contains(target)) {
                route(peer.id, target, 0)
            }
        }
        let now = nowMs()
        var counts: [String: Int] = [:]
        for item in Relay.loadRelayAll() where item.ts >= now - 604_800_000 {
            counts[item.to, default: 0] += 1
        }
        for (target, count) in counts { route(myID, target, count) }
        return GraphData(nodes: nodes, edges: edges)
    }

    // MARK: - 存储明细

    func storageInfo() -> StorageSummary {
        let s = reloadSettings()
        let groups = loadGroups()
        let nickOf: (String) -> String = { id in
            let peer = s.peers.first(where: { $0.id == id })
            for case let name? in [peer?.nick, s.contacts_meta[id]?.nick] {
                if !name.isEmpty && name != id && !(name.hasPrefix("dev-") && id.hasPrefix(name)) {
                    return name
                }
            }
            return "未知设备 " + id.suffix(4)
        }
        var entries: [StorageEntry] = []
        var total: UInt64 = 0
        for (id, size, count) in Storage.chatStats() {
            let kind: String
            let name: String
            let detail: String
            if let g = groups.first(where: { $0.id == id }) {
                kind = "group"; name = g.name; detail = "群聊 · \(g.members.count) 人"
            } else {
                kind = "dm"; name = nickOf(id); detail = "私聊"
            }
            total += size
            entries.append(StorageEntry(id: id, kind: kind, name: name, size: size, count: count, detail: detail))
        }
        var relayAgg: [String: (cnt: Int, size: UInt64, from: String, to: String)] = [:]
        for it in Relay.loadRelayAll() {
            let key = "\(it.from_id)|\(it.to)"
            var ent = relayAgg[key] ?? (0, 0, it.from_id, it.to)
            ent.cnt += 1
            ent.size += UInt64(it.cipher.utf8.count)
            relayAgg[key] = ent
        }
        for (key, ent) in relayAgg {
            let fromNick = nickOf(ent.from)
            let toNick = nickOf(ent.to)
            total += ent.size
            entries.append(StorageEntry(
                id: "relay:\(key)", kind: "relay",
                name: "\(fromNick) → \(toNick)", size: ent.size, count: ent.cnt,
                detail: "\(fromNick) 发给 \(toNick)"
            ))
        }
        entries.sort { $0.size > $1.size }
        return StorageSummary(total: total, entries: entries)
    }

    func trustedPeersSnapshot() -> [PeerRecord] {
        reloadSettings().peers.filter { $0.trusted }
    }

    func markTrusted(peerId: String, nick: String, ip: String, port: UInt16) {
        storageLock.lock()
        var s = Storage.loadSettings()
        Storage.upsertPeer(&s, PeerRecord(id: peerId, nick: nick, ip: ip, port: port,
                                          trusted: true, last_seen: nowMs()))
        Storage.saveSettings(s)
        settings = s
        storageLock.unlock()
    }

    func markSeen(_ msgId: String) -> Bool {
        if msgId.isEmpty { return true }
        lock.lock(); defer { lock.unlock() }
        if seen.contains(msgId) { return false }
        seen.insert(msgId)
        if seen.count > 4000 { seen.removeAll() }
        return true
    }

    func addPending(_ p: PendingRequest) {
        lock.lock()
        pending.append(p)
        lock.unlock()
    }

    func removePending(_ key: String) {
        lock.lock()
        pending.removeAll { $0.key == key }
        lock.unlock()
    }

    func pendingSnapshot() -> [PendingRequest] {
        lock.lock(); defer { lock.unlock() }
        return pending
    }

    func answer(key: String, accept: Bool) {
        decisions.submit(key, accept: accept)
    }

    func addPairResult(_ r: PairResultInfo) {
        lock.lock()
        pairResults.append(r)
        lock.unlock()
    }

    func takePairResults() -> [PairResultInfo] {
        lock.lock(); defer { lock.unlock() }
        let out = pairResults
        pairResults = []
        return out
    }

    func pushInbox(_ peerId: String, _ text: String, _ ts: UInt64) {
        lock.lock()
        inboxEvents.append(InboxEvent(peerId: peerId, text: text, ts: ts))
        if inboxEvents.count > 500 { inboxEvents.removeFirst(100) }
        lock.unlock()
    }

    func takeInbox() -> [InboxEvent] {
        lock.lock(); defer { lock.unlock() }
        let out = inboxEvents
        inboxEvents = []
        return out
    }

    func addItem(_ item: TransferItem) {
        lock.lock(); items.append(item); lock.unlock()
    }

    func updateItem(peerId: String, name: String, done: Bool) {
        lock.lock()
        if let i = items.firstIndex(where: { $0.peerId == peerId && $0.name == name }) {
            let old = items[i]
            items[i] = TransferItem(id: old.id, peerId: old.peerId, name: old.name,
                                    size: old.size, dir: old.dir, done: done)
        }
        lock.unlock()
    }

    func itemsSnapshot() -> [TransferItem] {
        lock.lock(); defer { lock.unlock() }
        return items
    }

    // MARK: - 给界面用的快照

    func conversationsSnapshot() -> [ConversationItem] {
        var out: [ConversationItem] = []
        let s = reloadSettings()
        let groups = loadGroups()
        let summaries = Storage.lastChats(s.peers.filter { $0.trusted }.map(\.id) + groups.map(\.id))
        for p in s.peers where p.trusted {
            let last = summaries[p.id]
            let text = last.map { m -> String in
                if (m["type"] as? String) == "file" {
                    return "[文件] \(m["name"] as? String ?? "")"
                }
                return m["text"] as? String ?? ""
            } ?? ""
            let ts = (last?["ts"] as? NSNumber)?.uint64Value ?? 0
            let nick = !p.nick.isEmpty ? p.nick : (s.contacts_meta[p.id]?.nick ?? p.id)
            out.append(ConversationItem(id: p.id, nick: nick, kind: "dm", last: text, ts: ts))
        }
        for g in groups {
            let last = summaries[g.id]
            let text = last.map { m -> String in
                if (m["type"] as? String) == "file" {
                    return "[文件] \(m["name"] as? String ?? "")"
                }
                return m["text"] as? String ?? ""
            } ?? ""
            let ts = (last?["ts"] as? NSNumber)?.uint64Value ?? 0
            out.append(ConversationItem(id: g.id, nick: g.name, kind: "group", last: text, ts: ts))
        }
        out.sort { $0.ts > $1.ts }
        return out
    }

    func contactsSnapshot() -> [ContactItem] {
        let s = reloadSettings()
        let online = discovery?.visiblePeersSnapshot() ?? []
        var out: [ContactItem] = []
        for p in s.peers where p.trusted {
            let nick = !p.nick.isEmpty ? p.nick : (s.contacts_meta[p.id]?.nick ?? p.id)
            if let o = online.first(where: { $0.id == p.id }) {
                out.append(ContactItem(id: p.id, nick: nick, online: true, ip: o.ip, port: o.port,
                                       lastSeen: o.seen))
            } else {
                out.append(ContactItem(id: p.id, nick: nick, online: false, ip: p.ip, port: p.port,
                                       lastSeen: p.last_seen))
            }
        }
        out.sort { ($0.online ? 1 : 0, $0.lastSeen) > ($1.online ? 1 : 0, $1.lastSeen) }
        return out
    }

    func peersSnapshot() -> [UdpPeer] {
        let online = discovery?.visiblePeersSnapshot() ?? []
        let trustedIds = Set(trustedPeersSnapshot().map { $0.id })
        return online.filter { !trustedIds.contains($0.id) }
    }
}
