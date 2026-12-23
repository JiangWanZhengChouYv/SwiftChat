import SwiftUI
import AppKit
import UserNotifications

struct ChatMessage: Identifiable, Equatable {
    let seq: Int64
    let delivery: String
    let id: String
    let dir: String
    let type: String
    let text: String
    let name: String
    let size: Int
    let ts: UInt64
    let fromNick: String
    let fromId: String
    let relayed: Bool
}

private func parseMessages(_ raw: [[String: Any]]) -> [ChatMessage] {
    raw.enumerated().map { idx, m in
        let id = (m["msg_id"] as? String) ?? (m["id"] as? String) ?? "row-\(idx)"
        return ChatMessage(
            seq: (m["_seq"] as? NSNumber)?.int64Value ?? 0,
            delivery: m["delivery"] as? String ?? "",
            id: (m["_seq"] as? NSNumber)?.stringValue ?? id,
            dir: m["dir"] as? String ?? "in",
            type: m["type"] as? String ?? "msg",
            text: m["text"] as? String ?? "",
            name: m["name"] as? String ?? "",
            size: (m["size"] as? NSNumber)?.intValue ?? 0,
            ts: (m["ts"] as? NSNumber)?.uint64Value ?? 0,
            fromNick: m["from_nick"] as? String ?? "",
            fromId: m["from_id"] as? String ?? "",
            relayed: (m["relayed"] as? NSNumber)?.boolValue ?? false
        )
    }
}

enum MainTab {
    case chats, devices, domains, settings
}

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    var onClick: ((String) -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let peerId = response.notification.request.content.userInfo["peer_id"] as? String ?? ""
        if !peerId.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.onClick?(peerId) }
        }
        completionHandler()
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var settingsCategory: SettingsCategory = .general
    @Published var tab: MainTab = .chats {
        didSet { if started { refreshAll() } }
    }
    @Published var conversations: [ConversationItem] = []
    @Published var contacts: [ContactItem] = []
    @Published var nearby: [UdpPeer] = []
    @Published var allOnline: [UdpPeer] = []
    @Published var pending: [PendingRequest] = []
    @Published var groups: [ChatGroup] = []
    @Published var domains: [DomainInfo] = []
    @Published var selectedDomainId: String?
    private var lastCurrentDomainId: String?
    @Published var storage = StorageSummary(total: 0, entries: [])
    @Published var graph = GraphData(nodes: [], edges: [])
    @Published var search: String = ""
    @Published var selectedId: String? {
        didSet {
            if oldValue != selectedId {
                historyTask?.cancel()
                historyTask = nil
                messages = []
                hasEarlier = false
            }
            if let id = selectedId {
                unread[id] = 0
                loadMessages()
                updateDockBadge()
            } else {
                messages = []
            }
        }
    }
    @Published var messages: [ChatMessage] = []
    @Published var unread: [String: Int] = [:]
    @Published var myNick: String = ""
    @Published var myDeviceId: String = ""
    @Published var myPort: UInt16 = 0
    @Published var portGroup: Int = 0
    @Published var dataDir: String = ""
    @Published var saveDir: String = ""
    @Published var outboxCount: Int = 0
    @Published var pattern = "" {
        didSet { Crypto.setPattern(pattern); refreshAll() }
    }
    @Published var hasEarlier = false
    private let sendQueue = DispatchQueue(label: "swiftchat.outgoing", qos: .userInitiated)
    private var refreshingHistory = false
    private var lastStorageRefresh = Date.distantPast
    private var historyTask: Task<Void, Never>?
    func trustLabel(_ id: String) -> String {
        switch Crypto.status(id) {
        case "verified": return "已验证"
        case "legacy": return "对方需升级"
        case "changed": return "指纹已变化 · 待验证"
        default: return "待验证"
        }
    }
    @Published var toast: String?
    @Published var showCreateGroup = false
    @Published var inviteGroupId: String?
    @Published var membersGroupId: String?
    @Published var notifyStatus: UNAuthorizationStatus = .notDetermined
    @Published var showNotifBanner = true

    private let core = ChatCore.shared
    private let notifDelegate = NotificationDelegate()
    private var timer: Timer?
    private var started = false
    private var toastWork: DispatchWorkItem?

    // MARK: - 生命周期

    func bootstrap() {
        guard !started else { return }
        started = true
        notifDelegate.onClick = { [weak self] peerId in
            Task { @MainActor in
                NSApp.activate(ignoringOtherApps: true)
                self?.select(peerId)
            }
        }
        UNUserNotificationCenter.current().delegate = notifDelegate
        core.onIncoming = { [weak self] peerId, title, body in
            Task { @MainActor in self?.handleIncoming(peerId: peerId, title: title, body: body) }
        }
        core.onGroupCatchUp = { [weak self] gid, name, text, count in
            Task { @MainActor in self?.handleIncoming(peerId: gid, title: name, body: text, count: count) }
        }
        core.onPairResult = { [weak self] in
            Task { @MainActor in self?.processPairResults() }
        }
        core.start()
        requestNotificationPermission()
        refreshAll()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNotificationStatus()
                self?.refreshAll()
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    private func poll() {
        refreshAll()
        _ = core.takeInbox()
        processPairResults()
        loadMessages()
    }

    func refreshAll() {
        if !refreshingHistory {
            refreshingHistory = true
            let source = core
            let includeStorage = tab == .settings && Date().timeIntervalSince(lastStorageRefresh) > 5
            Task {
                let (recent, queued, usage) = await Task.detached(priority: .utility) {
                    (source.conversationsSnapshot(), source.outboxCount(), includeStorage ? source.storageInfo() : nil)
                }.value
                conversations = recent
                outboxCount = queued
                if let usage {
                    storage = usage
                    lastStorageRefresh = Date()
                }
                refreshingHistory = false
            }
        }
        contacts = core.contactsSnapshot()
        let online = core.discovery?.visiblePeersSnapshot() ?? []
        allOnline = online
        let trustedIds = Set(contacts.map { $0.id })
        nearby = online.filter { !trustedIds.contains($0.id) }
        pending = core.pendingSnapshot()
        groups = core.loadGroups()
        myNick = core.myNick
        myDeviceId = core.myID
        myPort = core.myPort
        dataDir = Storage.baseDir.path
        saveDir = core.saveDir
        let s = core.reloadSettings()
        portGroup = s.port_group
        switch tab {
        case .domains:
            domains = core.domainsSnapshot()
            let curId = domains.first(where: { $0.isCurrent })?.id
            if selectedDomainId == nil || !domains.contains(where: { $0.id == selectedDomainId })
                || (curId != nil && curId != lastCurrentDomainId) {
                selectedDomainId = curId ?? domains.first?.id
            }
            lastCurrentDomainId = curId
        case .settings:
            graph = core.graphData()
        default:
            break
        }
        updateDockBadge()
    }

    private func updateDockBadge() {
        let total = unread.values.reduce(0, +)
        NSApp.dockTile.badgeLabel = total > 0 ? "\(total)" : nil
    }

    func loadMessages(earlier: Bool = false) {
        guard let id = selectedId, historyTask == nil else { return }
        let cursor = earlier ? messages.first?.seq : nil
        historyTask = Task {
            let page = await Task.detached(priority: .userInitiated) {
                parseMessages(Storage.chatPage(id, before: cursor, limit: 50))
            }.value
            guard !Task.isCancelled, selectedId == id else { return }
            historyTask = nil
            if earlier {
                hasEarlier = page.count == 50
                messages.insert(contentsOf: page, at: 0)
            } else if !messages.suffix(50).elementsEqual(page) {
                if page.count == 50, let first = page.first,
                   let index = messages.lastIndex(where: { $0.seq == first.seq }) {
                    messages.replaceSubrange(index..., with: page)
                } else {
                    messages = page
                    hasEarlier = page.count == 50
                }
            }
        }
    }

    // MARK: - 入站消息

    private func handleIncoming(peerId: String, title: String, body: String, count: Int = 1) {
        if selectedId == peerId { loadMessages() }
        let viewing = NSApp.isActive && tab == .chats && selectedId == peerId
        if viewing { return }
        unread[peerId, default: 0] += count
        updateDockBadge()
        postNotification(peerId: peerId, title: title, body: body)
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            Task { @MainActor in self.refreshNotificationStatus() }
        }
    }

    func refreshNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            Task { @MainActor in self.notifyStatus = status }
        }
    }

    private func postNotification(peerId: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if !peerId.isEmpty { content.userInfo = ["peer_id": peerId] }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func testNotification() {
        postNotification(peerId: "", title: "SwiftChat", body: "通知已开启，新消息会在这里提醒你")
        showToast("已发送，若没看到请检查系统通知设置")
        refreshNotificationStatus()
    }

    func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func processPairResults() {
        let results = core.takePairResults()
        for r in results {
            if r.ok {
                showToast("已与 \(r.peerNick) 配对成功")
            } else {
                showToast("与 \(r.peerNick) 配对失败：\(r.error)")
            }
            refreshAll()
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                if self?.toast == text { self?.toast = nil }
            }
        }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // MARK: - 过滤

    var filteredConversations: [ConversationItem] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return conversations }
        return conversations.filter {
            $0.nick.lowercased().contains(q) || $0.last.lowercased().contains(q)
        }
    }

    var filteredContacts: [ContactItem] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return contacts }
        return contacts.filter { $0.nick.lowercased().contains(q) }
    }

    var filteredNearby: [UdpPeer] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return nearby }
        return nearby.filter { $0.nick.lowercased().contains(q) }
    }

    // MARK: - 动作

    func select(_ id: String) {
        tab = .chats
        selectedId = id
        unread[id] = 0
        loadMessages()
        updateDockBadge()
    }

    var selectedConversation: ConversationItem? {
        conversations.first { $0.id == selectedId }
    }

    var selectedDomain: DomainInfo? {
        domains.first { $0.id == selectedDomainId }
    }

    func sendCurrent(text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let conv = selectedConversation else { return }
        sendQueue.async { [core, weak self] in
            if conv.kind == "group" {
                core.sendGroupMsg(groupId: conv.id, text: t)
            } else {
                core.sendText(peerId: conv.id, peerNick: conv.nick, text: t)
            }
            Task { @MainActor in self?.loadMessages() }
        }
    }

    func sendFiles(urls: [URL]) {
        guard !urls.isEmpty, let conv = selectedConversation else { return }
        if conv.kind == "group" {
            showToast("群聊暂不支持发送文件")
            return
        }
        sendQueue.async { [core] in
            core.sendFiles(peerId: conv.id, peerNick: conv.nick, paths: urls.map { $0.path })
        }
    }

    func pair(_ peer: UdpPeer) {
        guard Crypto.status(peer.id) != "legacy" else { showToast("请对方升级闪聊"); return }
        _ = core.pair(peer: peer)
        showToast("请等待双方核对数字")
    }

    func answerPending(_ req: PendingRequest, accept: Bool) {
        if accept && req.kind == "pair" { showToast("等待双方确认") }
        core.answer(key: req.key, accept: accept)
        pending.removeAll { $0.key == req.key }
        refreshAll()
    }

    func saveSettings(nick: String, portGroup: Int, saveDir: String) -> Bool {
        let restart = core.applySettings(nick: nick, portGroup: portGroup, saveDir: saveDir)
        refreshAll()
        showToast(restart ? "已保存，端口段将在重启后生效" : "设置已保存")
        return restart
    }

    func createGroup(name: String, restrictDm: Bool) {
        if let g = core.createGroup(name: name, restrictDm: restrictDm) {
            refreshAll()
            select(g.id)
            showToast("群聊「\(g.name)」已创建")
        }
    }

    func invite(_ groupId: String, peer: UdpPeer) {
        guard let g = groups.first(where: { $0.id == groupId }), g.owner_id == myDeviceId else {
            showToast("只有群主可以邀请成员")
            return
        }
        showToast("正在邀请 \(peer.nick)…")
        let coreRef = core
        Thread.detachNewThread { [weak self] in
            let ok = coreRef.inviteToGroup(groupId: groupId, peer: peer)
            Task { @MainActor in
                self?.refreshAll()
                self?.showToast(ok ? "已邀请 \(peer.nick) 入群" : "邀请失败：\(peer.nick)")
            }
        }
    }

    func kickMember(groupId: String, memberId: String) {
        let ok = core.removeGroupMember(groupId: groupId, memberId: memberId)
        refreshAll()
        showToast(ok ? "已移出成员" : "操作失败")
    }

    func dissolveOrLeaveGroup(_ groupId: String) {
        let wasOwner = groups.first(where: { $0.id == groupId })?.owner_id == myDeviceId
        core.dissolveGroup(groupId: groupId)
        unread.removeValue(forKey: groupId)
        if selectedId == groupId { selectedId = nil }
        updateDockBadge()
        refreshAll()
        showToast(wasOwner ? "群聊已解散" : "已退出群聊")
    }

    func clearChatHistory(_ id: String) {
        core.clearChatHistory(id)
        if selectedId == id { loadMessages() }
        refreshAll()
        showToast("已清空聊天记录")
    }

    func deleteConversation(_ conv: ConversationItem) {
        if conv.kind == "group" {
            core.dissolveGroup(groupId: conv.id)
        } else {
            core.deleteContact(conv.id)
        }
        unread.removeValue(forKey: conv.id)
        if selectedId == conv.id { selectedId = nil }
        updateDockBadge()
        refreshAll()
        showToast(conv.kind == "group" ? "已退出群聊" : "已删除会话")
    }

    func clearStorageEntry(_ entry: StorageEntry) {
        if entry.kind == "relay" {
            Relay.saveRelayAll([])
        } else {
            core.clearChatHistory(entry.id)
            if selectedId == entry.id { loadMessages() }
        }
        refreshAll()
        showToast("已清理 \(entry.name)")
    }

    func renameDomain(_ domain: String, name: String) {
        core.renameDomain(domain, name: name)
        refreshAll()
        showToast(name.trimmingCharacters(in: .whitespaces).isEmpty ? "已恢复默认名称" : "域名称已保存")
    }

    func removeContact(_ id: String) {
        core.deleteContact(id)
        unread.removeValue(forKey: id)
        if selectedId == id { selectedId = nil }
        updateDockBadge()
        refreshAll()
        showToast("已删除联系人")
    }

    func unpair(_ id: String) {
        core.unpairPeer(id)
        unread.removeValue(forKey: id)
        if selectedId == id { selectedId = nil }
        updateDockBadge()
        refreshAll()
        showToast("已删除配对，聊天记录已保留")
    }

    func clearRelayCache() {
        Relay.saveRelayAll([])
        refreshAll()
        showToast("已清空中继缓存")
    }

    func openDataDir() {
        NSWorkspace.shared.open(URL(fileURLWithPath: dataDir))
    }

    func openSaveDir() {
        Storage.ensureDir(URL(fileURLWithPath: saveDir))
        NSWorkspace.shared.open(URL(fileURLWithPath: saveDir))
    }

    func pickFiles(completion: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            completion(panel.urls)
        }
    }
}
