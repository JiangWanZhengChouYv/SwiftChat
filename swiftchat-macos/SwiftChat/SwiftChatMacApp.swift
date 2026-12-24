import SwiftUI

@main
struct SwiftChatMacApp: App {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var app = AppModel()

    @StateObject private var updates = ReleaseCheck()

    var body: some Scene {
        WindowGroup {
            RootView()
                .tint(Color.wxAccent)
                .environmentObject(app)
                .environmentObject(updates)
                .task { await updates.check() }
                .alert("发现新版本 " + updates.latest, isPresented: $updates.prompt) {
                    Button("前往 GitHub 下载") { updates.download() }
                    Button("稍后再说", role: .cancel) {}
                } message: {
                    Text("当前版本 " + ReleaseCheck.tag + "。请前往 GitHub 下载最新版本，阅读升级说明后手动安装。")
                }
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

struct ReleaseVersion: Comparable {
    let parts: [Int]
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.parts.lexicographicallyPrecedes(rhs.parts)
    }
    init?(_ tag: String) {
        guard tag.range(of: #"^v?[0-9]{1,6}\.[0-9]{1,6}(\.[0-9]{1,6})?(-?rc[0-9]{0,6}(-pre)?)?\z"#, options: .regularExpression) != nil else { return nil }
        let normalized = tag.replacingOccurrences(of: "-pre", with: "").replacingOccurrences(of: "-rc", with: "rc")
        let pair = normalized.components(separatedBy: "rc")
        let nums = pair[0].drop(while: { $0 == "v" }).split(separator: ".").compactMap { Int($0) }
        parts = [nums[0], nums[1], nums.count == 3 ? nums[2] : 0,
                 pair.count == 1 ? Int.max : (Int(pair[1]) ?? 1)]
    }
}

@MainActor
final class ReleaseCheck: ObservableObject {
    struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }
    static let tag = Bundle.main.object(forInfoDictionaryKey: "SwiftChatRelease") as? String ?? "0.5rc3-pre"
    @Published var latest = ""
    @Published var status = ""
    @Published var busy = false
    @Published var prompt = false

    func check(manual: Bool = false) async {
        guard !busy, let current = ReleaseVersion(Self.tag) else { return }
        busy = true
        defer { busy = false }
        do {
            let url = URL(string: "https://api.github.com/repos/JiangWanZhengChouYv/SwiftChat/releases?per_page=30")!
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue("SwiftChat", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let list = try JSONDecoder().decode([Release].self, from: data)
            var best = current
            var tag = ""
            for r in list where !r.draft && (!r.prerelease || Self.tag.contains("rc")) {
                if let version = ReleaseVersion(r.tag_name), version > best {
                    best = version
                    tag = r.tag_name
                }
            }
            latest = tag
            status = tag.isEmpty ? "当前已是最新版本" : "发现新版本 " + tag
            prompt = !tag.isEmpty
        } catch {
            if manual { status = "无法连接 GitHub，请稍后重试" }
        }
    }
    func download() {
        if let url = URL(string: "https://github.com/JiangWanZhengChouYv/SwiftChat/releases/tag/" + latest) {
            NSWorkspace.shared.open(url)
        }
    }
}
