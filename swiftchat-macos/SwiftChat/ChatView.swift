import SwiftUI

struct ChatView: View {
    @EnvironmentObject var app: AppModel
    let conv: ConversationItem
    @State private var input = ""
    @FocusState private var focused: Bool

    private var group: ChatGroup? { app.groups.first { $0.id == conv.id } }
    private var contact: ContactItem? { app.contacts.first { $0.id == conv.id } }
    private var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle()
                .fill(Color.primary.opacity(0.07))
                .frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 14) {
                        if app.hasEarlier {
                            Button("加载更早消息") { app.loadMessages(earlier: true) }
                                .onAppear { app.loadMessages(earlier: true) }
                        }
                        ForEach(Array(app.messages.enumerated()), id: \.element.id) { idx, m in
                            let prev = idx > 0 ? app.messages[idx - 1] : nil
                            MessageRow(msg: m,
                                       isGroup: conv.kind == "group",
                                       showSender: prev?.fromId != m.fromId)
                                .id(m.id)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: app.messages.last?.id) { _, _ in
                    if let last = app.messages.last {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
                .onAppear {
                    if let last = app.messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            inputBar
                .disabled(conv.kind != "group" && Crypto.status(conv.id) != "verified")
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
                .padding(.top, 4)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            AvatarView(name: conv.nick, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(conv.nick)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                if conv.kind == "group" {
                    Text("\(group?.members.count ?? 0) 人群聊 · 端到端加密")
                        .font(.system(size: 11))
                        .foregroundColor(.wxSub)
                } else {
                    let online = contact?.online ?? false
                    HStack(spacing: 4) {
                        Circle()
                            .fill(online ? Color.wxAccent : Color.wxSub.opacity(0.5))
                            .frame(width: 7, height: 7)
                        Text(app.trustLabel(conv.id) + (online ? " · 在线" : " · 离线"))
                            .font(.system(size: 11))
                            .foregroundColor(.wxSub)
                    }
                }
            }
            Spacer()
            if conv.kind != "group" {
                Menu("设备身份") {
                    let fp = Crypto.fingerprint(conv.id)
                    Text(fp.isEmpty ? "暂无指纹" : fp)
                    Button("复制指纹") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(fp, forType: .string)
                    }.disabled(fp.isEmpty)
                }.fixedSize()
                if !["verified","legacy"].contains(Crypto.status(conv.id)) {
                    Button("验证") {
                        if let peer = app.allOnline.first(where: { $0.id == conv.id }) { app.pair(peer) }
                        else { app.showToast("请对方上线后再验证") }
                    }
                }
            }
            if conv.kind == "group" {
                HStack(spacing: 8) {
                    Button {
                        app.membersGroupId = conv.id
                    } label: {
                        Label("成员", systemImage: "person.2")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("群成员管理")

                    if group?.owner_id == app.myDeviceId {
                        Button {
                            app.inviteGroupId = conv.id
                        } label: {
                            Label("邀请", systemImage: "person.badge.plus")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .help("邀请成员")
                    }
                }
            } else {
                Menu {
                    Button("删除配对", role: .destructive) { app.unpair(conv.id) }
                    Button("清空聊天记录", role: .destructive) { app.clearChatHistory(conv.id) }
                    Button("删除联系人与聊天记录", role: .destructive) { app.deleteConversation(conv) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 16))
                        .foregroundColor(.primary.opacity(0.7))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("更多")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private var inputBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    app.pickFiles { urls in app.sendFiles(urls: urls) }
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.primary.opacity(0.7))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .help("发送文件")

                TextField("输入消息…", text: $input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...5)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .glassEffect(.regular, in: Capsule())
                    .focused($focused)
                    .onSubmit { send() }

                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(canSend ? .white : .primary.opacity(0.4))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .glassEffect(canSend ? .regular.tint(Color.wxAccent.opacity(0.85)).interactive() : .regular, in: Circle())
                .disabled(!canSend)
                .help("发送")
            }
        }
    }

    private func send() {
        let text = input
        input = ""
        app.sendCurrent(text: text)
    }
}

struct MessageRow: View {
    let msg: ChatMessage
    let isGroup: Bool
    let showSender: Bool

    private var isOut: Bool { msg.dir == "out" }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if isOut { Spacer(minLength: 60) }

            if !isOut {
                AvatarView(name: msg.fromNick.isEmpty ? "?" : msg.fromNick, size: 34)
            }

            VStack(alignment: isOut ? .trailing : .leading, spacing: 4) {
                if showSender && isGroup && !isOut && !msg.fromNick.isEmpty {
                    Text(msg.fromNick)
                        .font(.system(size: 11))
                        .foregroundColor(.wxSub)
                }
                bubble
                HStack(spacing: 4) {
                    if isOut && !isGroup, let label = ["pending":"待发送","relayed":"已中继","delivered":"已送达"][msg.delivery] {
                        Text(label).font(.system(size: 10))
                    } else if !isOut && msg.relayed {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9))
                        Text("经中继")
                            .font(.system(size: 10))
                    }
                    Text(formatTime(msg.ts))
                        .font(.system(size: 10))
                }
                .foregroundColor(.wxSub.opacity(0.9))
            }

            if isOut {
                AvatarView(name: "我", size: 34)
            }
            if !isOut { Spacer(minLength: 60) }
        }
    }

    @ViewBuilder
    private var bubble: some View {
        if msg.type == "file" {
            let textColor: Color = isOut ? .black : .primary
            HStack(spacing: 10) {
                Image(systemName: "doc.fill")
                    .font(.system(size: 20))
                    .foregroundColor(isOut ? .black.opacity(0.7) : .wxAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(msg.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(textColor)
                        .lineLimit(1)
                    Text(formatSize(msg.size))
                        .font(.system(size: 11))
                        .foregroundColor(isOut ? .black.opacity(0.6) : .wxSub)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .glassEffect(
                isOut ? .regular.tint(Color.outgoingBlue.opacity(0.75)) : .regular,
                in: RoundedRectangle(cornerRadius: 14)
            )
        } else {
            Text(msg.text)
                .font(.system(size: 14))
                .foregroundColor(isOut ? .black : .primary)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .glassEffect(
                    isOut ? .regular.tint(Color.outgoingBlue.opacity(0.75)) : .regular,
                    in: RoundedRectangle(cornerRadius: 14)
                )
        }
    }
}
