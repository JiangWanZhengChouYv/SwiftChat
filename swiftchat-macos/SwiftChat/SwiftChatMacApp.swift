import SwiftUI

@main
struct SwiftChatMacApp: App {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var app = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .tint(Color.wxAccent)
                .environmentObject(app)
                .frame(minWidth: 920, minHeight: 600)
                .onAppear { app.bootstrap() }
        }
        .defaultSize(width: 1080, height: 720)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appInfo) {
                Button("关于闪聊") { openWindow(id: "about-swiftchat") }
            }
        }

        Window("关于闪聊", id: "about-swiftchat") {
            AboutSwiftChatView()
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
    }
}

private struct AboutSwiftChatView: View {
    private let info = Bundle.main.infoDictionary ?? [:]

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable().frame(width: 88, height: 88)
                .accessibilityHidden(true)
            Text("闪聊 SwiftChat").font(.title.bold())
            Text("原生 macOS 版 · \(info["CFBundleShortVersionString"] as? String ?? "—") (\(info["CFBundleVersion"] as? String ?? "—"))")
                .foregroundStyle(.secondary).textSelection(.enabled)
            Text("在局域网中私聊、群聊和传输文件。\n对方离线时，其他设备可以代存加密消息。")
                .multilineTextAlignment(.center).lineSpacing(4)
            VStack(alignment: .leading, spacing: 8) {
                Label("聊天记录和密钥保存在本机", systemImage: "internaldrive")
                Label("使用 SwiftUI、CryptoKit 等 Apple 系统框架", systemImage: "macwindow")
                Text("当前公开仓库的 Tauri 桌面版采用 MITNC-1.0 许可。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            Link("在 GitHub 查看项目", destination: URL(string: "https://github.com/JiangWanZhengChouYv/SwiftChat")!)
            Text("© 2026 JiangWanZhengChouYv 及 SwiftChat 贡献者")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(28).frame(width: 430)
    }
}
