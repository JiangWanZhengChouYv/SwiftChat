import SwiftUI
import AppKit

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }

    static let outgoingBlue = Color(hex: 0x91D3FF)
    static let wxAccent = Color(hex: 0x1077F5)
    static let wxSub = Color(hex: 0x8A8A8A)
    static let wxLine = Color(hex: 0xE5E5E5)

    static let chatBg = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(calibratedWhite: 0.13, alpha: 1)
            : NSColor(calibratedWhite: 0.95, alpha: 1)
    })
    static let bubbleIn = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(calibratedWhite: 0.22, alpha: 1)
            : NSColor.white
    })
    static let panel = Color(nsColor: .windowBackgroundColor)
    static let sidebarBg = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(calibratedWhite: 0.16, alpha: 1)
            : NSColor(calibratedWhite: 0.96, alpha: 1)
    })
    static let railBg = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(calibratedWhite: 0.11, alpha: 1)
            : NSColor(calibratedWhite: 0.90, alpha: 1)
    })
}

enum Avatar {
    private static let palette: [UInt32] = [
        0x5B8FF9, 0x61DDAA, 0xF6BD16, 0x7262FD, 0x78D3F8,
        0x9661BC, 0xF6903D, 0x008685, 0xE8684A
    ]

    static func color(_ name: String) -> Color {
        var h: UInt32 = 0
        for b in name.utf8 { h = h &* 31 &+ UInt32(b) }
        return Color(hex: palette[Int(h % UInt32(palette.count))])
    }

    static func initial(_ name: String) -> String {
        guard let c = name.trimmingCharacters(in: .whitespaces).first else { return "?" }
        return String(c).uppercased()
    }
}

struct AvatarView: View {
    let name: String
    var size: CGFloat = 40

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.16)
            .fill(Avatar.color(name))
            .frame(width: size, height: size)
            .overlay(
                Text(Avatar.initial(name))
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundColor(.white)
            )
    }
}

func formatTime(_ ts: UInt64) -> String {
    guard ts > 0 else { return "" }
    let date = Date(timeIntervalSince1970: Double(ts) / 1000)
    let f = DateFormatter()
    let cal = Calendar.current
    if cal.isDateInToday(date) {
        f.dateFormat = "HH:mm"
    } else if cal.isDateInYesterday(date) {
        f.dateFormat = "昨天 HH:mm"
    } else {
        f.dateFormat = "MM/dd HH:mm"
    }
    return f.string(from: date)
}

func formatSize(_ size: Int) -> String {
    if size < 1024 { return "\(size) B" }
    if size < 1024 * 1024 { return String(format: "%.1f KB", Double(size) / 1024) }
    return String(format: "%.1f MB", Double(size) / 1024 / 1024)
}

/// 窗口底层背景：柔和渐变，让液态玻璃面板有可折射的层次。
struct AppBackground: View {
    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            RadialGradient(colors: [Color.wxAccent.opacity(0.20), .clear],
                           center: .topLeading, startRadius: 10, endRadius: 620)
            RadialGradient(colors: [Color(hex: 0x5B8FF9).opacity(0.18), .clear],
                           center: .bottomTrailing, startRadius: 10, endRadius: 700)
            RadialGradient(colors: [Color(hex: 0x36C9FF).opacity(0.08), .clear],
                           center: .center, startRadius: 10, endRadius: 520)
        }
        .ignoresSafeArea()
    }
}

/// 液态玻璃卡片。
struct GlassCard<Content: View>: View {
    var radius: CGFloat = 16
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius))
    }
}
