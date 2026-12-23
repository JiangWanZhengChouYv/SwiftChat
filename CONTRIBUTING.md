# 参与闪聊开发

本仓库包含 Tauri 桌面端。请从 main 建立分支，每个拉取请求集中解决一个问题。构建方法见 [README](README.md)。

- 界面位于 dist/index.html。修改后用 node --check 检查提取的脚本，并核对元素 ID。
- Rust 核心位于 src-tauri/src。在 src-tauri 下运行 cargo check。涉及网络或文件路径时，请注明验证过的平台。
- 改动协议或本地数据格式时，说明旧客户端如何处理新增字段，以及升级后能否读取已有数据。
- 提交时写明复现步骤、改动和验证结果。截图请遮挡真实消息、设备 ID 和局域网地址。安全问题见 [SECURITY.md](SECURITY.md)。

请仅提交有权贡献的内容。提交贡献表示同意按本仓库的 [LICENSE](LICENSE) 授权该贡献。引入第三方代码时请保留原声明并更新依赖说明。
