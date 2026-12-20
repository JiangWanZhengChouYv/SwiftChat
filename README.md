# SwiftChat（闪聊）

局域网 P2P 即时通讯，无需中心服务器。Windows 桌面版基于 Tauri 2 + Rust；macOS 同时提供 Tauri 版和原生 SwiftUI 版。各版本使用相同的发现、配对、加密和消息协议，可以互相通信。

## 下载 0.4.1

[前往 GitHub Releases 下载](https://github.com/JiangWanZhengChouYv/SwiftChat/releases/tag/v0.4.1)

- **Windows x64**：下载 `SwiftChat_0.4.1_x64-setup.exe`（推荐）或 `SwiftChat_0.4.1_x64_en-US.msi`。
- **macOS Apple Silicon**：下载 `SwiftChat-Mac-0.4.1-arm64.dmg`，打开后将 SwiftChat 拖入「应用程序」。原生版要求 macOS 26 或更新版本。

Windows 首次启动时，在防火墙提示中允许 SwiftChat 通过专用网络。若能发现设备但配对超时，可在 Windows 防火墙中放行 SwiftChat 的 TCP 入站端口；应用内提供复制 PowerShell 放行命令的提示。

## 功能

- UDP 局域网自动发现，支持多网卡与 10 组预设端口段。
- 6 位验证码配对；X25519 密钥交换与 AES-256-GCM 端到端加密。
- 私聊文字和文件传输；群聊邀请、成员管理、群消息和历史同步。
- 离线待发队列与密文中继；按目标维护中继者名单，设备上线后定向拉取和补发。
- 联系人、会话搜索、域历史、关系图、通知和本地存储管理。
- macOS 原生 SwiftUI 版使用 Liquid Glass 界面。

## 构建 Tauri 桌面版

要求 Node.js 22、Rust stable；Windows 构建需要 Visual Studio C++ Build Tools，macOS 构建需要 Xcode Command Line Tools。

```bash
npm ci
npm run dev
npm run build
```

GitHub Actions 在推送 `main` 或 `v*` tag 时构建 Windows x64（NSIS、MSI）与 macOS Apple Silicon（Tauri app、DMG）。推送版本 tag 后会自动创建或更新对应 Release 并上传构建资产。

## 构建原生 macOS 版

原生 SwiftUI 工程位于仓库根目录的 `swiftchat-macos/`：

```bash
cd swiftchat-macos
xcodegen generate
xcodebuild -project SwiftChatMac.xcodeproj -scheme SwiftChat \
  -configuration Release -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

原生 macOS 工程使用 macOS 26 SDK。Tauri 与原生版共用 `~/.swiftchat` 数据目录；Windows 数据保存在 `%APPDATA%\\.swiftchat`。

## 协议与网络

- 设备发现使用 UDP 广播，消息与文件使用 TCP 直连。
- 端口段位于动态端口范围：51660–51667、51880–51887、51990–51997、52660–52667、52880–52887、52990–52997、53660–53667、53880–53887、54660–54667、54880–54887。
- 中继设备只保存和转发密文；文件传输不经过中继。
- 需要双方处于可互通的局域网；跨公网 NAT 打洞尚未实现。
