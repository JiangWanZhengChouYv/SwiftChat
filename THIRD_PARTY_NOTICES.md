# 闪聊 Tauri 桌面端第三方组件

以下为当前锁文件中的直接依赖及其许可标识。各组件保留原作者的版权，适用各自的许可条款。

## MIT 或 Apache-2.0（二选一）

- Tauri 框架与构建工具：tauri 2.13.0、tauri-build 2.8.0、@tauri-apps/cli
- 系统集成：tauri-plugin-dialog 2.9.0、tauri-plugin-notification 2.8.1、tauri-plugin-single-instance 2.5.5（Windows）
- 数据处理：serde 1.0.229、serde_json 1.0.157、base64 0.22.1
- 系统接口与加密：libc 0.2.191、rand 0.8.8、aes-gcm 0.10.3、sha2 0.10.9、hkdf 0.12.4

## MIT

- rusqlite 0.32.1（SQLite 数据访问）
- tokio 1.54.1（异步运行时）

## BSD-3-Clause

- x25519-dalek 2.0.1（密钥协商）

完整依赖版本见 src-tauri/Cargo.lock 和 package-lock.json。以上为直接依赖索引，未收录间接依赖及各组件完整版权声明。具体条款见对应版本源码中的 LICENSE 和 NOTICE 文件。
