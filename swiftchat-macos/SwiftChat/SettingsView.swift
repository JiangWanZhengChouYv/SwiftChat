import SwiftUI
import AppKit
import UserNotifications

enum SettingsCategory: String, CaseIterable {
    case general = "通用"
    case notifications = "消息通知"
    case history = "聊天记录"
    case storage = "存储管理"
    case network = "网络与诊断"
    case relay = "离线中继"
    case about = "关于闪聊"

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .notifications: "bell"
        case .history: "clock.arrow.circlepath"
        case .storage: "internaldrive"
        case .network: "network"
        case .relay: "arrow.triangle.branch"
        case .about: "info.circle"
        }
    }
}

struct SettingsSidebar: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("设置")
                    .font(.system(size: 19, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 12)

            ScrollView {
                VStack(spacing: 4) {
                    HStack(spacing: 12) {
                        AvatarView(name: app.myNick.isEmpty ? "我" : app.myNick, size: 42)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.myNick).font(.headline).lineLimit(1)
                            Text("局域网 P2P · 端到端加密").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(10)
                    Divider().padding(.vertical, 6)
                    ForEach(SettingsCategory.allCases, id: \.self) { item in
                        let selected = app.settingsCategory == item
                        Button {
                            app.settingsCategory = item
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.symbol).frame(width: 22)
                                Text(item.rawValue)
                                Spacer()
                            }
                            .font(.system(size: 14, weight: selected ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .frame(height: 40)
                            .foregroundStyle(selected ? Color.wxAccent : Color.primary)
                            .background(selected ? Color.wxAccent.opacity(0.14) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 11))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
        }
    }
}

struct SettingsDetailView: View {
    @EnvironmentObject private var updates: ReleaseCheck
    @Environment(\.openWindow) private var openAboutWindow
    @EnvironmentObject var app: AppModel
    @State private var initialized = false
    @State private var nick = ""
    @State private var portGroup = 0
    @State private var saveDir = ""

    private var dirty: Bool {
        nick != app.myNick || saveDir != app.saveDir
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(app.settingsCategory.rawValue)
                    .font(.system(size: 22, weight: .semibold))
                    .padding(.top, 8)

                switch app.settingsCategory {
                case .general: generalSettings
                case .notifications: notificationSettings
                case .history: HistoryPreferences()
                case .storage: storageSettings
                case .network:
                    networkSettings
                    NetworkChecks()
                case .relay: relaySettings
                case .about: aboutSettings
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(app.settingsCategory)
        .onAppear { if !initialized { syncFromApp(); initialized = true } }
        .onChange(of: app.myNick) { _, value in nick = value }
        .onChange(of: app.portGroup) { _, value in portGroup = value }
        .onChange(of: app.saveDir) { _, value in saveDir = value }
    }

    @ViewBuilder private var generalSettings: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("个人资料与文件")
                    .font(.system(size: 14, weight: .semibold))
                HStack(spacing: 10) {
                    Text("昵称")
                        .font(.system(size: 13))
                        .frame(width: 60, alignment: .leading)
                    TextField("昵称", text: $nick)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10))
                }
                HStack(spacing: 10) {
                    Text("接收目录")
                        .font(.system(size: 13))
                        .frame(width: 60, alignment: .leading)
                    TextField("留空使用下载目录", text: $saveDir)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10))
                    Button("打开") { app.openSaveDir() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
                HStack(spacing: 10) {
                    Text("保存后立即生效")
                        .font(.system(size: 11))
                        .foregroundColor(.wxSub)
                    Spacer()
                    Button("保存设置") {
                        app.saveSettings(nick: nick, portGroup: app.portGroup, saveDir: saveDir)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.wxAccent)
                    .disabled(nick.trimmingCharacters(in: .whitespaces).isEmpty || !dirty)
                }
            }
        }

    }

    @ViewBuilder private var notificationSettings: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("通知权限")
                    .font(.system(size: 14, weight: .semibold))
                Text(notifyStatusText)
                    .font(.system(size: 12))
                    .foregroundColor(app.notifyStatus == .authorized ? .wxAccent : .wxSub)
                HStack(spacing: 10) {
                    Button("发送测试通知") { app.testNotification() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    if app.notifyStatus != .authorized {
                        Button("打开系统通知设置") { app.openNotificationSettings() }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    @ViewBuilder private var storageSettings: some View {

        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("存储")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("本地总占用 \(formatSize(Int(app.storage.total)))")
                        .font(.system(size: 12))
                        .foregroundColor(.wxSub)
                }
                dirRow("本地数据", app.dataDir) { app.openDataDir() }
                if app.storage.entries.isEmpty {
                    Text("暂无数据")
                        .font(.system(size: 12))
                        .foregroundColor(.wxSub)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 10)
                } else {
                    VStack(spacing: 6) {
                        ForEach(app.storage.entries) { it in
                            storageRow(it)
                        }
                    }
                }
                HStack {
                    Button("清空中继缓存") { app.clearRelayCache() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    Spacer()
                }
            }
        }

    }

    @ViewBuilder private var relaySettings: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("关系与消息流转")
                    .font(.system(size: 14, weight: .semibold))
                Text("实线为已配对，浅虚线为图案匹配，蓝虚线为当前代收关系。蓝点表示在线。")
                    .font(.system(size: 11))
                    .foregroundColor(.wxSub)
                NetworkGraphView(graph: app.graph)
                let routes = app.graph.edges.filter { $0.kind == "relay" }
                if routes.isEmpty {
                    Text("暂无代收记录。未配对设备仅在匹配图案或参与本机代收时显示。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(routes) { edge in
                    let holder = app.graph.nodes.first { $0.id == edge.from }?.nick ?? "中继设备"
                    let target = app.graph.nodes.first { $0.id == edge.to }?.nick ?? "收件人"
                    Label(holder + " 正在为 " + target + " 代收" + (edge.count > 0 ? " · \(edge.count) 条" : ""),
                          systemImage: "tray.full").font(.callout)
                }
            }
        }

        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("离线中继")
                    .font(.system(size: 14, weight: .semibold))
                Text("消息最多中继两跳。同域好友可以缓存并转发密文，好友的好友只能缓存，不能继续转发。")
                    .font(.system(size: 12))
                    .foregroundColor(.wxSub)
            }
        }

    }

    @ViewBuilder private var aboutSettings: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                Text("版本信息")
                    .font(.system(size: 14, weight: .semibold))
                Text("SwiftChat 原生 macOS 版 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                    .font(.system(size: 12))
                    .foregroundColor(.wxSub)
                Text("发布版本 " + ReleaseCheck.tag).font(.caption)
                HStack {
                    Button(updates.busy ? "正在检查…" : "检查更新") {
                        Task { await updates.check(manual: true) }
                    }.disabled(updates.busy)
                    Link("GitHub 下载页", destination: URL(string: "https://github.com/JiangWanZhengChouYv/SwiftChat/releases")!)
                }
                if !updates.status.isEmpty { Text(updates.status).font(.caption) }
                Button("查看版本与项目说明") { openAboutWindow(id: "about-swiftchat") }
                    .buttonStyle(.glass)
            }
        }
    }

    private var networkSettings: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("本机连接").font(.headline)
                infoRow("设备 ID", app.myDeviceId)
                infoRow("监听端口", String(app.myPort))
                HStack(spacing: 10) {
                    Text("端口段")
                        .font(.system(size: 13))
                        .frame(width: 60, alignment: .leading)
                    Picker("端口段", selection: $portGroup) {
                        Text("自动配置").tag(0)
                        ForEach(1...portRanges.count, id: \.self) { i in
                            Text("第 \(i) 组 · \(portRanges[i - 1].0)").tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                    Spacer()
                }
                Text("端口段修改将在重启后生效").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("本地网络权限设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                            NSWorkspace.shared.open(url)
                        }
                    }.buttonStyle(.glass)
                    Spacer()
                    Button("保存端口段") {
                        _ = app.saveSettings(nick: app.myNick, portGroup: portGroup, saveDir: app.saveDir)
                    }.buttonStyle(.glassProminent).disabled(portGroup == app.portGroup)
                }
            }
        }
    }

    private func infoRow(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k)
                .font(.system(size: 10))
                .foregroundColor(.wxSub)
            Text(v)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private var notifyStatusText: String {
        switch app.notifyStatus {
        case .authorized, .provisional, .ephemeral:
            return "已开启：窗口不在前台时，收到新消息会弹出系统通知，点击可跳转到对应会话"
        case .denied:
            return "已关闭：系统设置中未允许通知，收到消息时不会提醒"
        case .notDetermined:
            return "尚未授权通知"
        @unknown default:
            return "通知状态未知"
        }
    }

    private func syncFromApp() {
        nick = app.myNick
        portGroup = app.portGroup
        saveDir = app.saveDir
    }

    private func storageRow(_ it: StorageEntry) -> some View {
        HStack(spacing: 10) {
            Text(it.kind == "group" ? "群" : (it.kind == "relay" ? "缓" : "私"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(it.kind == "relay" ? .blue : .wxAccent)
                .frame(width: 22, height: 22)
                .background((it.kind == "relay" ? Color.blue : Color.wxAccent).opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(it.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text("\(it.detail) · \(it.count) 条")
                    .font(.system(size: 10))
                    .foregroundColor(.wxSub)
                    .lineLimit(1)
            }
            Spacer()
            Text(formatSize(Int(it.size)))
                .font(.system(size: 11))
                .foregroundColor(.wxSub)
            Button("清理") {
                app.clearStorageEntry(it)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func dirRow(_ title: String, _ path: String, _ open: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 13))
                .frame(width: 60, alignment: .leading)
            Text(path)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.wxSub)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("打开", action: open)
                .buttonStyle(.glass)
                .controlSize(.small)
        }
    }
}

struct NetworkGraphView: View {
    let graph: GraphData

    var body: some View {
        Canvas { ctx, size in
            let W = size.width
            let H = size.height
            let cx = W / 2
            let cy = H / 2
            let nodes = graph.nodes
            guard !nodes.isEmpty else { return }
            let R = min(min(W, H) / 2 - 46, max(70, CGFloat(70 + nodes.count * 10)))
            var pos: [String: CGPoint] = [:]
            for (i, n) in nodes.enumerated() {
                if n.kind == "self" { pos[n.id] = CGPoint(x: cx, y: cy); continue }
                let a = Double(i - 1) / Double(max(nodes.count - 1, 1)) * 2 * .pi - .pi / 2
                pos[n.id] = CGPoint(x: cx + R * CGFloat(cos(a)), y: cy + R * CGFloat(sin(a)))
            }
            for e in graph.edges {
                guard let a = pos[e.from], let b = pos[e.to] else { continue }
                var path = Path()
                path.move(to: a)
                let mid = CGPoint(x: (a.x+b.x)/2, y: (a.y+b.y)/2)
                let bend = CGPoint(x: mid.x - (b.y-a.y)*0.38, y: mid.y + (b.x-a.x)*0.38)
                if e.kind == "relay" { path.addQuadCurve(to: b, control: bend) }
                else { path.addLine(to: b) }
                let color: Color
                var style = StrokeStyle(lineWidth: 1.2)
                switch e.kind {
                case "friend":
                    color = Color.gray.opacity(0.75)
                case "relay":
                    color = Color.blue.opacity(0.75)
                    style.lineWidth = 1.8
                    style.dash = [5, 4]
                default:
                    color = Color.gray.opacity(0.35)
                    style.dash = [5, 4]
                }
                ctx.stroke(path, with: .color(color), style: style)
                if e.kind == "relay" && e.count > 0 {
                    let mid = CGPoint(x: (a.x+b.x+2*bend.x)/4, y: (a.y+b.y+2*bend.y)/4)
                    let rect = CGRect(x: mid.x - 14, y: mid.y - 8, width: 28, height: 16)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 8),
                             with: .color(Color.blue.opacity(0.16)))
                    ctx.draw(Text("\(e.count)")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.blue), at: mid)
                }
            }
            for n in nodes {
                guard let p = pos[n.id] else { continue }
                let isSelf = n.kind == "self"
                let r: CGFloat = isSelf ? 21 : 17
                let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
                let fill: Color = isSelf ? .wxAccent : Avatar.color(n.nick)
                ctx.fill(Path(ellipseIn: rect), with: .color(fill))
                ctx.stroke(Path(ellipseIn: rect), with: .color(.white.opacity(0.85)), lineWidth: 2)
                ctx.draw(Text(Avatar.initial(n.nick))
                    .font(.system(size: isSelf ? 13 : 11, weight: .semibold))
                    .foregroundStyle(.white), at: p)
                ctx.draw(Text(n.nick)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.primary.opacity(0.8)),
                    at: CGPoint(x: p.x, y: p.y + r + 12))
                if n.online && !isSelf {
                    let dot = CGRect(x: p.x + r - 6, y: p.y + r - 6, width: 10, height: 10)
                    ctx.fill(Path(ellipseIn: dot), with: .color(.wxAccent))
                    ctx.stroke(Path(ellipseIn: dot), with: .color(.white.opacity(0.9)), lineWidth: 2)
                }
            }
        }
        .frame(height: 380)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

private struct HistoryPreferences: View {
    @State private var mode = "forever"
    @State private var amount = "30"
    @State private var confirm = false
    @State private var busy = true
    @State private var result = ""
    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("聊天记录保留").font(.headline)
                Picker("保留方式", selection: $mode) {
                    Text("永久保存").tag("forever")
                    Text("按天数").tag("days")
                    Text("按会话条数").tag("count")
                }.pickerStyle(.segmented)
                if mode != "forever" {
                    HStack {
                        Text(mode == "days" ? "保留最近" : "每个会话保留最近")
                        TextField("正整数", text: $amount).frame(width: 90)
                        Text(mode == "days" ? "天" : "条")
                    }
                }
                HStack {
                    Button("应用") {
                        if mode == "forever" { save() } else { confirm = true }
                    }.disabled(mode != "forever" && !(1...2147483647).contains(Int(amount) ?? 0))
                    Text(result).foregroundStyle(.secondary)
                }
            }.disabled(busy)
        }
        .task {
            let rule = await Task.detached { Storage.retention() }.value
            mode = rule.mode
            amount = String(rule.value > 0 ? rule.value : 30)
            busy = false
        }
        .alert("清理超出范围的本地记录？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("应用并清理", role: .destructive) { save() }
        } message: { Text("清理后无法撤销，待发队列不受影响。") }
    }
    private func save() {
        let choice = mode, n = mode == "forever" ? 0 : Int(amount) ?? 0
        busy = true
        Task {
            let ok = await Task.detached { Storage.setRetention(mode: choice, value: n) }.value
            result = ok ? "已保存" : "保存失败，请重试"
            busy = false
        }
    }
}

private struct NetworkChecks: View {
    @EnvironmentObject private var app: AppModel
    @State private var target = ""
    @State private var rows: [DiagnosticItem] = []
    @State private var busy = false
    @State private var retest = false
    @State private var confirmRepair = false
    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("网络诊断").font(.headline)
                Text("本机指纹  " + Crypto.fingerprint("")).font(.caption.monospaced()).textSelection(.enabled)
                HStack {
                    Picker("检测对象", selection: $target) {
                        Text("仅本机").tag("")
                        ForEach(app.contacts) { Text($0.nick).tag($0.id) }
                        ForEach(app.nearby) { Text($0.nick).tag($0.id) }
                    }.onChange(of: target) { _, _ in rows = []; retest = false }
                    Button(busy ? "检测中…" : "一键检测") { run(false) }
                    if !rows.isEmpty { Button("打开系统设置修复") { confirmRepair = true } }
                }.disabled(busy)
                ForEach(rows) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name + " · " + (["ok":"正常","timeout":"超时","error":"异常","unchecked":"未检测"][item.status] ?? "未检测")).bold()
                        Text(item.detail)
                        if !item.suggestion.isEmpty { Text(item.suggestion).foregroundStyle(.secondary) }
                    }.font(.callout).textSelection(.enabled)
                }
            }
        }.alert("授权打开系统设置？", isPresented: $confirmRepair) {
            Button("取消", role: .cancel) {}
            Button("授权打开") { run(true) }
        } message: {
            Text("将打开 macOS 网络权限设置，供你手动检查闪聊的本地网络与防火墙权限。")
        }.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if retest && !busy { retest = false; run(false) }
        }
    }
    private func run(_ repair: Bool) {
        let id = target.isEmpty ? nil : target
        busy = true
        Task {
            if repair {
                rows = await Diagnostics.repair(peerId: id, authorized: true)
                retest = true
            } else { rows = await Diagnostics.run(peerId: id) }
            busy = false
        }
    }
}
