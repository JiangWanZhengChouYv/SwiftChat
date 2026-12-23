import SwiftUI

struct DomainsSidebar: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("域")
                    .font(.system(size: 19, weight: .semibold))
                Spacer()
                Text("\(app.domains.count) 个")
                    .font(.system(size: 11))
                    .foregroundColor(.wxSub)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .glassEffect(.regular, in: Capsule())
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 12)

            if app.domains.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "globe")
                        .font(.system(size: 30))
                        .foregroundColor(.wxSub.opacity(0.6))
                    Text("还没有记录到任何域\n连接过局域网后会出现在这里")
                        .multilineTextAlignment(.center)
                        .font(.system(size: 13))
                        .foregroundColor(.wxSub)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(app.domains) { d in
                            DomainRow(domain: d, selected: app.selectedDomainId == d.id) {
                                app.selectedDomainId = d.id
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

struct DomainRow: View {
    let domain: DomainInfo
    let selected: Bool
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 15))
                .foregroundColor(domain.isCurrent ? .wxAccent : .wxSub)
                .frame(width: 34, height: 34)
                .glassEffect(.regular, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(domain.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text("\(domain.peers.count) 人 · \(domain.isCurrent ? "当前" : "最近 \(formatTime(domain.lastSeen))")")
                    .font(.system(size: 11))
                    .foregroundColor(.wxSub)
                    .lineLimit(1)
            }
            Spacer()
            if domain.isCurrent {
                Text("当前")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.wxAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.wxAccent.opacity(0.14))
                    .clipShape(Capsule())
            }
        }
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
    }
}

struct DomainsDetailView: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        if let d = app.selectedDomain {
            DomainDetailInner(domain: d)
                .id(d.id)
                .environmentObject(app)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "globe")
                    .font(.system(size: 40))
                    .foregroundColor(.wxSub.opacity(0.6))
                Text("选择一个域查看成员")
                    .font(.system(size: 13))
                    .foregroundColor(.wxSub)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct DomainDetailInner: View {
    @EnvironmentObject var app: AppModel
    let domain: DomainInfo
    @State private var renameText: String

    init(domain: DomainInfo) {
        self.domain = domain
        _renameText = State(initialValue: domain.name)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(domain.name)
                        .font(.system(size: 22, weight: .semibold))
                    Text("\(domain.peers.count) 人 · 网段 \(domain.id)")
                        .font(.system(size: 12))
                        .foregroundColor(.wxSub)
                }
                .padding(.top, 8)

                GlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("域名称")
                            .font(.system(size: 14, weight: .semibold))
                        HStack(spacing: 10) {
                            TextField("例如 家里、公司", text: $renameText)
                                .textFieldStyle(.plain)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10))
                            Button("保存") {
                                app.renameDomain(domain.id, name: renameText)
                            }
                            .buttonStyle(.glassProminent)
                            .tint(.wxAccent)
                            .disabled(renameText == domain.name)
                        }
                        Text("留空保存则恢复默认名称（网段前缀）")
                            .font(.system(size: 11))
                            .foregroundColor(.wxSub)
                    }
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("域内设备")
                            .font(.system(size: 14, weight: .semibold))
                        ForEach(domain.peers) { p in
                            HStack(spacing: 10) {
                                ZStack(alignment: .bottomTrailing) {
                                    AvatarView(name: p.nick.isEmpty ? "?" : p.nick, size: 34)
                                    Circle()
                                        .fill(p.online ? Color.wxAccent : Color.wxSub.opacity(0.45))
                                        .frame(width: 10, height: 10)
                                        .overlay(Circle().stroke(Color.white.opacity(0.6), lineWidth: 1))
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(p.nick.isEmpty ? "设备" : p.nick)
                                            .font(.system(size: 13, weight: .medium))
                                        if p.id == app.myDeviceId {
                                            Text("（我）")
                                                .font(.system(size: 11))
                                                .foregroundColor(.wxSub)
                                        }
                                    }
                                    Text(p.id == app.myDeviceId
                                         ? "本机"
                                         : (p.online ? "在线" : "最后 \(formatTime(p.lastSeen))"))
                                        .font(.system(size: 11))
                                        .foregroundColor(.wxSub)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                        }
                    }
                }

                GlassCard {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("记录")
                            .font(.system(size: 14, weight: .semibold))
                        Text("首次发现：\(formatTime(domain.firstSeen))")
                            .font(.system(size: 12))
                            .foregroundColor(.wxSub)
                        Text("最近在线：\(formatTime(domain.lastSeen))")
                            .font(.system(size: 12))
                            .foregroundColor(.wxSub)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: domain.name) { _, newValue in
            renameText = newValue
        }
    }
}
