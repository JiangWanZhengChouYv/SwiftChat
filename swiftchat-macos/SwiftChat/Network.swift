import Foundation
import Darwin
import CryptoKit

/// 基于 BSD socket 的同步网络封装，协议结构与 Rust 版一致（按行 JSON 帧）。
enum Net {
    static func setNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setTimeouts(_ fd: Int32, recv: Int32? = nil, send: Int32? = nil) {
        if let recv {
            var tv = timeval(tv_sec: Int(recv), tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        if let send {
            var tv = timeval(tv_sec: Int(send), tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    /// 非阻塞 connect + poll 超时，成功后恢复阻塞模式并开启 TCP_NODELAY。
    static func tcpConnect(host: String, port: UInt16, timeout: TimeInterval = 3) -> Int32? {
        if host.isEmpty || port == 0 { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        setNoSigPipe(fd)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            if errno != EINPROGRESS { close(fd); return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = poll(&pfd, 1, Int32(max(0.1, timeout) * 1000))
            if pr <= 0 { close(fd); return nil }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { close(fd); return nil }
        }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        var nodelay: Int32 = 1
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    /// 子网广播地址列表（等价于 Rust 的 getifaddrs + 广播地址），外加 127.0.0.1。
    static func localBroadcasts() -> [String] {
        var out = ["127.0.0.1"]
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return out }
        defer { freeifaddrs(ifap) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            let ifa = p.pointee
            if let addrPtr = ifa.ifa_addr, let maskPtr = ifa.ifa_netmask,
               addrPtr.pointee.sa_family == sa_family_t(AF_INET) {
                let sa = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let mask = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let ip = UInt32(bigEndian: sa.sin_addr.s_addr)
                let m = UInt32(bigEndian: mask.sin_addr.s_addr)
                let octets = [UInt8((ip >> 24) & 0xff), UInt8((ip >> 16) & 0xff), UInt8((ip >> 8) & 0xff), UInt8(ip & 0xff)]
                if !(octets[0] == 169 && octets[1] == 254) {
                    let bcast = ip | ~m
                    let bo = [UInt8((bcast >> 24) & 0xff), UInt8((bcast >> 16) & 0xff), UInt8((bcast >> 8) & 0xff), UInt8(bcast & 0xff)]
                    let s = "\(bo[0]).\(bo[1]).\(bo[2]).\(bo[3])"
                    if !out.contains(s) && s != "255.255.255.255" { out.append(s) }
                }
            }
            cur = ifa.ifa_next
        }
        return out
    }

    /// 本机局域网 IPv4：遍历网卡取真实 LAN 地址，跳过回环、点对点隧道（VPN/代理 utun）和 169.254 链路本地地址。
    /// 不能用 UDP connect 探测出口：开了代理 TUN 时会被路由到隧道拿到 198.18.x.x 假地址。
    static func localIPv4() -> String {
        var best: (pri: Int, ip: String)?
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0, let first = ifap {
            defer { freeifaddrs(ifap) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let p = cur {
                let ifa = p.pointee
                cur = ifa.ifa_next
                guard let addrPtr = ifa.ifa_addr, addrPtr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
                let flags = Int32(ifa.ifa_flags)
                if flags & IFF_UP == 0 || flags & IFF_LOOPBACK != 0 || flags & IFF_POINTOPOINT != 0 { continue }
                let name = String(cString: ifa.ifa_name)
                if name.hasPrefix("utun") || name.hasPrefix("ppp") || name.hasPrefix("ipsec") ||
                   name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("gif") ||
                   name.hasPrefix("stf") || name.hasPrefix("anpi") {
                    continue
                }
                let sa = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var sinAddr = sa.sin_addr
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &sinAddr, &buf, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: buf)
                if ip.isEmpty || ip == "0.0.0.0" || ip.hasPrefix("169.254.") || ip.hasPrefix("127.") { continue }
                // 代理 TUN 常用 198.18.0.0/15 假地址段
                if ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") { continue }
                let pri = name == "en0" ? 0 : (name.hasPrefix("en") ? 1 : 2)
                if best == nil || pri < best!.pri { best = (pri, ip) }
            }
        }
        if let b = best { return b.ip }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return "127.0.0.1" }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(80).bigEndian
        inet_pton(AF_INET, "8.8.8.8", &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 {
            var local = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let r = withUnsafeMutablePointer(to: &local) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &len)
                }
            }
            if r == 0 {
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &local.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
                let s = String(cString: buf)
                if !s.isEmpty && s != "0.0.0.0" && !s.hasPrefix("198.18.") && !s.hasPrefix("198.19.") { return s }
            }
        }
        return "127.0.0.1"
    }
}

/// SC2 TCP 通道。业务层读取解密后的 JSON 行和文件字节。
final class LineConn {
    // Use this connection’s actual interface on multi-homed hosts.
    var sameDomain: Bool {
        var local = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &local) { addr in
            addr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        var remote = in_addr()
        guard rc == 0, inet_pton(AF_INET, ip, &remote) == 1 else { return false }
        return UInt32(bigEndian: local.sin_addr.s_addr) >> 8 == UInt32(bigEndian: remote.s_addr) >> 8
    }

    private(set) var fd: Int32
    let ip: String
    private(set) var peerID = ""
    private(set) var peerKey = ""
    private(set) var mode = ""
    private(set) var code = ""
    private var txKey: SymmetricKey?
    private var rxKey: SymmetricKey?
    private var txCounter: UInt64 = 0
    private var rxCounter: UInt64 = 0
    private var buf = Data()

    init?(fd: Int32, ip: String = "", peerID expectedID: String? = nil, mode: String = "chat") {
        self.fd = fd
        self.ip = ip
        Net.setNoSigPipe(fd)
        Net.setTimeouts(fd, recv: 6, send: 6)
        guard (try? handshake(expectedID: expectedID, requestedMode: mode)) == true else {
            close()
            return nil
        }
        Net.setTimeouts(fd, recv: self.mode == "pair" ? 75 : 6)
    }

    deinit { close() }

    private func handshake(expectedID: String?, requestedMode: String) throws -> Bool {
        let keys = Crypto.loadKeys()
        let id = Storage.loadSettings().device_id
        let pattern = Crypto.patternTag()
        guard let secret = Data(base64Encoded: keys.secret) else { return false }
        let local = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret)
        guard local.publicKey.rawRepresentation.base64EncodedString() == keys.publicKey else { return false }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let hello = try JSONSerialization.data(withJSONObject: [
            "v": 2, "id": id, "pk": keys.publicKey,
            "ep": ephemeral.publicKey.rawRepresentation.base64EncodedString(), "pattern": pattern, "account_id": keys.account_id ?? ""
        ])

        let client = expectedID != nil
        let clientHello: Data
        let serverHello: Data
        if client {
            mode = requestedMode
            let commitment = Data("SC2:\(mode):".utf8) + Data(SHA256.hash(data: hello))
            guard put(commitment), let reply = get(max: 2048), put(hello) else { return false }
            clientHello = hello
            serverHello = reply
        } else {
            guard let commitment = get(max: 64), commitment.count >= 38,
                  commitment.starts(with: Data("SC2:".utf8)),
                  commitment[commitment.count - 33] == 58,
                  let requestMode = String(data: commitment.dropFirst(4).dropLast(33), encoding: .utf8),
                  put(hello), let request = get(max: 2048),
                  Data(SHA256.hash(data: request)) == Data(commitment.suffix(32)) else { return false }
            mode = requestMode
            clientHello = request
            serverHello = hello
        }

        guard let remote = try JSONSerialization.jsonObject(with: client ? serverHello : clientHello) as? [String: Any],
              remote["v"] as? Int == 2,
              let pid = remote["id"] as? String, !pid.isEmpty, pid != id,
              expectedID == nil || expectedID == pid,
              let pk = remote["pk"] as? String, pk != keys.publicKey, let publicBytes = Data(base64Encoded: pk),
              let ep = remote["ep"] as? String, let ephemeralBytes = Data(base64Encoded: ep) else { return false }
        switch mode {
        case "pair":
            guard Crypto.known(pid) || (!pattern.isEmpty && remote["pattern"] as? String == pattern) else { return false }
        case "fetch":
            guard !Crypto.known(pid) || Crypto.peerKey(pid) == pk else { return false }
        case "chat", "probe":
            guard Crypto.peerKey(pid) == pk else { return false }
        default:
            return false
        }

        let remoteKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicBytes)
        let remoteEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralBytes)
        let ee = try ephemeral.sharedSecretFromKeyAgreement(with: remoteEphemeral)
        let ss = try local.sharedSecretFromKeyAgreement(with: remoteKey)
        let es = try ephemeral.sharedSecretFromKeyAgreement(with: remoteKey)
        let se = try local.sharedSecretFromKeyAgreement(with: remoteEphemeral)
        var material = Data()
        for shared in [ee, ss, client ? es : se, client ? se : es] {
            let bytes = shared.withUnsafeBytes { Data($0) }
            guard bytes.contains(where: { $0 != 0 }) else { return false }
            material.append(bytes)
        }
        let salt = SHA256.hash(data: Data("SC2:\(mode):".utf8) + clientHello + serverHello)
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: material),
            salt: Data(salt), info: Data("SwiftChat-v2".utf8), outputByteCount: 68)
        let bytes = derived.withUnsafeBytes { Data($0) }
        let clientKey = SymmetricKey(data: bytes.prefix(32))
        let serverKey = SymmetricKey(data: bytes[32..<64])
        txKey = client ? clientKey : serverKey
        rxKey = client ? serverKey : clientKey
        let ack = Data("SC2".utf8)
        guard write(ack), readExact(ack.count) == ack else { return false }
        peerID = pid
        peerKey = pk
        let number = bytes.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        code = String(format: "%06u", number % 1_000_000)
        return true
    }

    private func put(_ payload: Data) -> Bool {
        var length = UInt32(payload.count).bigEndian
        return rawWrite(withUnsafeBytes(of: &length) { Data($0) } + payload)
    }

    private func get(max: Int) -> Data? {
        guard let size = rawRead(4) else { return nil }
        let length = size.reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= max else { return nil }
        return rawRead(length)
    }

    private func rawWrite(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base + sent, data.count - sent)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                sent += n
            }
            return true
        }
    }

    private func rawRead(_ count: Int) -> Data? {
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let base = raw.baseAddress else { return count == 0 }
            var offset = 0
            while offset < count {
                let n = Darwin.read(fd, base + offset, count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        return ok ? data : nil
    }

    private func nonce(_ counter: UInt64) throws -> AES.GCM.Nonce {
        var value = counter.bigEndian
        return try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + withUnsafeBytes(of: &value) { Data($0) })
    }

    func write(_ data: Data) -> Bool {
        guard let txKey else { return false }
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = offset + min(65536, data.endIndex - offset)
            guard txCounter < UInt64.max,
                  let box = try? AES.GCM.seal(data[offset..<end], using: txKey, nonce: nonce(txCounter + 1)),
                  put(box.ciphertext + box.tag) else {
                close()
                return false
            }
            txCounter += 1
            offset = end
        }
        return true
    }

    private func readRecord() -> Data? {
        guard let rxKey, rxCounter < UInt64.max, let payload = get(max: 65552), payload.count > 16,
              let box = try? AES.GCM.SealedBox(nonce: nonce(rxCounter + 1),
                  ciphertext: payload.dropLast(16), tag: payload.suffix(16)),
              let plaintext = try? AES.GCM.open(box, using: rxKey) else {
            close()
            return nil
        }
        rxCounter += 1
        return plaintext
    }

    func writeLine(_ s: String) -> Bool {
        write(Data((s + "\n").utf8))
    }

    func writeJSON(_ obj: Any) -> Bool {
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        return write(d + Data([10]))
    }

    func readLine() -> String? {
        var scanned = 0
        while buf.count <= 8 * 1024 * 1024 {
            let start = buf.startIndex + scanned
            if let newline = buf[start...].firstIndex(of: 10) {
                let line = String(data: buf[..<newline], encoding: .utf8)
                buf.removeFirst(newline - buf.startIndex + 1)
                return line
            }
            scanned = buf.count
            guard let chunk = readRecord() else { return nil }
            buf.append(chunk)
        }
        close()
        return nil
    }

    func readExact(_ count: Int) -> Data? {
        guard count >= 0 else { return nil }
        var result = Data()
        while result.count < count {
            if buf.isEmpty {
                guard let chunk = readRecord() else { return nil }
                buf = chunk
            }
            let take = min(buf.count, count - result.count)
            result.append(buf.prefix(take))
            buf.removeFirst(take)
        }
        return result
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }
}
