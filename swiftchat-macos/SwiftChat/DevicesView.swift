import SwiftUI

struct DevicesSidebar: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("设备")
                    .font(.system(size: 19, weight: .semibold))
                Spacer()
                Text("\(app.allOnline.count) 台可见")
                    .font(.system(size: 11))
                    .foregroundColor(.wxSub)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .glassEffect(.regular, in: Capsule())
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

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !app.filteredContacts.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("已配对联系人")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.wxSub)
                                .padding(.horizontal, 14)
                            ForEach(app.filteredContacts) { c in
                                ContactRow(contact: c)
                            }
                        }
                    }

                    if app.filteredNearby.isEmpty && !app.search.trimmingCharacters(in: .whitespaces).isEmpty && app.filteredContacts.isEmpty {
                        Text("没有匹配的设备")
                            .font(.system(size: 12))
                            .foregroundColor(.wxSub)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("添加好友 · 双方选择相同图案").padding(.horizontal, 12)
                            HStack(spacing: 4) {
                                ForEach(1...6, id: \.self) { n in
                                    Button(["🍎","🌙","🌵","🐳","🚲","⭐"][n-1]) {
                                        app.pattern = app.pattern == String(n) ? "" : String(n)
                                    }.buttonStyle(.plain).padding(3)
                                     .background(app.pattern == String(n) ? Color.wxAccent.opacity(0.3) : .clear, in: Circle())
                                }
                            }.padding(.horizontal, 10)
                            if !app.pattern.isEmpty {
                                Button("停止发现") { app.pattern = "" }.padding(.leading, 12)
                            }
                            Text("附近的设备")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.wxSub)
                                .padding(.horizontal, 14)
                            if app.pattern.isEmpty { Text("未开启新好友发现").padding(.leading, 12).foregroundColor(.wxSub) } else if app.filteredNearby.isEmpty {
                                Text(app.allOnline.isEmpty
                                     ? "暂未发现其他设备\n请确认对方也打开了闪聊并连在同一局域网"
                                     : "没有未配对的新设备\n已配对的在线设备见上方")
                                    .font(.system(size: 12))
                                    .foregroundColor(.wxSub)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                            } else {
                                ForEach(app.filteredNearby) { p in
                                    NearbyRow(peer: p)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 6)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct ContactRow: View {
    @EnvironmentObject var app: AppModel
    let contact: ContactItem

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                AvatarView(name: contact.nick, size: 36)
                Circle()
                    .fill(contact.online ? Color.wxAccent : Color.wxSub.opacity(0.45))
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(Color.white.opacity(0.6), lineWidth: 1))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.nick)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(app.trustLabel(contact.id)).font(.caption)
                Text(contact.online ? "\(contact.ip):\(contact.port)" : "离线")
                    .font(.system(size: 11))
                    .foregroundColor(.wxSub)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { app.select(contact.id) }
        .contextMenu {
            Button("打开会话") { app.select(contact.id) }
            Divider()
            Button("删除配对", role: .destructive) { app.unpair(contact.id) }
            Button("清空聊天记录", role: .destructive) { app.clearChatHistory(contact.id) }
            Button("删除联系人及聊天记录", role: .destructive) { app.removeContact(contact.id) }
        }
    }
}

struct NearbyRow: View {
    @EnvironmentObject var app: AppModel
    let peer: UdpPeer

    var body: some View {
        HStack(spacing: 10) {
            AvatarView(name: peer.nick, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.nick)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text("\(peer.ip):\(peer.port)")
                    .font(.system(size: 11))
                    .foregroundColor(.wxSub)
            }
            Spacer()
            Button("配对") {
                app.pair(peer)
            }
            .buttonStyle(.glassProminent)
            .tint(.wxAccent)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

struct DevicesDetailView: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("设备与配对")
                    .font(.system(size: 22, weight: .semibold))
                    .padding(.top, 8)

                HStack(spacing: 10) {
                    statCard(title: "本机", value: app.myNick, sub: "端口 \(app.myPort)")
                    statCard(title: "已配对", value: "\(app.contacts.count)", sub: "\(app.contacts.filter { $0.online }.count) 台在线")
                    statCard(title: "在线设备", value: "\(app.allOnline.count)", sub: "同局域网")
                    statCard(title: "离线待发", value: "\(app.outboxCount)", sub: "条消息")
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("如何配对")
                            .font(.system(size: 14, weight: .semibold))
                        stepRow(1, "让两台设备连到同一个 Wi-Fi / 局域网，并都打开闪聊")
                        stepRow(2, "双方选择相同图案，找到对方后点击「配对」")
                        stepRow(3, "核对两台设备上的六位数字，一致再分别确认")
                        stepRow(4, "配对成功后回到「消息」开始端到端加密聊天")
                    }
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("网络与权限")
                            .font(.system(size: 14, weight: .semibold))
                        Text("首次运行时 macOS 会询问本地网络权限，必须点击「允许」，否则无法发现其他设备。")
                            .font(.system(size: 12))
                            .foregroundColor(.wxSub)
                        Button("打开系统设置中的本地网络权限") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func statCard(title: String, value: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(.wxSub)
            Text(value)
                .font(.system(size: 18, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(sub)
                .font(.system(size: 11))
                .foregroundColor(.wxSub)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func stepRow(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 18, height: 18)
                .background(Color.wxAccent)
                .clipShape(Circle())
            Text(text)
                .font(.system(size: 13))
        }
    }
}
