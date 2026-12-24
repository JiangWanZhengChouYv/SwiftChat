import Foundation
import Darwin

// MARK: - JSON 取值辅助

func asDict(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }
func asStr(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
func asU64(_ d: [String: Any], _ k: String) -> UInt64 { (d[k] as? NSNumber)?.uint64Value ?? 0 }
func asU16(_ d: [String: Any], _ k: String) -> UInt16 { UInt16(clamping: (d[k] as? NSNumber)?.intValue ?? 0) }
func asInt(_ d: [String: Any], _ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
func asBool(_ d: [String: Any], _ k: String) -> Bool {
    if let b = d[k] as? Bool { return b }
    if let n = d[k] as? NSNumber { return n.boolValue }
    return false
}

func uniqueID() -> String { "\(nowMs())-\(randomHex(16))" }

/// 串行化 outbox 补发，避免定时重试与上线触发同时发送同一条消息。
let outboxFlushLock = NSLock()

extension ChatCore {

    // MARK: - TCP 接收服务

    func startReceiver(port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        Net.setNoSigPipe(fd)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = 0
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            NSLog("[SwiftChat] TCP 监听端口 \(port) 失败: \(String(cString: strerror(errno)))")
            close(fd)
            return
        }
        if listen(fd, 64) != 0 { close(fd); return }
        listenFD = fd
        Thread.detachNewThread { [weak self] in
            while true {
                var from = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let c = withUnsafeMutablePointer(to: &from) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &len)
                    }
                }
                if c < 0 {
                    if errno == EINTR { continue }
                    usleep(50_000)
                    continue
                }
                var ipChars = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var sinAddr = from.sin_addr
                inet_ntop(AF_INET, &sinAddr, &ipChars, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: ipChars)
                Thread.detachNewThread { [weak self] in
                    self?.handleIncoming(fd: c, ip: ip)
                }
            }
        }
    }

    func isTrusted(_ peerId: String) -> Bool {
        reloadSettings().peers.contains { $0.id == peerId && $0.trusted }
    }

    func freshAddr(id: String, fallbackIP: String, fallbackPort: UInt16) -> (String, UInt16) {
        if let p = discovery?.peer(id: id), !p.ip.isEmpty, p.port > 0 {
            return (p.ip, p.port)
        }
        return (fallbackIP, fallbackPort)
    }

    // MARK: - 处理入站连接

    func handleIncoming(fd: Int32, ip: String) {
        guard let conn = LineConn(fd: fd, ip: ip) else { return }
        defer { conn.close() }
        if conn.mode == "probe" {
            _ = conn.writeJSON(["nick": discovery?.currentNick() ?? myNick])
            return
        }
        Net.setTimeouts(fd, recv: conn.mode == "pair" ? 75 : 30, send: 10)
        guard let firstLine = conn.readLine(),
              let headAny = try? JSONSerialization.jsonObject(with: Data(firstLine.utf8)),
              let head = headAny as? [String: Any] else { return }

        let peerId = asStr(head, "id")
        let peerNick0 = asStr(head, "nick")
        let peerNick = peerNick0.isEmpty ? "未知设备" : peerNick0
        let kind = asStr(head, "t")
        guard peerId == conn.peerID else { return }
        if (kind == "relay_dm" || kind == "relay_fetch") && !conn.sameDomain { return }
        switch conn.mode {
        case "pair":
            guard kind == "pair" else { return }
            let accepted = confirmPair(conn, peerId: peerId, nick: peerNick, ip: ip, port: 0)
            addPairResult(PairResultInfo(peerId: peerId, peerNick: peerNick, ok: accepted,
                                         code: conn.code, error: accepted ? "" : "配对未确认"))
            DispatchQueue.main.async { [weak self] in self?.onPairResult?() }
            return
        case "fetch":
            guard kind == "relay_fetch", asStr(head, "to") == conn.peerID else { return }
            respondRelayFetch(conn, head)
            return
        case "chat":
            guard Crypto.peerKey(peerId) == conn.peerKey, kind != "pair", kind != "relay_fetch" else { return }
        default: return
        }
        if kind == "relay_dm" {
            if Relay.processRelayDm(head, peerId: peerId) {
                _ = conn.writeJSON(["t":"relay_stored","msg_id":asStr(head,"msg_id")])
            }
            return
        }

        // ---------- 群邀请 ----------
        if kind == "group_invite" {
            if peerId.isEmpty { return }
            let gdict = asDict(head["group"])
            let gid = asStr(gdict, "id")
            let gname0 = asStr(gdict, "name")
            let gname = gname0.isEmpty ? "群聊" : gname0
            guard !gid.isEmpty, asStr(gdict, "owner_id") == peerId,
                  !loadGroups().contains(where: { $0.id == gid && $0.owner_id != peerId }) else { return }
            let key = randomHex(4)
            addPending(PendingRequest(key: key, peerId: peerId, peerNick: peerNick, ip: ip,
                                      code: gid, kind: "group", groupName: gname))
            let decision = decisions.wait(key, timeout: 60)
            removePending(key)
            if decision == true {
                if let data = try? JSONSerialization.data(withJSONObject: gdict),
                   let g = try? JSONDecoder().decode(ChatGroup.self, from: data) {
                    upsertGroup(g)
                } else { return }
                _ = conn.writeJSON(["ok": true])
            } else {
                _ = conn.writeJSON(["ok": false])
            }
            return
        }

        // ---------- 其余请求必须已配对 ----------
        if !isTrusted(peerId) {
            _ = conn.writeJSON(["ok": false, "reason": "not_paired"])
            return
        }
        rememberPeerNick(peerId, peerNick0, authenticated: true)
        _ = conn.writeJSON(["ok": true, "pub": Crypto.myPublic()])

        frameLoop: while let line = conn.readLine() {
            guard let vAny = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
                  let v = vAny as? [String: Any] else { break }
            switch asStr(v, "t") {
            case "file":
                let id = asStr(v, "msg_id")
                let name = asStr(v, "name")
                guard !id.isEmpty, !name.isEmpty, name != ".", name != "..",
                      !name.contains("/"), !name.contains("\\"), v["size"] is NSNumber else { return }
                let size = asU64(v, "size")
                let directory = URL(fileURLWithPath: saveDir.isEmpty ? Storage.baseDir.path : saveDir)
                Storage.ensureDir(directory)
                let duplicate = Storage.hasMessage(peerId, id)
                let temp = directory.appendingPathComponent(".swiftchat-\(uniqueID()).part")
                defer { try? FileManager.default.removeItem(at: temp) }
                if !duplicate && !FileManager.default.createFile(atPath: temp.path, contents: nil) { return }
                let handle = duplicate ? nil : try? FileHandle(forWritingTo: temp)
                if !duplicate && handle == nil { return }
                defer { try? handle?.close() }
                var left = size
                do {
                    while left > 0 {
                        let count = Int(min(left, 65536))
                        guard let chunk = conn.readExact(count) else { return }
                        try handle?.write(contentsOf: chunk)
                        left -= UInt64(count)
                    }
                    if !duplicate {
                        try handle?.synchronize()
                        let original = directory.appendingPathComponent(name)
                        let path = FileManager.default.fileExists(atPath: original.path)
                            ? directory.appendingPathComponent(randomHex(4) + "-" + name) : original
                        let name = path.lastPathComponent
                        try FileManager.default.moveItem(at: temp, to: path)
                        guard Storage.appendChat(peerId, items: [[
                            "id": id, "msg_id": id, "peer_id": peerId, "dir": "in", "type": "file",
                            "name": name, "size": size, "ts": Int(nowMs())
                        ]]) else {
                            try? FileManager.default.removeItem(at: path)
                            return
                        }
                        addItem(TransferItem(id: id, peerId: peerId, name: name, size: size, dir: "in", done: true))
                    }
                } catch { return }
                guard conn.writeJSON(["t": "receipt", "msg_id": id]) else { return }

            case "msg":
                let id = asStr(v, "msg_id")
                guard !id.isEmpty, asBool(v, "enc"),
                      let text = Crypto.decrypt(peerId, asStr(v, "cipher"), asStr(v, "nonce")) else { return }
                let existed = Storage.hasMessage(peerId, id)
                let ts = nowMs()
                guard Storage.appendChat(peerId, items: [[
                    "id": id, "msg_id": id, "peer_id": peerId, "dir": "in", "type": "msg",
                    "text": text, "ts": Int(ts)
                ]]) else { return }
                if !existed {
                    rememberPeerNick(peerId, peerNick)
                    pushInbox(peerId, text, ts)
                    DispatchQueue.main.async { [weak self] in
                        self?.onIncoming?(peerId, peerNick, text)
                    }
                }
                guard conn.writeJSON(["t": "receipt", "msg_id": id]) else { return }

            case "group_msg":
                handleGroupMsgFrame(v, peerId: peerId)

            case "group_members":
                let gid = asStr(v, "group_id")
                guard loadGroups().contains(where: { $0.id == gid && $0.owner_id == peerId }) else { return }
                if let arr = v["members"] as? [[String: Any]] { mergeMembers(gid: gid, arr: arr) }
                if let k = v["key"] as? String, !k.isEmpty {
                    if var g = loadGroups().first(where: { $0.id == gid }), g.key != k {
                        g.key = k
                        upsertGroup(g)
                    }
                }

            case "group_sync":
                let gid = asStr(v, "group_id")
                guard let group = loadGroups().first(where: { $0.id == gid }),
                      group.members.contains(where: { $0.id == peerId }) else { return }
                var after = Int64(clamping: asU64(v,"after"))
                while true {
                    let page = Storage.chatAfter(gid, after: after, limit: 128)
                    guard let last = page.last else { return }
                    let end = Int64(clamping: asU64(last,"_seq"))
                    let ids = page.map { asStr($0,"msg_id").isEmpty ? asStr($0,"id") : asStr($0,"msg_id") }
                    guard end > after, conn.writeJSON(["t":"offer","ids":ids,"end":end]),
                          let want = readFrame(conn)?["want"] as? [String] else { return }
                    for (m,id) in zip(page,ids) where !id.isEmpty && want.contains(id) {
                        guard let (c,n) = Crypto.encryptWithKey(group.key,asStr(m,"text")),
                              conn.writeJSON(["t":"group_msg","group_id":gid,"msg_id":id,
                                "from_id":asStr(m,"from_id"),"from_nick":asStr(m,"from_nick"),
                                "ts":asU64(m,"ts"),"enc":true,"cipher":c,"nonce":n]) else { return }
                    }
                    after = end
                }

            case "bye":
                return

            default:
                break
            }
        }
    }

    private func respondRelayFetch(_ conn: LineConn, _ v: [String: Any]) {
        guard asStr(v,"to") == conn.peerID else { return }
        for item in Relay.loadRelayFor(to: conn.peerID, key: conn.peerKey) {
            guard conn.writeJSON(Relay.frame(item)), let reply = readFrame(conn),
                  asStr(reply,"msg_id") == item.msg_id else { return }
            if asStr(reply,"t") == "relay_ack" {
                guard Relay.acknowledge(item) else { return }
            } else if asStr(reply,"t") != "relay_retry" { return }
        }
        _ = conn.writeJSON(["t":"relay_end"])
    }

    // MARK: - 群消息处理（收到一条 group_msg 帧）

    func handleGroupMsgFrame(_ v: [String: Any], peerId: String) {
        let gid = asStr(v, "group_id")
        let msgId = asStr(v, "msg_id")
        let fromId0 = asStr(v, "from_id")
        let fromId = fromId0.isEmpty ? peerId : fromId0
        let fromNick = asStr(v, "from_nick")
        rememberPeerNick(fromId, fromNick)
        guard !msgId.isEmpty, asBool(v,"enc"),
              let group = loadGroups().first(where: { $0.id == gid }),
              group.members.contains(where: { $0.id == peerId }),
              let text = Crypto.decryptWithKey(group.key, asStr(v,"cipher"), asStr(v,"nonce")) else { return }
        let ts0 = asU64(v, "ts")
        let ts = ts0 == 0 ? nowMs() : ts0
        if gid.isEmpty || text.isEmpty { return }
        if Storage.hasMessage(gid, msgId) || !markSeen(msgId) { return }
        if group.owner_id == peerId, let arr = v["members"] as? [[String: Any]] { mergeMembers(gid: gid, arr: arr) }
        guard Storage.appendNewGroupMessages(gid, [[
            "id": uniqueID(), "peer_id": gid, "dir": "in", "type": "msg",
            "text": text, "ts": Int(ts), "from_id": fromId, "from_nick": fromNick,
            "msg_id": msgId
        ]])?.isEmpty == false else { return }
        pushInbox(gid, text, ts)
        if !asBool(v, "replay") {
            if let grp = loadGroups().first(where: { $0.id == gid }) {
                DispatchQueue.main.async { [weak self] in
                    self?.onIncoming?(gid, "\(fromNick) · \(grp.name)", text)
                }
                for m in grp.members where m.id != fromId && m.id != myID && m.id != peerId {
                    let (ip, port) = freshAddr(id: m.id, fallbackIP: m.ip, fallbackPort: m.port)
                    if ip.isEmpty || port == 0 { continue }
                    forwardGroupMsg(peerID: m.id, ip: ip, port: port, gid: gid, msgId: msgId,
                                    fromId: fromId, fromNick: fromNick, text: text,
                                    ts: ts, members: grp.members)
                }
            }
        }
    }

    // MARK: - 发起配对

    func pair(peer: UdpPeer) -> String {
        let id = myID
        let nick = myNick
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            guard let fd = Net.tcpConnect(host: peer.ip, port: peer.port, timeout: 5),
                  let conn = LineConn(fd: fd, ip: peer.ip, peerID: peer.id, mode: "pair") else {
                self.finishPair(peer: peer, code: "", ok: false, err: "配对握手失败")
                return
            }
            defer { conn.close() }
            let ok = conn.writeJSON(["t": "pair", "id": id, "nick": nick])
                && self.confirmPair(conn, peerId: peer.id, nick: peer.nick, ip: peer.ip, port: peer.port)
            self.finishPair(peer: peer, code: conn.code, ok: ok, err: ok ? "" : "配对未确认")
        }
        return ""
    }

    private func confirmPair(_ conn: LineConn, peerId: String, nick: String, ip: String, port: UInt16) -> Bool {
        let key = randomHex(8)
        addPending(PendingRequest(key: key, peerId: peerId, peerNick: nick, ip: ip,
                                  code: conn.code, kind: "pair", groupName: ""))
        let accepted = decisions.wait(key, timeout: 60) == true
        removePending(key)
        guard conn.writeJSON(["t": "pair_confirm", "ok": accepted]), accepted,
              let line = conn.readLine(),
              let reply = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              asStr(reply, "t") == "pair_confirm", reply["ok"] as? Bool == true,
              Crypto.pin(peerId, conn.peerKey) else { return false }
        markTrusted(peerId: peerId, nick: nick, ip: ip, port: port)
        return true
    }

    private func finishPair(peer: UdpPeer, code: String, ok: Bool, err: String) {
        addPairResult(PairResultInfo(peerId: peer.id, peerNick: peer.nick, ok: ok, code: code, error: err))
        DispatchQueue.main.async { [weak self] in self?.onPairResult?() }
    }

    // MARK: - 发送私聊

    func sendText(peerId: String, peerNick: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || !isTrusted(peerId) { return }
        let p = discovery?.peer(id: peerId)
        let item = OutboxItem(id: uniqueID(), peer_id: peerId, peer_nick: peerNick,
                              ip: p?.ip ?? "", port: p?.port ?? 0, text: trimmed, files: [], ts: nowMs())
        outboxFlushLock.lock()
        let queued = Storage.appendChatWithOutbox(peerId, message: [
            "id": item.id, "peer_id": peerId, "dir": "out", "type": "msg",
            "text": trimmed, "ts": Int(item.ts), "delivery": "pending"
        ], item: item)
        outboxFlushLock.unlock()
        guard queued else { return }
        Thread.detachNewThread { [weak self] in
            _ = self?.flushOutbox(peerId: peerId, ip: item.ip, port: item.port)
            if self?.loadOutbox().contains(where: { $0.id == item.id }) == true,
               Relay.relayDm(peerId: peerId, text: item.text, msgId: item.id) {
                outboxFlushLock.lock()
                if self?.loadOutbox().contains(where: { $0.id == item.id }) == true {
                    _ = Storage.updateDelivery(peerId, messageID: item.id, delivery: "relayed")
                }
                outboxFlushLock.unlock()
            }
        }
    }

    func sendFiles(peerId: String, peerNick: String, paths: [String]) {
        if paths.isEmpty || !isTrusted(peerId) { return }
        let p = discovery?.peer(id: peerId)
        let ip = p?.ip ?? ""
        let port = p?.port ?? 0
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber else { continue }
            let item = OutboxItem(id: uniqueID(), peer_id: peerId, peer_nick: peerNick,
                                  ip: ip, port: port, text: "", files: [path], ts: nowMs())
            guard Storage.appendChatWithOutbox(peerId, message: [
                "id": item.id + "-0", "peer_id": peerId, "dir": "out", "type": "file",
                "name": url.lastPathComponent, "size": size, "ts": item.ts, "delivery": "pending"
            ], item: item) else { break }
        }
        Thread.detachNewThread { [weak self] in
            _ = self?.flushOutbox(peerId: peerId, ip: ip, port: port)
        }
    }

    private func sendFileFrame(_ conn: LineConn, path: String, id: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard conn.writeJSON(["t": "file", "msg_id": id, "name": url.lastPathComponent, "size": size]) else { return false }
        var left = size.uint64Value
        while left > 0 {
            let count = Int(min(left, 65536))
            guard let chunk = try? handle.read(upToCount: count), !chunk.isEmpty,
                  conn.write(chunk) else { return false }
            left -= UInt64(chunk.count)
        }
        guard let receipt = readFrame(conn) else { return false }
        return asStr(receipt, "t") == "receipt" && asStr(receipt, "msg_id") == id
    }

    private func sendMessageFrame(_ conn: LineConn, peerId: String, text: String, id: String) -> Bool {
        guard let (cipher, nonce) = Crypto.encrypt(peerId, text),
              conn.writeJSON(["t": "msg", "msg_id": id, "enc": true, "cipher": cipher, "nonce": nonce]),
              let receipt = readFrame(conn) else { return false }
        return asStr(receipt, "t") == "receipt" && asStr(receipt, "msg_id") == id
    }

    // MARK: - 离线队列 outbox

    func loadOutbox() -> [OutboxItem] { Storage.loadOutbox() }

    func outboxHas(peerId: String) -> Bool {
        loadOutbox().contains { $0.peer_id == peerId }
    }

    func outboxCount() -> Int { loadOutbox().count }

    /// 对方在线后补发离线消息；返回成功送出的条数。
    @discardableResult
    func flushOutbox(peerId: String, ip: String, port: UInt16) -> Int {
        outboxFlushLock.lock()
        defer { outboxFlushLock.unlock() }
        let list = loadOutbox()
        guard Crypto.peerKey(peerId) != nil else { return 0 }
        let mine = list.filter { $0.peer_id == peerId }
        guard !mine.isEmpty, !ip.isEmpty, port > 0 else { return 0 }
        guard let fd = Net.tcpConnect(host: ip, port: port, timeout: 3) else { return 0 }
        guard let conn = LineConn(fd: fd, ip: ip, peerID: peerId) else { return 0 }
        defer { conn.close() }
        Net.setTimeouts(fd, recv: 6, send: 15)
        _ = conn.writeJSON([
            "t": "send", "id": myID, "nick": myNick, "pub": Crypto.myPublic(), "files": [String]()
        ])
        guard let resp = conn.readLine(), resp.contains("\"ok\":true") else { return 0 }
        var sentIds: [String] = []
        for it in mine {
            var ok = true
            if !it.text.isEmpty {
                guard sendMessageFrame(conn, peerId: peerId, text: it.text, id: it.id) else { break }
            }
            for (index, path) in it.files.enumerated() {
                let id = "\(it.id)-\(index)"
                guard sendFileFrame(conn, path: path, id: id) else { ok = false; break }
                let url = URL(fileURLWithPath: path)
                let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
                ok = Storage.appendChat(peerId, items: [[
                    "id": id, "peer_id": peerId, "dir": "out", "type": "file",
                    "name": url.lastPathComponent, "size": size, "ts": Int(nowMs()), "delivery": "delivered"
                ]])
                if !ok || !Storage.updateDelivery(peerId, messageID: id, delivery: "delivered") { return sentIds.count }
            }
            if !ok { break }
            if ok && (it.text.isEmpty || !Storage.hasMessage(peerId,it.id) || Storage.updateDelivery(peerId, messageID: it.id, delivery: "delivered")),
               Storage.removeOutbox(it.id) { sentIds.append(it.id) }
        }
        _ = conn.writeLine("{\"t\":\"bye\"}")
        return sentIds.count
    }
}

func readFrame(_ c: LineConn) -> [String:Any]? {
    guard let line = c.readLine() else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String:Any]
}
