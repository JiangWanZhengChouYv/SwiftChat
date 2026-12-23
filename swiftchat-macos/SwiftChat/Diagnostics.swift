import AppKit
import Darwin

struct DiagnosticItem: Identifiable, Sendable {
    let name, status, detail, suggestion: String
    var id: String { name }
    init(_ name: String, _ status: String, _ detail: String, _ suggestion: String = "") {
        self.name = name
        self.status = status
        self.detail = detail
        self.suggestion = suggestion
    }
}

enum Diagnostics {
    private static func valid(_ port: UInt16) -> Bool {
        portRanges.contains { ($0.0...$0.1).contains(port) }
    }

    private static func allowed(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let n = UInt32(bigEndian: addr.s_addr)
        return n == 0x7f000001 || n >> 24 == 10 || n >> 20 == 0xac1 || n >> 16 == 0xc0a8
    }

    private static func probe(_ name: String, _ ip: String, _ port: UInt16, _ hint: String,
                              authenticate: String? = nil) -> (DiagnosticItem, DiagnosticItem?) {
        guard valid(port), allowed(ip) else {
            return (.init(name, "unchecked", "地址或端口不在诊断范围内", hint), nil)
        }
        let start = ProcessInfo.processInfo.systemUptime
        guard let fd = Net.tcpConnect(host: ip, port: port, timeout: 1.5) else {
            if ProcessInfo.processInfo.systemUptime - start >= 1.5 {
                return (.init(name, "timeout", "连接超时，原因未确定", hint), nil)
            }
            return (.init(name, "error", "TCP 连接未建立", hint), nil)
        }
        let tcp = DiagnosticItem(name, "ok", "TCP \(port) 连接成功")
        guard let id = authenticate, let key = Crypto.peerKey(id) else {
            Darwin.close(fd)
            return (tcp, nil)
        }
        Net.setTimeouts(fd, recv: 3, send: 3)
        let conn: LineConn? = LineConn(fd: fd, ip: ip, peerID: id, mode: "probe")
        defer { conn?.close() }
        if conn?.peerKey == key {
            return (tcp, .init("加密握手", "ok", "好友身份认证成功"))
        }
        return (tcp, .init("加密握手", "error", "认证握手未完成", "请双方检查版本、域和身份验证状态"))
    }

    @MainActor static func run(peerId: String? = nil) async -> [DiagnosticItem] {
        let core = ChatCore.shared
        let port = core.myPort
        let now = nowMs()
        let peers = (core.discovery?.visiblePeersSnapshot() ?? []).filter { $0.seen <= now && now - $0.seen <= 10000 }
        let peer = peers.first { $0.id == peerId }
        return await Task.detached(priority: .utility) {
            var rows = [DiagnosticItem]()
            let localAddress = Net.localIPv4()
            rows.append(!localAddress.isEmpty && !localAddress.hasPrefix("127.") && localAddress != "0.0.0.0"
                ? .init("本机网络", "ok", localAddress)
                : .init("本机网络", "unchecked", "未检测到局域网 IPv4", "请检查 Wi-Fi 或网线"))
            rows.append(peers.isEmpty
                ? .init("UDP 发现", "unchecked", "近 10 秒未发现设备", "请检查本地网络权限、新好友图案和无线隔离")
                : .init("UDP 发现", "ok", "近 10 秒发现 \(peers.count) 台设备"))
            rows.append(probe("TCP 接收", "127.0.0.1", port, "请重启闪聊并检查端口占用").0)
            let state = peerId.map { Crypto.status($0) }
            var version = DiagnosticItem("协议兼容", "unchecked", "尚无兼容性证据", "请双方检查版本")
            var auth = DiagnosticItem("加密握手", "unchecked", "未执行认证握手", "请双方完成身份核验并确认 TCP 可达")
            if let peer {
                let result = probe("设备连接", peer.ip, peer.port, "请对方检查接收服务、防火墙和局域网权限",
                                   authenticate: state == "verified" ? peer.id : nil)
                rows.append(result.0)
                if let handshake = result.1 {
                    auth = handshake
                    if auth.status == "ok" { version = .init("协议兼容", "ok", "双方协议兼容") }
                }
            } else {
                rows.append(.init("设备连接", "unchecked", "未选择设备或设备离线", "请选择最近发现的在线设备"))
            }
            if state == "legacy" { version = .init("协议兼容", "error", "对方协议过旧", "请对方升级闪聊") }
            if state == "changed" { auth = .init("加密握手", "error", "设备指纹变化，通信已暂停", "请双方重新核对六位数字") }
            rows += [version, auth, .init("修复范围", "unchecked", "打开系统设置中的本地网络权限，不自动修改设置",
                "允许闪聊访问本地网络，并在网络 → 防火墙 → 选项中允许闪聊接收入站连接，返回后复测")]
            return rows
        }.value
    }

    @MainActor static func repair(peerId: String? = nil, authorized: Bool) async -> [DiagnosticItem] {
        guard authorized else { return [.init("修复", "unchecked", "未授权，未执行修复")] }
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!
        let opened = NSWorkspace.shared.open(url)
        let rows = await run(peerId: peerId)
        return [.init("修复", opened ? "unchecked" : "error", opened ? "已请求打开系统设置" : "请手动打开系统设置",
                      "请检查隐私与安全性 → 本地网络，调整后返回复测")] + rows
    }
}
