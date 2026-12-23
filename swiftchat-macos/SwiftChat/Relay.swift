import Foundation

/// 离线中继与「每人一份中继者名单」。
/// 与 Rust 版协议一致：relay_dm / relay_fetch / holders / relays 声明。
enum Relay {
    private static let lock = NSRecursiveLock()

    // MARK: - 密文存储 relay_store.json

    static func storePath() -> URL { Storage.file("relay_store.json") }
    static func listsPath() -> URL { Storage.file("relay_lists.json") }

    static func loadRelayAll() -> [RelayItem] {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: storePath()) else { return [] }
        return (try? JSONDecoder().decode([RelayItem].self, from: d)) ?? []
    }

    static func saveRelayAll(_ items: [RelayItem]) {
        lock.lock()
        defer { lock.unlock() }
        Storage.writePretty(storePath(), items)
    }

    static func acknowledge(_ item: RelayItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let remaining = loadRelayAll().filter {
            $0.msg_id != item.msg_id || $0.from_id != item.from_id || $0.to != item.to || $0.to_key != item.to_key
        }
        do {
            try JSONEncoder().encode(remaining).write(to: storePath(), options: .atomic)
            return true
        } catch { return false }
    }

    static func storeRelay(_ item: RelayItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var list = loadRelayAll()
        if let existing = list.first(where: { $0.msg_id == item.msg_id && $0.from_id == item.from_id && $0.to == item.to }) {
            return existing.to_key == item.to_key
        }
        list.append(item)
        do {
            try JSONEncoder().encode(list).write(to: storePath(), options: .atomic)
            return true
        } catch { return false }
    }

    static func loadRelayFor(to: String, key: String) -> [RelayItem] {
        loadRelayAll().filter { $0.to == to && $0.to_key == key && !key.isEmpty }
    }

    static func frame(_ item: RelayItem) -> [String: Any] {
        ["t":"relay_dm","id":ChatCore.shared.myID,"to":item.to,"to_key":item.to_key,
         "from_id":item.from_id,"from_nick":item.from_nick,"cipher":item.cipher,"nonce":item.nonce,
         "msg_id":item.msg_id,"ts":item.ts,"depth":item.depth,"holders":item.holders]
    }

    // MARK: - 中继者名单 relay_lists.json

    static func loadLists() -> RelayListStore {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: listsPath()) else { return RelayListStore() }
        return (try? JSONDecoder().decode(RelayListStore.self, from: d)) ?? RelayListStore()
    }

    static func saveLists(_ s: RelayListStore) {
        Storage.writePretty(listsPath(), s)
    }

    static func mergeHolders(_ store: inout RelayListStore, target: String, holders: [String]) -> Bool {
        if target.isEmpty || holders.isEmpty { return false }
        var entry = store.lists[target] ?? []
        var changed = false
        for h in holders where !h.isEmpty && h != target {
            if !entry.contains(h) {
                entry.append(h)
                changed = true
            }
        }
        if changed { store.lists[target] = entry }
        return changed
    }

    static func rememberRelayHolders(_ target: String, _ holders: [String]) {
        if target.isEmpty || holders.isEmpty { return }
        lock.lock(); defer { lock.unlock() }
        var store = loadLists()
        if mergeHolders(&store, target: target, holders: holders) {
            saveLists(store)
        }
    }

    /// 发现层收到对方 HELLO/HERE：对方声明正在为 relays 里的设备代收消息。
    static func rememberPeerRelays(_ peerId: String, _ relays: [String]) {
        if peerId.isEmpty || relays.isEmpty { return }
        lock.lock(); defer { lock.unlock() }
        var store = loadLists()
        var changed = false
        for t in relays where !t.isEmpty && t != peerId {
            if mergeHolders(&store, target: t, holders: [peerId]) { changed = true }
        }
        if changed { saveLists(store) }
    }

    /// 本机当前为哪些设备代收着未过期密文（随 HELLO 广播）。
    static func relayTargets() -> [String] {
        let cutoff = nowMs() > 7 * 24 * 3600 * 1000 ? nowMs() - 7 * 24 * 3600 * 1000 : 0
        var out: [String] = []
        for it in loadRelayAll() {
            if it.ts < cutoff || it.to.isEmpty { continue }
            if !out.contains(it.to) { out.append(it.to) }
        }
        return out
    }

    // MARK: - 中继帧收发

    static func forwardRelay(_ item: RelayItem, to peer: UdpPeer) -> Bool {
        guard Crypto.peerKey(peer.id) != nil,
              let fd = Net.tcpConnect(host: peer.ip, port: peer.port, timeout: 3),
              let conn = LineConn(fd: fd, ip: peer.ip, peerID: peer.id, mode: "chat") else { return false }
        defer { conn.close() }
        guard conn.sameDomain, conn.writeJSON(frame(item)), let response = readFrame(conn) else { return false }
        return asStr(response,"t") == "relay_stored" && asStr(response,"msg_id") == item.msg_id
    }

    static func relayDm(peerId: String, text: String, msgId: String, receipt: Bool = false) -> Bool {
        let core = ChatCore.shared
        guard let key = Crypto.peerKey(peerId),
              let payload = try? JSONSerialization.data(withJSONObject: [
                  "id":msgId,"to":peerId,"kind":receipt ? "receipt" : "msg","text":text
              ]),
              let (cipher, nonce) = Crypto.encrypt(peerId, String(decoding: payload, as: UTF8.self)) else { return false }
        var item = RelayItem()
        item.to = peerId; item.to_key = key; item.from_id = core.myID; item.from_nick = core.myNick
        item.msg_id = msgId; item.ts = nowMs(); item.cipher = cipher; item.nonce = nonce
        item.depth = 1
        let peers = core.discovery?.peersSnapshot() ?? []
        if receipt, let peer = peers.first(where: { $0.id == peerId }), forwardRelay(item, to: peer) { return true }
        let known = loadLists().lists[peerId] ?? []
        let friends = peers.filter { $0.id != peerId && Crypto.peerKey($0.id) != nil }
        let preferred = friends.filter { known.contains($0.id) }
        var holders = preferred.filter { forwardRelay(item, to: $0) }.map(\.id)
        if holders.isEmpty { holders = friends.filter { !known.contains($0.id) && forwardRelay(item, to: $0) }.map(\.id) }
        rememberRelayHolders(peerId, holders)
        return !holders.isEmpty
    }

    static func processRelayDm(_ v: [String: Any], peerId: String, fetched: Bool = false) -> Bool {
        let core = ChatCore.shared
        var item = RelayItem()
        item.to = asStr(v,"to"); item.to_key = asStr(v,"to_key"); item.from_id = asStr(v,"from_id")
        item.from_nick = asStr(v,"from_nick"); item.cipher = asStr(v,"cipher"); item.nonce = asStr(v,"nonce")
        item.msg_id = asStr(v,"msg_id"); item.ts = asU64(v,"ts"); item.depth = asU64(v,"depth")
        guard !item.msg_id.isEmpty, !item.to.isEmpty, !item.to_key.isEmpty, !item.from_id.isEmpty,
              !item.cipher.isEmpty, !item.nonce.isEmpty, (1...2).contains(item.depth) else { return false }
        if item.to == core.myID {
            guard item.to_key == Crypto.myPublic(), Crypto.peerKey(item.from_id) != nil,
                  let clear = Crypto.decrypt(item.from_id,item.cipher,item.nonce),
                  let decoded = try? JSONSerialization.jsonObject(with: Data(clear.utf8)),
                  let payload = decoded as? [String: Any],
                  asStr(payload,"id") == item.msg_id, asStr(payload,"to") == core.myID else { return false }
            switch asStr(payload,"kind") {
            case "receipt":
                outboxFlushLock.lock()
                defer { outboxFlushLock.unlock() }
                let original = asStr(payload,"text")
                if core.loadOutbox().contains(where: { $0.id == original && $0.peer_id == item.from_id }) {
                    guard !Storage.hasMessage(item.from_id,original) || Storage.updateDelivery(item.from_id,messageID:original,delivery:"delivered"),
                          Storage.removeOutbox(original) else { return false }
                }
            case "msg":
                let existed = Storage.hasMessage(item.from_id,item.msg_id)
                let text = asStr(payload,"text")
                guard Storage.appendChat(item.from_id,items:[[
                    "id":item.msg_id,"msg_id":item.msg_id,"peer_id":item.from_id,"dir":"in","type":"msg",
                    "text":text,"ts":item.ts,"relayed":true
                ]]) else { return false }
                if !existed {
                    core.pushInbox(item.from_id,text,item.ts)
                    DispatchQueue.main.async { core.onIncoming?(item.from_id,item.from_nick,text) }
                }
                let origin = item.from_id
                let id = item.msg_id
                if fetched {
                    return relayDm(peerId: origin, text: id, msgId: "receipt-\(id)", receipt: true)
                }
                Thread.detachNewThread {
                    _ = relayDm(peerId:origin,text:id,msgId:"receipt-\(id)",receipt:true)
                }
            default: return false
            }
            return true
        }
        guard !fetched, Crypto.peerKey(peerId) != nil,
              item.depth != 1 || item.from_id == peerId else { return false }
        item.holders = [core.myID]
        guard storeRelay(item) else { return false }
        if item.depth == 1 {
            item.depth = 2
            let forwarded = item
            Thread.detachNewThread {
                for peer in core.discovery?.peersSnapshot() ?? []
                    where peer.id != peerId && peer.id != forwarded.to && peer.id != core.myID {
                    _ = forwardRelay(forwarded,to:peer)
                }
            }
        }
        return true
    }

    private static let pullLock = NSLock()
    nonisolated(unsafe) private static var activeHolders = Set<String>()

    static func pullFromHolder(holderId: String, ip: String, port: UInt16, targetId: String) -> Int? {
        pullLock.lock()
        let started = activeHolders.insert(holderId).inserted
        pullLock.unlock()
        guard started else { return nil }
        defer {
            pullLock.lock()
            activeHolders.remove(holderId)
            pullLock.unlock()
        }
        guard let fd = Net.tcpConnect(host: ip, port: port, timeout: 3),
              let conn = LineConn(fd: fd, ip: ip, peerID: holderId, mode: "fetch") else { return nil }
        defer { conn.close() }
        guard conn.sameDomain, conn.writeJSON(["t":"relay_fetch","id":targetId,"to":targetId]) else { return nil }
        var count = 0
        while let response = readFrame(conn) {
            if asStr(response,"t") == "relay_end" { return count }
            guard asStr(response,"t") == "relay_dm" else { return nil }
            let origin = asStr(response,"from_id")
            let id = asStr(response,"msg_id")
            let existed = Storage.hasMessage(origin,id)
            let accepted = processRelayDm(response,peerId:holderId,fetched:true)
            if !existed && Storage.hasMessage(origin,id) { count += 1 }
            guard conn.writeJSON(["t":accepted ? "relay_ack" : "relay_retry","msg_id":id]) else { return nil }
        }
        return nil
    }

    static func syncRelayInbox(myId: String) -> Int {
        let known = Set(loadLists().lists[myId] ?? [])
        let online = ChatCore.shared.discovery?.peersSnapshot() ?? []
        var queried = Set<String>()
        var total = 0
        for preferred in [true, false] {
            for peer in online where peer.id != myId && !peer.ip.isEmpty && peer.port > 0
                && known.contains(peer.id) == preferred && queried.insert(peer.id).inserted {
                total += pullFromHolder(holderId:peer.id,ip:peer.ip,port:peer.port,targetId:myId) ?? 0
            }
        }
        return total
    }

}

extension ChatCore {
    /// 全量对账：补齐群消息，并向我的中继者名单拉取发给我的密文。
    func fullSync() -> Int {
        var total = 0
        for g in loadGroups() {
            total += syncGroup(groupId: g.id)
        }
        total += Relay.syncRelayInbox(myId: myID)
        return total
    }

    /// 上线及持有声明变化都可触发取件；仅新上线时尝试补发待发队列。
    func onPeerOnline(id: String, relays: [String], isNew: Bool) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            Relay.rememberPeerRelays(id, relays)
            guard let self else { return }
            let p = self.discovery?.peer(id: id)
            if isNew, let p, Crypto.peerKey(id) != nil {
                DispatchQueue.global(qos: .utility).async { self.syncSharedGroups(with: p) }
            }
            // 不论对方是不是中继者，新上线就先补发离线待发消息
            if isNew, let p { _ = self.flushOutbox(peerId: id, ip: p.ip, port: p.port) }
            // 重启时缓存可能早于好友发现恢复；好友上线后补齐第二跳副本。
            if isNew, let p, Crypto.peerKey(id) != nil {
                for var item in Relay.loadRelayAll()
                    where item.depth == 1 && item.from_id != id && item.to != id {
                    item.depth = 2
                    _ = Relay.forwardRelay(item, to: p)
                }
            }
            let myId = self.myID
            if myId.isEmpty || id == myId { return }
            let known = Relay.loadLists().lists[myId] ?? []
            let holdsForMe = relays.contains(myId)
            if !holdsForMe && (!isNew || (!known.isEmpty && !known.contains(id))) { return }
            guard let p else { return }
            _ = Relay.pullFromHolder(holderId: id, ip: p.ip, port: p.port, targetId: myId)
        }
    }
}
