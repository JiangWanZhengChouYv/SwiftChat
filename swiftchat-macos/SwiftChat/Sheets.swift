import SwiftUI

struct IncomingRequestSheet: View {
    @EnvironmentObject var app: AppModel
    let req: PendingRequest
    var body: some View {
        VStack(spacing: 16) {
            if req.kind == "pair" {
                Text("配对请求")
                    .font(.system(size: 17, weight: .semibold))
                Text("\(req.peerNick) 请求与你配对\n请核对两台设备的数字，双方确认后才能通信")
                    .font(.system(size: 13))
                    .foregroundColor(.wxSub)
                    .multilineTextAlignment(.center)
                Text(req.code).font(.system(size: 30, weight: .semibold, design: .monospaced)).tracking(4)
                HStack(spacing: 12) {
                    Button("不一致，取消") {
                        app.answerPending(req, accept: false)
                    }
                    Button("一致，确认") {
                        app.answerPending(req, accept: true)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.wxAccent)
                    .disabled(req.code.range(of: "^[0-9]{6}$", options: .regularExpression) == nil)
                }
            } else {
                Text("群聊邀请")
                    .font(.system(size: 17, weight: .semibold))
                Text("\(req.peerNick) 邀请你加入群聊「\(req.groupName)」")
                    .font(.system(size: 13))
                    .foregroundColor(.wxSub)
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("拒绝") {
                        app.answerPending(req, accept: false)
                    }
                    Button("同意") {
                        app.answerPending(req, accept: true)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.wxAccent)
                }
            }
        }
        .padding(26)
        .frame(width: 360)

    }
}

struct CreateGroupSheet: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var restrictDm = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("创建群聊")
                .font(.system(size: 16, weight: .semibold))
            TextField("群聊名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .focused($focused)
                .onSubmit { create() }
            Toggle("仅群成员可私聊", isOn: $restrictDm)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 13))
            Text("开启后，不在同一群里的设备无法向本机发起配对")
                .font(.system(size: 11))
                .foregroundColor(.wxSub)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(.glass)
                Button("创建") { create() }
                    .buttonStyle(.glassProminent)
                    .tint(.wxAccent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .onAppear { focused = true }
    }

    private func create() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        app.createGroup(name: n, restrictDm: restrictDm)
        dismiss()
    }
}

struct GroupMembersSheet: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    let groupId: String
    @State private var confirmDissolve = false
    @State private var confirmLeave = false

    private var group: ChatGroup? {
        app.groups.first { $0.id == groupId }
    }

    private var isOwner: Bool { group?.owner_id == app.myDeviceId }

    private func isOnline(_ id: String) -> Bool {
        app.allOnline.contains { $0.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let g = group {
                HStack {
                    Text("\(g.name) · \(g.members.count) 人")
                        .font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Button("完成") { dismiss() }
                        .buttonStyle(.glass)
                }
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(g.members, id: \.id) { m in
                            memberRow(m)
                        }
                    }
                }
                .frame(maxHeight: 320)
                HStack(spacing: 10) {
                    if isOwner {
                        Button {
                            app.membersGroupId = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                app.inviteGroupId = groupId
                            }
                        } label: {
                            Label("邀请成员", systemImage: "person.badge.plus")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.wxAccent)
                        .controlSize(.small)
                        Spacer()
                        Button("解散群聊", role: .destructive) {
                            confirmDissolve = true
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    } else if g.owner_id != app.myDeviceId && g.members.contains(where: { $0.id == app.myDeviceId }) {
                        Spacer()
                        Button("退出群聊", role: .destructive) {
                            confirmLeave = true
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                }
            } else {
                Text("群聊不存在")
                    .font(.system(size: 13))
                    .foregroundColor(.wxSub)
                    .padding(.vertical, 12)
                HStack {
                    Spacer()
                    Button("关闭") { dismiss() }.buttonStyle(.glass)
                }
            }
        }
        .padding(22)
        .frame(width: 400)
        .alert("解散群聊？", isPresented: $confirmDissolve) {
            Button("取消", role: .cancel) {}
            Button("解散", role: .destructive) {
                app.membersGroupId = nil
                app.dissolveOrLeaveGroup(groupId)
            }
        } message: {
            Text("群聊和本地聊天记录将被移除")
        }
        .alert("退出群聊？", isPresented: $confirmLeave) {
            Button("取消", role: .cancel) {}
            Button("退出", role: .destructive) {
                app.membersGroupId = nil
                app.dissolveOrLeaveGroup(groupId)
            }
        } message: {
            Text("本地聊天记录也会被移除")
        }
    }

    private func memberRow(_ m: GroupMember) -> some View {
        HStack(spacing: 10) {
            AvatarView(name: m.nick.isEmpty ? "成员" : m.nick, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(m.nick.isEmpty ? "成员" : m.nick)
                        .font(.system(size: 13, weight: .medium))
                    if m.id == app.myDeviceId {
                        Text("（我）")
                            .font(.system(size: 11))
                            .foregroundColor(.wxSub)
                    }
                }
                Text(m.role == "owner" ? "群主" : (isOnline(m.id) ? "在线" : "离线"))
                    .font(.system(size: 11))
                    .foregroundColor(m.role == "owner" ? .wxAccent : (isOnline(m.id) ? .wxAccent : .wxSub))
            }
            Spacer()
            if isOwner && m.role != "owner" && m.id != app.myDeviceId {
                Button("移出") {
                    app.kickMember(groupId: groupId, memberId: m.id)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.bubbleIn)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct InviteSheet: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) private var dismiss
    let groupId: String

    private var group: ChatGroup? {
        app.groups.first { $0.id == groupId }
    }

    private var candidates: [UdpPeer] {
        let members = Set(group?.members.map { $0.id } ?? [])
        return app.allOnline.filter { !members.contains($0.id) && $0.id != app.myDeviceId }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("邀请成员")
                    .font(.system(size: 16, weight: .semibold))
                if let g = group {
                    Text("· \(g.name)")
                        .font(.system(size: 13))
                        .foregroundColor(.wxSub)
                }
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.glass)
            }
            if candidates.isEmpty {
                Text("当前没有可邀请的在线设备\n请让对方打开闪聊并连在同一局域网")
                    .font(.system(size: 13))
                    .foregroundColor(.wxSub)
                    .padding(.vertical, 18)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(candidates) { p in
                            HStack(spacing: 10) {
                                AvatarView(name: p.nick, size: 34)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.nick)
                                        .font(.system(size: 13, weight: .medium))
                                    Text("\(p.ip):\(p.port)")
                                        .font(.system(size: 11))
                                        .foregroundColor(.wxSub)
                                }
                                Spacer()
                                Button("邀请") {
                                    app.invite(groupId, peer: p)
                                }
                                .buttonStyle(.glassProminent)
                                .tint(.wxAccent)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.bubbleIn)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(22)
        .frame(width: 380)
    }
}
