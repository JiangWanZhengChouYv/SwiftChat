import Foundation
import Darwin

struct UdpPeer: Identifiable {
    let id: String
    var nick: String
    var ip: String
    var port: UInt16
    var seen: UInt64
    var rank: UInt64
    var friends: [String]
    var relays: [String]
    var protocolVersion: Int = 0
    var fingerprint: String = ""
    var patternTag: String = ""
}

/// 10 组预设安全端口段（与 Rust 版 config.rs 一致），每组 8 个端口。
let portRanges: [(UInt16, UInt16)] = [
    (51660, 51667), (51880, 51887), (51990, 51997), (52660, 52667), (52880, 52887),
    (52990, 52997), (53660, 53667), (53880, 53887), (54660, 54667), (54880, 54887),
]

func groupPorts(_ group: Int) -> [UInt16]? {
    guard group >= 1, group <= portRanges.count else { return nil }
    let (lo, hi) = portRanges[group - 1]
    return (lo...hi).map { $0 }
}

func portFree(_ port: UInt16) -> Bool {
    // UDP
    let u = socket(AF_INET, SOCK_DGRAM, 0)
    if u < 0 { return false }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = 0
    let okU = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(u, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    } == 0
    close(u)
    if !okU { return false }
    // TCP
    let t = socket(AF_INET, SOCK_STREAM, 0)
    if t < 0 { return false }
    var one: Int32 = 1
    setsockopt(t, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    let okT = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(t, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    } == 0
    close(t)
    return okT
}

func autoPickGroup() -> (Int, [UInt16])? {
    var best: (Int, Int, [UInt16])?
    for (idx, _) in portRanges.enumerated() {
        guard let ports = groupPorts(idx + 1) else { continue }
        let free = ports.filter { portFree($0) }.count
        if free == ports.count { return (idx + 1, ports) }
        if best == nil || free > best!.1 { best = (idx + 1, free, ports) }
    }
    guard let b = best, b.1 > 0 else { return nil }
    return (b.0, b.2)
}

func manualGroup(_ group: Int) -> [UInt16]? {
    guard let ports = groupPorts(group) else { return nil }
    let usable = ports.filter { portFree($0) }
    return usable.isEmpty ? nil : usable
}

/// UDP 广播发现（协议与 Rust 版一致：SWIFTSEND1，HELLO/HERE）。
final class Discovery {
    private let myId: String
    private var myNick: String
    private let udpPort: UInt16
    private let rank: UInt64
    private let intervalMs: UInt64
    private var sock: Int32 = -1
    private var running = false
    private let lock = NSLock()
    private var peerMap: [String: UdpPeer] = [:]
    private var helloReplies: [String: TimeInterval] = [:]

    /// 新设备上线或 relays 声明变化。
    var onPeerOnline: ((String, [String], Bool) -> Void)?
    /// 广播时获取最新好友/中继目标列表。
    var friendsProvider: (() -> [String])?
    var relaysProvider: (() -> [String])?

    init(id: String, nick: String, port: UInt16, intervalMs: UInt64, rank: UInt64) {
        self.myId = id
        self.myNick = nick
        self.udpPort = port
        self.intervalMs = intervalMs
        self.rank = rank
    }

    func updateNick(_ nick: String) {
        lock.lock(); myNick = nick; lock.unlock()
    }

    func currentNick() -> String {
        lock.lock(); defer { lock.unlock() }; return myNick
    }

    func start() -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        Net.setNoSigPipe(fd)
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = udpPort.bigEndian
        addr.sin_addr.s_addr = 0
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 { close(fd); return false }
        sock = fd
        running = true

        // 广播线程
        Thread.detachNewThread { [weak self] in self?.broadcastLoop() }
        // 接收 + 清理线程
        Thread.detachNewThread { [weak self] in self?.receiveLoop() }
        return true
    }

    func stop() {
        running = false
        if sock >= 0 {
            // 不立即 close，避免另一个实例马上复用端口冲突；置 -1 让线程退出
        }
    }

    var isRunning: Bool { running }

    func peersSnapshot() -> [UdpPeer] {
        lock.lock(); defer { lock.unlock() }
        return peerMap.values.sorted { $0.seen > $1.seen }
    }

    func visiblePeersSnapshot() -> [UdpPeer] {
        let tag = Crypto.patternTag()
        let friends = Set(Storage.loadSettings().peers.filter { $0.trusted }.map { $0.id })
        return peersSnapshot().filter {
            friends.contains($0.id) || ($0.protocolVersion == 2 && !tag.isEmpty && $0.patternTag == tag)
        }
    }

    func peer(id: String) -> UdpPeer? {
        lock.lock(); defer { lock.unlock() }
        return peerMap[id]
    }

    private func makePacket(k: Int) -> [String: Any] {
        [
            "m": "SWIFTSEND1",
            "k": k,
            "id": myId,
            "v": 2,
            "fingerprint": Crypto.fingerprint(""),
            "pattern_tag": Crypto.patternTag(),
            "nick": currentNick(),
            "port": Int(udpPort),
            "rank": rank,
            "relays": relaysProvider?() ?? [],
        ]
    }

    private func sendPacket(_ obj: [String: Any], ip: String, port: UInt16) {
        let fd = sock
        if fd < 0 { return }
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            _ = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, base, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func broadcastLoop() {
        var targets: [UInt16] = portRanges.map { $0.0 }
        if !targets.contains(udpPort) { targets.append(udpPort) }
        while running {
            let pkt = makePacket(k: 1)
            let bcasts = Net.localBroadcasts()
            for t in targets {
                for b in bcasts {
                    sendPacket(pkt, ip: b, port: t)
                }
            }
            for b in ["192.168.0.255", "192.168.1.255", "192.168.6.255", "192.168.8.255", "192.168.9.255"] {
                sendPacket(pkt, ip: b, port: udpPort)
            }
            usleep(UInt32(intervalMs * 1000))
        }
    }

    private func receiveLoop() {
        var lastClean: TimeInterval = Date().timeIntervalSince1970
        var buf = [UInt8](repeating: 0, count: 4096)
        while running {
            let fd = sock
            if fd < 0 { break }
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buf, buf.count, 0, $0, &fromLen)
                }
            }
            if n > 0 {
                handlePacket(Data(buf[0..<n]), from: from)
            } else if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                usleep(50_000)
            }
            let now = Date().timeIntervalSince1970
            if now - lastClean >= 2.0 {
                lastClean = now
                lock.lock()
                let t = nowMs()
                peerMap = peerMap.filter { t - $0.value.seen < 8000 }
                lock.unlock()
            }
        }
    }

    private func handlePacket(_ data: Data, from: sockaddr_in) {
        guard let pkt = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        guard (pkt["m"] as? String) == "SWIFTSEND1" else { return }
        let pid = pkt["id"] as? String ?? ""
        if pid.isEmpty || pid == myId { return }
        var ipChars = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var sinAddr = from.sin_addr
        inet_ntop(AF_INET, &sinAddr, &ipChars, socklen_t(INET_ADDRSTRLEN))
        let ip = String(cString: ipChars)
        if ip.isEmpty || ip == "0.0.0.0" { return }
        if ip.hasPrefix("169.254.") { return }
        guard let port = UInt16(exactly: pkt["port"] as? Int ?? 0), port != 0 else { return }
        let nick = pkt["nick"] as? String ?? "未知设备"
        let rank = (pkt["rank"] as? NSNumber)?.uint64Value ?? 0
        let k = pkt["k"] as? Int ?? 0
        let friends = pkt["friends"] as? [String] ?? []
        let relays = pkt["relays"] as? [String] ?? []

        let version = pkt["v"] as? Int ?? 0
        let fingerprint = pkt["fingerprint"] as? String ?? ""
        let tag = Crypto.patternTag()
        let advertisedTag = pkt["pattern_tag"] as? String ?? ""
        let visible = Crypto.known(pid) || (version == 2 && !tag.isEmpty && advertisedTag == tag)
        let relayForMe = version == 2 && relays.contains(myId)
        let priorStatus = Crypto.status(pid)
        Crypto.observe(pid, fingerprint: version == 2 ? fingerprint : "")
        let becameVerified = priorStatus != "verified" && Crypto.status(pid) == "verified"

        let (isNew, relaysChanged, nickChanged): (Bool, Bool, Bool) = {
            lock.lock(); defer { lock.unlock() }
            let prev = peerMap[pid]
            let isNew = prev == nil
            let changed = prev?.relays != relays
            let nickChanged = prev?.nick != nick
            // 同机多实例会同时从局域网地址和 127.0.0.1 发 HELLO：
            // 已知道路局域网地址时，忽略回环来源的覆盖，避免 IP 来回跳
            var stableIP = ip
            if let prev, ip == "127.0.0.1", !prev.ip.isEmpty, prev.ip != "127.0.0.1" {
                stableIP = prev.ip
            }
            peerMap[pid] = UdpPeer(id: pid, nick: nick, ip: stableIP, port: port, seen: nowMs(),
                                   rank: rank, friends: friends, relays: relays,
                                   protocolVersion: version, fingerprint: fingerprint, patternTag: advertisedTag)
            return (isNew, changed, nickChanged)
        }()

        // 广播只触发刷新，通过已验证的加密连接取得昵称。
        if (isNew || nickChanged || becameVerified) && Crypto.status(pid) == "verified" {
            DispatchQueue.global(qos: .utility).async {
                guard let fd = Net.tcpConnect(host: ip, port: port, timeout: 3),
                      let conn = LineConn(fd: fd, ip: ip, peerID: pid, mode: "probe") else { return }
                defer { conn.close() }
                Net.setTimeouts(fd, recv: 3, send: 3)
                if let frame = readFrame(conn), let name = frame["nick"] as? String {
                    ChatCore.shared.rememberPeerNick(pid, name, authenticated: true)
                }
            }
        } else if visible && (isNew || nickChanged) && !Crypto.known(pid) {
            ChatCore.shared.rememberPeerNick(pid, nick)
        }
        if (visible || relayForMe) && (isNew || relaysChanged || becameVerified) {
            onPeerOnline?(pid, relays, isNew || becameVerified)
        }

        // 收到 HELLO 回一个 HERE（限频 500ms）
        if k == 1 {
            let now = Date().timeIntervalSince1970
            helloReplies = helloReplies.filter { now - $0.value < 0.5 }
            let endpoint = "\(ip):\(port)"
            if helloReplies[endpoint] == nil {
                helloReplies[endpoint] = now
                sendPacket(makePacket(k: 2), ip: ip, port: port)
            }
        }
    }
}
