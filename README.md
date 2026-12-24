# SwiftChat（闪聊）

闪聊通过局域网直接传递消息和文件，无需中心消息服务器。Windows 使用 Tauri 2 和 Rust，macOS 另有独立的 SwiftUI 原生版。

## 0.5.0 升级准备

**双方都要升级**。旧好友的记录会保留，升级后首次通信前，请在两台设备上核对六位数字并分别确认。详见[升级、备份与恢复](UPGRADE-0.5.md)。

[查看已发布的安装包](https://github.com/JiangWanZhengChouYv/SwiftChat/releases)。选择相同协议版本的 Windows x64 和 macOS Apple Silicon 安装包。原生版需要 macOS 26 或更新版本。

如果能发现对方却无法连接，打开「设置 → 网络诊断」选择对方并检测。Windows 可在授权后为闪聊配置专用网络入站规则。macOS 可从诊断页前往系统设置检查本地网络权限。

## 功能

- Windows 点击窗口关闭按钮后在系统托盘继续运行。左键托盘图标或再次打开应用可恢复窗口，右键选择「退出闪聊」，或在设置 → 通用点击「退出闪聊」，可完全退出。

- UDP 局域网自动发现，支持多网卡与 10 组预设端口段。
- 添加好友时选择相同图案，双方核对六位数字。已验证好友上线自动重连，设备指纹变化后须重新核对。
- 私聊文字和文件传输；群聊邀请、成员管理、群消息和历史同步。
- 离线密文最多由好友和好友的好友两层代存。私聊区分待发送、已中继和已送达。
- 聊天记录默认永久保存，可在设置中改为按时间或每个会话的条数保留。
- 联系人、会话搜索、域历史、关系图、通知和本地存储管理。
- macOS 原生 SwiftUI 版使用 Liquid Glass 界面。

## 构建 Tauri 桌面版

要求 Node.js 22、Rust stable；Windows 构建需要 Visual Studio C++ Build Tools，macOS 构建需要 Xcode Command Line Tools。

```bash
npm ci
npm run dev
npm run build
```

GitHub Actions 在推送 `main` 时构建 Windows 与 macOS 的 Tauri 测试产物。`v0.5.0` 使用桌面发布流程，生成 Windows x64 NSIS 安装包、原生 macOS Apple Silicon DMG 和 SHA256 校验文件。

## 构建原生 macOS 版

原生 SwiftUI 工程独立维护。以下命令在包含 `swiftchat-macos/` 的工作区执行。

```bash
cd swiftchat-macos
xcodegen generate
xcodebuild -project SwiftChatMac.xcodeproj -scheme SwiftChat \
  -configuration Release -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

原生 macOS 工程使用 macOS 26 SDK。Tauri 与原生版共用 `~/.swiftchat` 数据目录；Windows 数据保存在 `%APPDATA%\.swiftchat`。

## 协议与网络

- 设备发现使用 UDP 广播，消息与文件使用 TCP 直连。
- 端口段位于动态端口范围：51660–51667、51880–51887、51990–51997、52660–52667、52880–52887、52990–52997、53660–53667、53880–53887、54660–54667、54880–54887。
- 中继设备只保存和转发密文；文件传输不经过中继。
- 需要双方处于可互通的局域网；跨公网 NAT 打洞尚未实现。

## 许可证

本仓库采用 [MIT + NO CLAUDE License（MITNC-1.0）](LICENSE)。该许可证允许商业使用，但对 Anthropic 及其他指定主体设有限制，具体范围见第 2 条。

[中文许可译文](LICENSE.zh-CN.md) · [名称与图标](TRADEMARK.md) · [第三方组件](THIRD_PARTY_NOTICES.md)

[隐私说明](PRIVACY.md) · [报告安全问题](SECURITY.md) · [贡献指南](CONTRIBUTING.md)

### 发布候选版

推送数字开头的候选标签（例如 `0.5-rc3`）会触发 Release Candidate 工作流。先将对应的说明写到 `.github/rc-notes/<标签>.md`，确认仓库内的 `swiftchat-macos/` 已同步原生代码。Windows 构建 NSIS，macOS 构建原生 arm64 DMG。两者完成后自动上传 SHA256 并创建预发布，不改变正式版 Latest。应用启动时从 GitHub 获取版本列表，也可在「关于闪聊」手动检查。候选版接收后续候选及正式版提示，正式版只提示正式更新。
