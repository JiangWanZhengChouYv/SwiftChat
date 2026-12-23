import SwiftUI

struct InviteTarget: Identifiable {
    let id: String
}

struct RootView: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        ZStack(alignment: .top) {
            AppBackground()

            HStack(spacing: 0) {
                RailView()
                    .frame(width: 66)

                SidebarContainer()
                    .frame(minWidth: 254, idealWidth: 288, maxWidth: 344)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
                    .padding(.vertical, 10)

                DetailContainer()
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
                    .padding(.vertical, 10)
                    .padding(.trailing, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if app.notifyStatus == .denied && app.showNotifBanner {
                HStack(spacing: 10) {
                    Image(systemName: "bell.slash.fill")
                        .font(.system(size: 12))
                    Text("未开启通知，收到消息时不会提醒")
                        .font(.system(size: 12))
                    Button("打开设置") { app.openNotificationSettings() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    Button {
                        app.showNotifBanner = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular.tint(Color.black.opacity(0.3)), in: Capsule())
                .foregroundColor(.white)
                .padding(.top, 14)
            }

            if let toast = app.toast {
                Text(toast)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .glassEffect(.regular.tint(Color.black.opacity(0.35)), in: Capsule())
                    .foregroundColor(.white)
                    .padding(.top, app.notifyStatus == .denied && app.showNotifBanner ? 60 : 14)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .sheet(item: Binding(get: { app.pending.first }, set: { _ in })) { req in
            IncomingRequestSheet(req: req).interactiveDismissDisabled()
                .environmentObject(app)
        }
        .sheet(isPresented: $app.showCreateGroup) {
            CreateGroupSheet()
                .environmentObject(app)
        }
        .sheet(item: Binding(
            get: { app.inviteGroupId.map { InviteTarget(id: $0) } },
            set: { app.inviteGroupId = $0?.id }
        )) { target in
            InviteSheet(groupId: target.id)
                .environmentObject(app)
        }
        .sheet(item: Binding(
            get: { app.membersGroupId.map { InviteTarget(id: $0) } },
            set: { app.membersGroupId = $0?.id }
        )) { target in
            GroupMembersSheet(groupId: target.id)
                .environmentObject(app)
        }
        .onChange(of: app.tab) { _, tab in if tab != .devices { app.pattern = "" } }
    }
}

// MARK: - 最左侧图标栏

struct RailView: View {
    @EnvironmentObject var app: AppModel

    private var totalUnread: Int {
        app.unread.values.reduce(0, +)
    }

    var body: some View {
        VStack(spacing: 14) {
            AvatarView(name: app.myNick.isEmpty ? "我" : app.myNick, size: 40)
                .padding(.top, 46)
                .help(app.myNick)

            GlassEffectContainer(spacing: 12) {
                VStack(spacing: 12) {
                    railButton(icon: "bubble.left.and.bubble.right.fill", tab: .chats, badge: totalUnread)
                    railButton(icon: "antenna.radiowaves.left.and.right", tab: .devices,
                               badge: app.pending.count + app.nearby.count)
                    railButton(icon: "globe", tab: .domains, badge: 0)
                }
            }

            Spacer()

            if app.outboxCount > 0 {
                VStack(spacing: 2) {
                    Image(systemName: "tray.and.arrow.up.fill")
                        .font(.system(size: 15))
                        .foregroundColor(.primary.opacity(0.65))
                    Text("\(app.outboxCount)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.primary.opacity(0.65))
                }
                .frame(width: 40, height: 40)
                .glassEffect(.regular, in: Circle())
                .help("离线待发队列")
            }

            railButton(icon: "gearshape.fill", tab: .settings, badge: 0)
                .padding(.bottom, 16)
        }
        .frame(maxHeight: .infinity)
    }

    private func railButton(icon: String, tab: MainTab, badge: Int) -> some View {
        Button {
            app.tab = tab
        } label: {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundColor(app.tab == tab ? .wxAccent : .primary.opacity(0.65))
                .frame(width: 42, height: 42)
        }
        .buttonStyle(.plain)
        .glassEffect(
            app.tab == tab
                ? .regular.tint(Color.wxAccent.opacity(0.30)).interactive()
                : .regular.interactive(),
            in: Circle()
        )
        .overlay(alignment: .topTrailing) {
            if badge > 0 {
                Text(badge > 99 ? "99+" : "\(badge)")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(Color(hex: 0xFA5151))
                    .clipShape(Capsule())
                    .offset(x: 4, y: -4)
            }
        }
    }
}

// MARK: - 侧栏与详情

struct SidebarContainer: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        Group {
            switch app.tab {
            case .chats: ConversationSidebar()
            case .devices: DevicesSidebar()
            case .domains: DomainsSidebar()
            case .settings: SettingsSidebar()
            }
        }
    }
}

struct DetailContainer: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        Group {
            switch app.tab {
            case .chats:
                if let conv = app.selectedConversation {
                    ChatView(conv: conv)
                } else {
                    EmptyChatView()
                }
            case .devices:
                DevicesDetailView()
            case .domains:
                DomainsDetailView()
            case .settings:
                SettingsDetailView()
            }
        }
    }
}

struct EmptyChatView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 42))
                .foregroundStyle(.linearGradient(
                    colors: [.wxAccent.opacity(0.85), .wxAccent.opacity(0.35)],
                    startPoint: .top, endPoint: .bottom))
                .frame(width: 86, height: 86)
                .glassEffect(.regular, in: Circle())
            Text("选择一个会话开始聊天")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.primary.opacity(0.75))
            Text("同一局域网下的设备会自动出现在「设备」里，配对后即可端到端加密聊天")
                .font(.system(size: 12))
                .foregroundColor(.wxSub)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 会话列表

struct ConversationSidebar: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("消息")
                    .font(.system(size: 19, weight: .semibold))
                Spacer()
                Button {
                    app.showCreateGroup = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .help("创建群聊")
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 12)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(.wxSub)
                TextField("搜索", text: $app.search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !app.search.isEmpty {
                    Button {
                        app.search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.wxSub)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: Capsule())
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            if app.conversations.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 30))
                        .foregroundColor(.wxSub.opacity(0.6))
                    Text("还没有会话\n到「设备」里配对后开始聊天")
                        .multilineTextAlignment(.center)
                        .font(.system(size: 13))
                        .foregroundColor(.wxSub)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if app.filteredConversations.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("没有匹配的会话")
                        .font(.system(size: 13))
                        .foregroundColor(.wxSub)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(app.filteredConversations) { conv in
                            ConversationRow(conv: conv,
                                            unread: app.unread[conv.id] ?? 0,
                                            selected: app.selectedId == conv.id) {
                                app.select(conv.id)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
            }
        }
    }
}

struct ConversationRow: View {
    @EnvironmentObject var app: AppModel
    let conv: ConversationItem
    let unread: Int
    let selected: Bool
    let onTap: () -> Void

    var body: some View {
        content
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.wxAccent.opacity(0.16))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .onTapGesture(perform: onTap)
            .contextMenu {
                Button("清空聊天记录", role: .destructive) {
                    app.clearChatHistory(conv.id)
                }
                if conv.kind == "group" {
                    let isOwner = app.groups.first(where: { $0.id == conv.id })?.owner_id == app.myDeviceId
                    Button(isOwner ? "解散群聊" : "退出群聊", role: .destructive) {
                        app.dissolveOrLeaveGroup(conv.id)
                    }
                } else {
                    Button("删除会话", role: .destructive) {
                        app.deleteConversation(conv)
                    }
                }
            }
    }

    private var content: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .topLeading) {
                AvatarView(name: conv.nick, size: 40)
                if unread > 0 {
                    Text(unread > 99 ? "99+" : "\(unread)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Color(hex: 0xFA5151))
                        .clipShape(Capsule())
                        .offset(x: -6, y: -6)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(conv.nick)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                    if conv.kind == "group" {
                        Text("群")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.wxAccent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.wxAccent.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    Spacer()
                    Text(formatTime(conv.ts))
                        .font(.system(size: 10))
                        .foregroundColor(.wxSub)
                }
                Text(conv.last.isEmpty ? "暂无消息" : conv.last)
                    .font(.system(size: 12))
                    .foregroundColor(.wxSub)
                    .lineLimit(1)
            }
        }
    }
}
