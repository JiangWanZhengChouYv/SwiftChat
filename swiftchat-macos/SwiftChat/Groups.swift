import Foundation
import Darwin

extension ChatCore {

    // MARK: - 群数据

    private func groupsPath() -> URL { Storage.file("groups.json") }

    func loadGroups() -> [ChatGroup] {
        guard let d = try? Data(contentsOf: groupsPath()) else { return [] }
        return (try? JSONDecoder().decode([ChatGroup].self, from: d)) ?? []
    }

    func saveGroups(_ groups: [ChatGroup]) {
        Storage.writePretty(groupsPath(), groups)
    }

    func upsertGroup(_ g: ChatGroup) {
        var all = loadGroups()
        if let i = all.firstIndex(where: { $0.id == g.id }) {
            all[i] = g
        } else {
            all.append(g)
        }
        saveGroups(all)
    }

    func groupDict(_ g: ChatGroup) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(g),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    func memberDict(_ m: GroupMember) -> [String: Any] {
        [
            "id": m.id, "nick": m.nick, "ip": m.ip, "port": Int(m.port),
            "role": m.role, "last_seen": Int(m.last_seen),
        ]
    }

    /// 创建群聊：返回新群。
    func createGroup(name: String, restrictDm: Bool = false) -> ChatGroup? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return nil }
        var g = ChatGroup()
        g.id = "grp-\(randomHex(8))"
        g.name = n
        g.owner_id = myID
        g.owner_nick = myNick
        g.members = [GroupMember(id: myID, nick: myNick, ip: Net.localIPv4(), port: myPort,
                                 role: "owner", last_seen: nowMs())]
        g.visibility = "invite"
        g.restrict_dm = restrictDm
        g.key = randomData(32).base64EncodedString()
        g.created_at = nowMs()
        upsertGroup(g)
        return g
    }

    /// 群主移出成员；返回是否成功。
    @discardableResult
    func removeGroupMember(groupId: String, memberId: String) -> Bool {
        guard var g = loadGroups().first(where: { $0.id == groupId }) else { return false }
        guard g.owner_id == myID, memberId != g.owner_id else { return false }
        let before = g.members.count
        g.members.removeAll { $0.id == memberId }
        guard g.members.count != before else { return false }
        upsertGroup(g)
        broadcastMembers(groupId: groupId)
        return true
    }

    /// 解散 / 退出群聊：移除本地群记录与聊天记录。
    func dissolveGroup(groupId: String) {
        var all = loadGroups()
        all.removeAll { $0.id == groupId }
        saveGroups(all)
        Storage.deleteChat(groupId)
    }

    // MARK: - 成员表合并

    func mergeMembers(gid: String, arr: [[String: Any]]) {
        guard var grp = loadGroups().first(where: { $0.id == gid }) else { return }
        var changed = false
        for v in arr {
            let id = asStr(v, "id")
            if id.isEmpty { continue }
            let ip = asStr(v, "ip")
            let port = asU16(v, "port")
            let nick = asStr(v, "nick")
            if let i = grp.members.firstIndex(where: { $0.id == id }) {
                if !ip.isEmpty, port > 0, (grp.members[i].ip != ip || grp.members[i].port != port) {
                    grp.members[i].ip = ip
                    grp.members[i].port = port
                    changed = true
                }
                if !nick.isEmpty, grp.members[i].nick != nick {
                    grp.members[i].nick = nick
                    changed = true
                }
            } else {
                grp.members.append(GroupMember(id: id, nick: nick, ip: ip, port: port,
                                               role: "member", last_seen: nowMs()))
                changed = true
            }
        }
        if changed { upsertGroup(grp) }
    }

    // MARK: - 群消息发送 / 转发

    func forwardGroupMsg(peerID: String, ip: String, port: UInt16, gid: String, msgId: String,
                                 fromId: String, fromNick: String, text: String, ts: UInt64,
                                 members: [GroupMember]) {
        guard let fd = Net.tcpConnect(host: ip, port: port, timeout: 3) else { return }
        guard let conn = LineConn(fd: fd, ip: ip, peerID: peerID) else { return }
        defer { conn.close() }
        Net.setTimeouts(fd, recv: 5, send: 10)
        _ = conn.writeJSON([
            "t": "send", "id": myID, "nick": myNick, "pub": Crypto.myPublic(), "files": [String]()
        ])
        _ = conn.readLine()
        let memberArr = members.map { memberDict($0) }
        let key = loadGroups().first(where: { $0.id == gid })?.key ?? ""
        let frame: [String: Any]
        if !key.isEmpty, let (c, n) = Crypto.encryptWithKey(key, text) {
            frame = [
                "t": "group_msg", "group_id": gid, "msg_id": msgId,
                "from_id": fromId, "from_nick": fromNick, "enc": true,
                "cipher": c, "nonce": n, "ts": Int(ts), "members": memberArr,
            ]
        } else { return }
        _ = conn.writeJSON(frame)
        _ = conn.writeLine("{\"t\":\"bye\"}")
    }

    func sendGroupMsg(groupId: String, text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return }
        guard let grp = loadGroups().first(where: { $0.id == groupId }) else { return }
        let ts = nowMs()
        let msgId = "m\(ts)-\(randomHex(16))"
        _ = markSeen(msgId)
        guard !grp.key.isEmpty, Storage.appendChat(groupId, items: [[
            "id": uniqueID(), "peer_id": groupId, "dir": "out", "type": "msg",
            "text": t, "ts": Int(ts), "from_id": myID, "from_nick": myNick, "msg_id": msgId
        ]]) else { return }
        let myId = myID
        let myNick = myNick
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            for m in grp.members where m.id != myId {
                let (ip, port) = self.freshAddr(id: m.id, fallbackIP: m.ip, fallbackPort: m.port)
                if ip.isEmpty || port == 0 { continue }
                self.forwardGroupMsg(peerID: m.id, ip: ip, port: port, gid: groupId, msgId: msgId,
                                     fromId: myId, fromNick: myNick, text: t, ts: ts,
                                     members: grp.members)
            }
        }
    }

    // MARK: - 邀请与成员同步

    /// 邀请在线设备入群（阻塞直到对方答复）。
    func inviteToGroup(groupId: String, peer: UdpPeer) -> Bool {
        guard let grp = loadGroups().first(where: { $0.id == groupId }),
              grp.owner_id == myID else { return false }
        guard let fd = Net.tcpConnect(host: peer.ip, port: peer.port, timeout: 5) else { return false }
        guard let conn = LineConn(fd: fd, ip: peer.ip, peerID: peer.id) else { return false }
        defer { conn.close() }
        Net.setTimeouts(fd, recv: 70, send: 10)
        _ = conn.writeJSON([
            "t": "group_invite", "id": myID, "nick": myNick, "group": groupDict(grp)
        ])
        guard let resp = conn.readLine(), resp.contains("\"ok\":true") else { return false }
        addGroupMember(groupId: groupId, member: GroupMember(
            id: peer.id, nick: peer.nick, ip: peer.ip, port: peer.port,
            role: "member", last_seen: nowMs()))
        broadcastMembers(groupId: groupId)
        return true
    }

    func addGroupMember(groupId: String, member: GroupMember) {
        guard var g = loadGroups().first(where: { $0.id == groupId }) else { return }
        if !g.members.contains(where: { $0.id == member.id }) {
            g.members.append(member)
            upsertGroup(g)
        }
    }

    func broadcastMembers(groupId: String) {
        guard let grp = loadGroups().first(where: { $0.id == groupId }) else { return }
        for m in grp.members where m.id != myID {
            let (ip, port) = freshAddr(id: m.id, fallbackIP: m.ip, fallbackPort: m.port)
            if ip.isEmpty || port == 0 { continue }
            guard let fd = Net.tcpConnect(host: ip, port: port, timeout: 3) else { continue }
            guard let conn = LineConn(fd: fd, ip: ip, peerID: m.id) else { continue }
            defer { conn.close() }
            Net.setTimeouts(fd, recv: 4, send: 10)
            _ = conn.writeJSON([
                "t": "send", "id": myID, "nick": myNick, "pub": Crypto.myPublic(), "files": [String]()
            ])
            _ = conn.readLine()
            let frame: [String: Any] = [
                "t": "group_members", "group_id": groupId,
                "members": grp.members.map { memberDict($0) }, "key": grp.key,
            ]
            _ = conn.writeJSON(frame)
            _ = conn.writeLine("{\"t\":\"bye\"}")
        }
    }

    // MARK: - 群历史同步

    func syncGroup(groupId: String) -> Int {
        guard let grp = loadGroups().first(where: { $0.id == groupId }) else { return 0 }
        var total = 0
        for m in grp.members where m.id != myID {
            let (ip, port) = freshAddr(id: m.id, fallbackIP: m.ip, fallbackPort: m.port)
            if ip.isEmpty || port == 0 { continue }
            total += pullGroupFrom(member: m.id, ip: ip, port: port, gid: groupId)
        }
        return total
    }

    func syncSharedGroups(with peer: UdpPeer) {
        for group in loadGroups() where group.members.contains(where: { $0.id == peer.id }) {
            _ = pullGroupFrom(member: peer.id, ip: peer.ip, port: peer.port, gid: group.id)
        }
    }

    private func pullGroupFrom(member: String, ip: String, port: UInt16, gid: String) -> Int {
        guard let fd = Net.tcpConnect(host: ip, port: port, timeout: 3) else { return 0 }
        guard let conn = LineConn(fd: fd, ip: ip, peerID: member) else { return 0 }
        defer { conn.close() }
        Net.setTimeouts(fd, recv: 8, send: 10)
        _ = conn.writeJSON(["t": "send", "id": myID, "nick": myNick, "files": [String]()])
        _ = conn.readLine()
        guard let group = loadGroups().first(where: { $0.id == gid }) else { return 0 }
        let key = group.key
        func hex(_ s:String) -> String { s.utf8.map { String(format:"%02x",$0) }.joined() }
        let path = Storage.file("cursor-\(hex(gid))-\(hex(member))")
        var after = Int64((try? String(contentsOf:path,encoding:.utf8)) ?? "") ?? 0
        guard conn.writeJSON(["t":"group_sync","group_id":gid,"after":after]) else { return 0 }
        var count = 0
        while let offer = readFrame(conn), let ids = offer["ids"] as? [String] {
            let end = Int64(clamping: asU64(offer,"end"))
            guard end > after, ids.count <= 128 else { break }
            var want = Set(ids.filter { !$0.isEmpty && !Storage.hasMessage(gid,$0) })
            guard conn.writeJSON(["want":Array(want)]) else { break }
            var batch = [[String:Any]]()
            while !want.isEmpty {
                guard let v = readFrame(conn), asBool(v,"enc"), asStr(v,"group_id") == gid,
                      let mid = want.remove(asStr(v,"msg_id")),
                      let text = Crypto.decryptWithKey(key,asStr(v,"cipher"),asStr(v,"nonce")) else { return count }
                batch.append(["id":mid,"msg_id":mid,"peer_id":gid,"type":"msg",
                    "dir":asStr(v,"from_id") == myID ? "out":"in","text":text,"ts":asU64(v,"ts"),
                    "from_id":asStr(v,"from_id"),"from_nick":asStr(v,"from_nick")])
            }
            if !batch.isEmpty {
                guard let added = Storage.appendNewGroupMessages(gid, batch) else { break }
                count += added.count
                let received = added.filter { asStr($0, "dir") == "in" }
                for row in received { pushInbox(gid, asStr(row, "text"), asU64(row, "ts")) }
                if let last = received.last {
                    let text = asStr(last, "text")
                    let number = received.count
                    DispatchQueue.main.async { [weak self] in
                        self?.onGroupCatchUp?(gid, group.name, text, number)
                    }
                }
            }
            after = end
            try? String(end).write(to:path,atomically:true,encoding:.utf8)
        }
        return count
    }
}
