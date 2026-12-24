mod config;
mod diagnostics;
mod crypto;
mod runtime;
mod discovery;
mod groups;
mod settings;
mod transfer;

use discovery::{DiscoveryState, Peer};
use serde::Serialize;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use tauri::Manager;

use runtime::{DISCOVERY, SELF, STOP};

#[derive(Debug, Serialize)]
pub struct GroupInfo {
    pub index: usize,
    pub ports: Vec<u16>,
    pub free: usize,
}

#[derive(Debug, Serialize)]
pub struct Bootstrap {
    pub device_id: String,
    pub nick: String,
    pub peers: Vec<settings::PeerRecord>,
    pub save_dir: String,
}

#[tauri::command]
fn list_groups() -> Vec<GroupInfo> {
    config::PORT_RANGES.iter().enumerate().map(|(i, _)| {
        let ports = config::group_ports(i + 1).unwrap_or_default();
        let free = ports.iter().filter(|&&p| discovery::port_free(p)).count();
        GroupInfo { index: i + 1, ports, free }
    }).collect()
}

#[tauri::command]
async fn pick_group(prefer: Option<usize>) -> Result<GroupInfo, String> {
    tokio::task::spawn_blocking(move || {
        let (g, ports) = match prefer {
            Some(n) => {
                let usable = discovery::manual_group(n)
                    .ok_or_else(|| format!("第 {} 组端口全部被占用，请换一组", n))?;
                (n, usable)
            }
            None => discovery::auto_pick_group()
                .ok_or_else(|| "10 组端口段全部被占用，无法自动配置".to_string())?,
        };
        let free = ports.iter().filter(|&&p| discovery::port_free(p)).count();
        Ok(GroupInfo { index: g, ports, free })
    }).await.map_err(|e| e.to_string())?
}

#[tauri::command]
fn bootstrap() -> Bootstrap {
    let s = settings::load();
    Bootstrap {
        device_id: s.device_id.clone(),
        nick: s.nick.clone(),
        peers: s.peers.clone(),
        save_dir: s.save_dir.clone(),
    }
}

#[tauri::command]
fn get_settings() -> settings::Settings { settings::load() }

#[tauri::command]
fn save_settings(s: settings::Settings) -> Result<(), String> {
    settings::save(&s)?;
    transfer::state().lock().map_err(|e| e.to_string())?.nick = s.nick;
    Ok(())
}

#[tauri::command]
fn set_nick(nick: String) -> Result<(), String> {
    let mut s = settings::load();
    s.nick = nick;
    save_settings(s)
}

#[tauri::command]
fn remove_peer(peer_id: String) -> Result<(), String> {
    let mut s = settings::load();
    settings::remove_peer(&mut s, &peer_id);
    settings::save(&s)
}

/// 删除配对：只移除信任/好友记录，保留聊天记录；之后需重新输入验证码配对。
#[tauri::command]
fn unpair_peer(peer_id: String) -> Result<(), String> {
    let mut s = settings::load();
    s.peers.retain(|p| p.id != peer_id);
    settings::save(&s)
}

#[tauri::command]
fn trust_peer(peer_id: String, nick: String, ip: String, port: u16, trusted: bool) -> Result<(), String> {
    let mut s = settings::load();
    settings::upsert_peer(&mut s, settings::PeerRecord {
        id: peer_id, nick, ip, port, trusted, last_seen: settings::now_ms(),
    });
    settings::save(&s)
}

#[tauri::command]
fn identity_pattern(pattern: String) { crypto::set_pattern(pattern); }
#[tauri::command]
fn identity_status(id: String) -> String { crypto::status(&id) }
#[tauri::command]
fn identity_fingerprint(id: String) -> String { crypto::fingerprint(&id) }

#[tauri::command]
async fn start_discovery(id: String, nick: String, group: usize, port: u16, interval_ms: Option<u64>) -> Result<(), String> {
    // 幂等：相同配置已启动则直接返回，避免重复调用停掉广播线程
    if let Some((_, _, g, p)) = SELF.get() {
        if *g == group && *p == port {
            return Ok(());
        }
    }
    if let Some(stop) = STOP.get() {
        stop.store(true, Ordering::Relaxed);
    }
    let rank = settings::load().rank;
    let _ = runtime::start_discovery(id.clone(), nick.clone(), group, port, interval_ms.unwrap_or(1500), rank)
        .map_err(|e| format!("启动发现失败：{}", e))?;
    Ok(())
}

#[tauri::command]
fn stop_discovery() -> Result<(), String> {
    if let Some(stop) = STOP.get() {
        stop.store(true, Ordering::Relaxed);
    }
    Ok(())
}

#[tauri::command]
fn peers() -> Vec<Peer> {
    let mut out = runtime::visible_peers();
    out.sort_by(|a, b| b.seen.cmp(&a.seen));
    out
}

#[tauri::command]
fn myself() -> Option<(String, String, usize, u16)> {
    let mut me = SELF.get()?.clone();
    me.1 = transfer::current_nick(&me.1);
    Some(me)
}

#[tauri::command]
fn release_tag() -> &'static str {
    option_env!("SWIFTCHAT_RELEASE").unwrap_or("0.5rc3-pre")
}

#[tauri::command]
fn open_releases(tag: String) -> Result<(), String> {
    let mut url = String::from("https://github.com/JiangWanZhengChouYv/SwiftChat/releases");
    if !tag.is_empty() {
        if tag.len() > 48 || !tag.starts_with(|c: char| c.is_ascii_digit() || c == 'v')
            || !tag.bytes().all(|b| b.is_ascii_digit() || b"v.rc-".contains(&b)) {
            return Err("无效版本".into());
        }
        url.push_str("/tag/");
        url.push_str(&tag);
    }
    #[cfg(target_os = "windows")]
    let opener = "explorer.exe";
    #[cfg(target_os = "macos")]
    let opener = "open";
    #[cfg(not(any(target_os = "windows",target_os = "macos")))]
    let opener = "xdg-open";
    std::process::Command::new(opener).arg(url).spawn().map(|_| ()).map_err(|e| e.to_string())
}

#[tauri::command]
fn about_documents() -> [&'static str; 4] {
    [
        include_str!("../../LICENSE.zh-CN.md"),
        include_str!("../../LICENSE"),
        include_str!("../../PRIVACY.md"),
        include_str!("../../THIRD_PARTY_NOTICES.md"),
    ]
}

/// 本机局域网 IPv4。
#[tauri::command]
fn local_ip() -> String { local_ip_impl() }

/// 遍历网卡取真实 LAN 地址，跳过回环、点对点隧道（VPN/代理 utun）和 169.254 链路本地地址。
/// 不能用 UDP connect 探测出口：开了代理 TUN 时会被路由到隧道拿到 198.18.x.x 假地址。
#[cfg(unix)]
fn local_ip_impl() -> String {
    let mut best: Option<(u8, String)> = None;
    unsafe {
        let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut ifap) == 0 {
            let mut cur = ifap;
            while !cur.is_null() {
                let ifa = &*cur;
                cur = ifa.ifa_next;
                if ifa.ifa_addr.is_null() { continue; }
                let sa = &*ifa.ifa_addr;
                if sa.sa_family as i32 != libc::AF_INET { continue; }
                let flags = ifa.ifa_flags as i32;
                if flags & libc::IFF_UP == 0 || flags & libc::IFF_LOOPBACK != 0 || flags & libc::IFF_POINTOPOINT != 0 { continue; }
                let name = std::ffi::CStr::from_ptr(ifa.ifa_name).to_string_lossy().to_string();
                if name.starts_with("utun") || name.starts_with("ppp") || name.starts_with("ipsec")
                    || name.starts_with("awdl") || name.starts_with("llw") || name.starts_with("gif")
                    || name.starts_with("stf") || name.starts_with("anpi") {
                    continue;
                }
                let sin = &*(ifa.ifa_addr as *const libc::sockaddr_in);
                let ip = std::net::Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
                let s = ip.to_string();
                if s == "0.0.0.0" || s.starts_with("169.254.") || s.starts_with("127.") { continue; }
                // 代理 TUN 常用 198.18.0.0/15 假地址段
                if s.starts_with("198.18.") || s.starts_with("198.19.") { continue; }
                let pri: u8 = if name == "en0" { 0 } else if name.starts_with("en") { 1 } else { 2 };
                if best.as_ref().map_or(true, |(p, _)| pri < *p) { best = Some((pri, s)); }
            }
            libc::freeifaddrs(ifap);
        }
    }
    if let Some((_, ip)) = best { return ip; }
    "127.0.0.1".to_string()
}

/// Windows：没有 getifaddrs，退回 UDP connect 探测并过滤代理假地址段。
#[cfg(not(unix))]
fn local_ip_impl() -> String {
    use std::net::UdpSocket;
    if let Ok(s) = UdpSocket::bind("0.0.0.0:0") {
        if s.connect("8.8.8.8:80").is_ok() {
            if let Ok(a) = s.local_addr() {
                if let std::net::IpAddr::V4(v) = a.ip() {
                    let ip = v.to_string();
                    if !ip.starts_with("198.18.") && !ip.starts_with("198.19.") && !ip.starts_with("169.254.") {
                        return ip;
                    }
                }
            }
        }
    }
    "127.0.0.1".to_string()
}

#[tauri::command]
fn download_dir() -> String {
    std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME"))
        .map(|h| format!("{}/Downloads", h))
        .unwrap_or_else(|_| "downloads".to_string())
}

#[tauri::command]
fn start_receive(port: u16, save_dir: String, nick: String, device_id: String) -> Result<String, String> {
    transfer::start_receiver(port, save_dir, nick, device_id)
}

#[tauri::command]
async fn pair_request(peer_ip: String, peer_port: u16, peer_id: String, peer_nick: String)
    -> Result<String, String>
{
    tokio::task::spawn_blocking(move || transfer::pair_request(peer_ip, peer_port, peer_id, peer_nick))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn send_files(peer_ip: String, peer_port: u16, peer_id: String, peer_nick: String,
              paths: Vec<String>, text: Option<String>) -> Result<(), String> {
    tokio::task::spawn_blocking(move || transfer::send(peer_ip, peer_port, peer_id, peer_nick, paths, text))
        .await.map_err(|e| e.to_string())?
}

#[tauri::command]
fn respond_request(key: String, accept: bool, remember: bool) -> Result<(), String> {
    transfer::decide(key, accept, remember)
}

#[derive(Serialize)]
struct Feed {
    items: Vec<transfer::Item>,
    pending: Vec<transfer::Pending>,
    inbox: Vec<transfer::ChatMsg>,
    pair_results: Vec<transfer::PairResult>,
}

#[tauri::command]
fn feed() -> Feed {
    let s = transfer::state();
    let g = match s.lock() {
        Ok(v) => v,
        Err(_) => return Feed {
            items: Vec::new(), pending: Vec::new(), inbox: Vec::new(), pair_results: Vec::new()
        },
    };
    Feed {
        items: g.items.clone(),
        pending: g.pending.clone(),
        inbox: g.inbox.clone(),
        pair_results: g.pair_results.clone(),
    }
}

/// 取走配对结果（消费型，避免重复处理）。
#[tauri::command]
fn take_pair_results() -> Vec<transfer::PairResult> {
    let s = transfer::state();
    let mut g = match s.lock() { Ok(v) => v, Err(_) => return Vec::new() };
    let out = g.pair_results.clone();
    g.pair_results.clear();
    out
}

#[tauri::command]
fn take_inbox() -> Vec<transfer::ChatMsg> {
    let s = transfer::state();
    let mut g = match s.lock() { Ok(v) => v, Err(_) => return Vec::new() };
    let out = g.inbox.clone();
    g.inbox.clear();
    out
}

#[tauri::command]
async fn chat_history(peer_id: String, before: Option<i64>, limit: Option<usize>) -> Vec<serde_json::Value> {
    settings::chat_page(&peer_id, before, limit.unwrap_or(50))
}

#[tauri::command]
fn clear_items() -> Result<(), String> {
    let s = transfer::state();
    let mut g = s.lock().map_err(|e| e.to_string())?;
    g.items.clear();
    Ok(())
}

/// 打开系统文件选择器，返回真实路径（WebView 的 File 对象拿不到路径）。
#[tauri::command]
async fn pick_files(app: tauri::AppHandle) -> Vec<String> {
    use tauri_plugin_dialog::DialogExt;
    tokio::task::spawn_blocking(move || {
        // 不设扩展名过滤器：macOS 上 "*" 不是合法扩展名，会把所有文件置灰
        app.dialog()
            .file()
            .blocking_pick_files()
            .map(|list| list.into_iter()
                .filter_map(|f| f.into_path().ok())
                .map(|p| p.to_string_lossy().to_string())
                .collect())
            .unwrap_or_default()
    })
    .await
    .unwrap_or_default()
}

/// 会话摘要：每个已配对设备的最后一条消息，供左侧列表使用。
#[derive(Serialize)]
struct Conv {
    peer_id: String,
    nick: String,
    last_text: String,
    last_ts: u64,
    last_kind: String,
}

#[tauri::command]
async fn conversations() -> Vec<Conv> {
    let s = settings::load();
    let last_rows = settings::summaries(&s.peers.iter().map(|p| p.id.as_str()).collect::<Vec<_>>());
    let mut out: Vec<Conv> = s.peers.iter().enumerate().map(|(i,p)| {
        let last = last_rows.get(i).and_then(Option::as_ref);
        let (text, ts, kind) = match last {
            Some(m) => {
                let k = m["type"].as_str().unwrap_or("msg").to_string();
                let t = if k == "file" {
                    format!("[文件] {}", m["name"].as_str().unwrap_or(""))
                } else {
                    m["text"].as_str().unwrap_or("").to_string()
                };
                (t, m["ts"].as_u64().unwrap_or(0), k)
            }
            None => (String::new(), 0, String::new()),
        };
        Conv { peer_id: p.id.clone(), nick: p.nick.clone(), last_text: text, last_ts: ts, last_kind: kind }
    }).collect();
    out.sort_by(|a, b| b.last_ts.cmp(&a.last_ts));
    out
}

/// 发送系统通知（窗口不在前台时由前端调用）。
#[tauri::command]
fn notify(app: tauri::AppHandle, title: String, body: String) {
    use tauri_plugin_notification::NotificationExt;
    let _ = app.notification().builder().title(title).body(body).show();
}

/// 全局 AppHandle，供后台线程发通知使用。
static APP: OnceLock<tauri::AppHandle> = OnceLock::new();

/// 当前打开的会话，避免给正在看的会话发通知。
static ACTIVE_PEER: OnceLock<Mutex<String>> = OnceLock::new();

#[tauri::command]
fn set_active_peer(peer_id: String) {
    let m = ACTIVE_PEER.get_or_init(|| Mutex::new(String::new()));
    if let Ok(mut g) = m.lock() { *g = peer_id; }
}

/// 后台收到消息时直接发通知，不依赖前端轮询（窗口隐藏后前端定时器会被节流）。
/// 诊断日志
fn nlog(msg: &str) {
    use std::io::Write;
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true).append(true).open("/tmp/swiftchat-notify.log")
    {
        let _ = writeln!(f, "{} {}", settings::now_ms(), msg);
    }
}

/// 窗口是否在前台，由 WindowEvent::Focused 维护（比 is_focused() 可靠）。
static WINDOW_FOCUSED: AtomicBool = AtomicBool::new(true);

/// 提供给 transfer 模块的入口：统一走平台注册的实现。
pub fn notify_background(peer_id: &str, title: &str, body: &str) {
    runtime::notify(peer_id, title, body);
}

/// 桌面端通知实现（由 setup 注册到 runtime）。
fn tauri_notify_impl(peer_id: &str, title: &str, body: &str) {
    let app = match APP.get() { Some(a) => a, None => { nlog("APP 未初始化"); return } };
    let focused = WINDOW_FOCUSED.load(Ordering::Relaxed);
    let visible = app
        .get_webview_window("main")
        .and_then(|w| w.is_visible().ok())
        .unwrap_or(false);
    let active = ACTIVE_PEER.get()
        .and_then(|m| m.lock().ok().map(|g| g.clone()))
        .unwrap_or_default();
    nlog(&format!("收到消息 peer={} focused={} visible={} active={:?}", peer_id, focused, visible, active));

    // 窗口在前台且正在看这个会话：只显示未读红点，不打扰
    if focused && visible && active == peer_id {
        nlog("跳过：正在查看该会话");
        return;
    }
    use tauri_plugin_notification::NotificationExt;
    nlog(&format!("通知内容 title={:?} body={:?}", title, body));
    match app.notification().builder().title(title).body(body).show() {
        Ok(_) => nlog("已发送通知"),
        Err(e) => nlog(&format!("通知发送失败: {}", e)),
    }
}

/// 当前平台标识，供前端做平台相关提示。
#[tauri::command]
fn platform() -> String {
    std::env::consts::OS.to_string()
}

/// 打开系统隐私设置中的「本地网络」面板（仅 macOS 有意义）。
#[tauri::command]
fn open_privacy_settings() -> Result<(), String> {
    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("open")
            .arg("x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
            .spawn()
            .map_err(|e| e.to_string())?;
        return Ok(());
    }
    #[cfg(not(target_os = "macos"))]
    { Err("仅 macOS 支持".to_string()) }
}

/// 通知权限是否已授予。
#[tauri::command]
fn notification_granted(app: tauri::AppHandle) -> bool {
    use tauri_plugin_notification::NotificationExt;
    app.notification()
        .permission_state()
        .map(|s| matches!(s, tauri_plugin_notification::PermissionState::Granted))
        .unwrap_or(false)
}

/// 请求通知权限；系统未弹过会弹授权框，已拒绝过则打开系统设置。
#[tauri::command]
fn request_notification(app: tauri::AppHandle) -> Result<bool, String> {
    use tauri_plugin_notification::NotificationExt;
    let state = app.notification().request_permission().map_err(|e| e.to_string())?;
    let granted = matches!(state, tauri_plugin_notification::PermissionState::Granted);
    if !granted {
        #[cfg(target_os = "macos")]
        {
            let _ = std::process::Command::new("open")
                .arg("x-apple.systempreferences:com.apple.Notifications-Settings.extension")
                .spawn();
        }
    }
    Ok(granted)
}


// ==================== 群组命令 ====================

#[derive(Serialize)]
struct GroupSummary {
    #[serde(flatten)]
    group: groups::Group,
    last_text: String,
    last_ts: u64,
}

#[tauri::command]
async fn group_list() -> Vec<GroupSummary> {
    let mut list = groups::load_groups();
    let my_id = settings::load().device_id;
    let mut changed = false;
    // 旧群补生成密钥
    for g in list.iter_mut() {
        if g.key.is_empty() && g.owner_id == my_id {
            g.key = groups::gen_group_key();
            changed = true;
        }
    }
    if changed { let _ = groups::save_groups(&list); }
    let rows = settings::summaries(&list.iter().map(|g| g.id.as_str()).collect::<Vec<_>>());
    list.into_iter().enumerate().map(|(i, group)| {
        let last = rows.get(i).and_then(Option::as_ref);
        let last_text = last.and_then(|m| m["text"].as_str()).unwrap_or_default().to_owned();
        let last_ts = last.and_then(|m| m["ts"].as_u64()).unwrap_or(group.created_at);
        GroupSummary { group, last_text, last_ts }
    }).collect()
}

#[tauri::command]
fn group_create(name: String, visibility: String, restrict_dm: bool) -> Result<groups::Group, String> {
    let s = settings::load();
    let my_port = SELF.get().map(|x| x.3).unwrap_or(0);
    let my_ip = local_ip();
    groups::create(name, s.device_id, s.nick, my_ip, my_port, visibility, restrict_dm)
}

#[tauri::command]
async fn group_invite(group_id: String, peer_ip: String, peer_port: u16, peer_id: String, peer_nick: String)
    -> Result<bool, String>
{
    let r = tokio::task::spawn_blocking(move || {
        transfer::invite_to_group(group_id, peer_ip, peer_port, peer_id)
    }).await.map_err(|e| e.to_string())??;
    if r["ok"].as_bool().unwrap_or(false) {
        // 邀请成功，把对方记入成员
        let gid = r["group_id"].as_str().map(|s| s.to_string()).unwrap_or_default();
        let _ = gid;
        Ok(true)
    } else { Ok(false) }
}

#[tauri::command]
async fn group_add_member(group_id: String, id: String, nick: String, ip: String, port: u16) -> Result<(), String> {
    let gid = group_id.clone();
    transfer::add_group_member(group_id, id, nick, ip, port)?;
    // 通知其他成员更新成员表
    let _ = tokio::task::spawn_blocking(move || transfer::broadcast_members(gid)).await;
    Ok(())
}

#[tauri::command]
async fn group_send(group_id: String, text: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || transfer::send_group_msg(group_id, text))
        .await.map_err(|e| e.to_string())?
}

#[tauri::command]
async fn group_sync(group_id: String) -> Result<usize, String> {
    tokio::task::spawn_blocking(move || transfer::sync_group(group_id))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn group_history(group_id: String, before: Option<i64>, limit: Option<usize>) -> Vec<serde_json::Value> {
    settings::chat_page(&group_id, before, limit.unwrap_or(50))
}

#[tauri::command]
fn group_remove_member(group_id: String, member_id: String) -> Result<(), String> {
    groups::remove_member(&group_id, &member_id)?;
    Ok(())
}

#[tauri::command]
fn group_dissolve(group_id: String) -> Result<(), String> {
    groups::remove(&group_id)
}

#[tauri::command]
async fn flush_outbox(peer_id: String, ip: String, port: u16) -> Result<usize, String> {
    tokio::task::spawn_blocking(move || transfer::flush_outbox(peer_id, ip, port))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command]
fn outbox_count() -> usize { transfer::outbox_count() }

#[tauri::command]
fn has_key(peer_id: String) -> bool { crypto::has_key(&peer_id) }

/// 前端错误落盘，便于排查界面问题。
#[tauri::command]
fn log_error(msg: String) {
    use std::io::Write;
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true).append(true)
        .open(settings::base_dir().join("frontend_error.log"))
    {
        let _ = writeln!(f, "{} {}", settings::now_ms(), msg);
    }
}

#[tauri::command]
fn files_size(paths: Vec<String>) -> u64 {
    paths.iter()
        .filter_map(|p| std::fs::metadata(p).ok().map(|m| m.len()))
        .sum()
}

#[tauri::command]
fn group_shares(group_id: String, peer_id: String) -> bool {
    groups::get(&group_id)
        .map(|g| g.members.iter().any(|m| m.id == peer_id))
        .unwrap_or(false)
}


#[derive(Serialize)]
struct Contact {
    id: String,
    nick: String,
    online: bool,
    ip: String,
    port: u16,
    domain: String,
    domain_name: String,
    last_seen: u64,
}

/// 当前所在域的标识（本地 IP 前三段）。
fn current_domain() -> String {
    let ip = local_ip();
    let parts: Vec<&str> = ip.split('.').collect();
    if parts.len() == 4 { format!("{}.{}.{}", parts[0], parts[1], parts[2]) } else { String::new() }
}

/// 记录某联系人出现在当前域（供「活跃域」展示）。
fn touch_contact_domain(peer_id: &str) {
    if peer_id.is_empty() { return; }
    let dom = current_domain();
    if dom.is_empty() { return; }
    let mut s = settings::load();
    let meta = s.contacts_meta.entry(peer_id.to_string()).or_default();
    if meta.domain != dom { meta.domain = dom; }
    meta.last_seen = settings::now_ms();
    let _ = settings::save(&s);
}

/// 把当前在线设备记入当前域的档案（发现即记账）。
fn touch_domain_history() {
    let online = peers();
    let dom = current_domain();
    if dom.is_empty() { return; }
    let mut st = settings::load();
    let now = settings::now_ms();
    let mut changed = false;
    for p in &online {
        let meta = st.contacts_meta.entry(p.id.clone()).or_default();
        if meta.domain != dom { meta.domain = dom.clone(); changed = true; }
        meta.last_seen = now;
        changed = true;
    }
    // 即使当前域没有在线设备也记录：换到新网段后域列表立即出现新域并标为「当前」
    let rec = st.domain_history.entry(dom.clone()).or_default();
    if rec.first_seen == 0 { rec.first_seen = now; changed = true; }
    if now > rec.last_seen + 30_000 || rec.last_seen > now { rec.last_seen = now; changed = true; }
    for p in &online {
        if !rec.peers.contains(&p.id) { rec.peers.push(p.id.clone()); changed = true; }
    }
    if changed { let _ = settings::save(&st); }
}

#[tauri::command]
fn contacts() -> Vec<Contact> {
    touch_domain_history();
    let online = peers();
    let s = settings::load();
    let mut out: Vec<Contact> = s.peers.iter().map(|p| {
        let on = online.iter().find(|x| x.id == p.id);
        let meta = s.contacts_meta.get(&p.id).cloned().unwrap_or_default();
        let dom = if let Some(o) = on { current_domain() } else { meta.domain.clone() };
        Contact {
            id: p.id.clone(),
            nick: p.nick.clone(),
            online: on.is_some(),
            ip: on.map(|x| x.ip.clone()).unwrap_or_default(),
            port: on.map(|x| x.port).unwrap_or(0),
            domain_name: s.domains.get(&dom).cloned().unwrap_or_default(),
            domain: dom,
            last_seen: meta.last_seen,
        }
    }).collect();
    out.sort_by(|a, b| b.online.cmp(&a.online).then(b.last_seen.cmp(&a.last_seen)));
    out
}

#[derive(Serialize)]
struct DomainPeer {
    id: String,
    nick: String,
    online: bool,
    last_seen: u64,
}

#[derive(Serialize)]
struct DomainView {
    id: String,
    name: String,
    custom: bool,
    peers: Vec<DomainPeer>,
    first_seen: u64,
    last_seen: u64,
    is_current: bool,
}

/// 所有进过的域及其中见过的人。
#[tauri::command]
fn domains() -> Vec<DomainView> {
    touch_domain_history();
    let s = settings::load();
    let online = peers();
    let cur = current_domain();
    let my_id = s.device_id.clone();
    let my_nick = s.nick.clone();
    let now = settings::now_ms();
    // 返回前把当前在线设备合并进当前域，避免记账时机导致人数偏少
    let mut hist = s.domain_history.clone();
    if !cur.is_empty() && !online.is_empty() {
        let rec = hist.entry(cur.clone()).or_default();
        if rec.last_seen == 0 { rec.last_seen = now; }
        for p in &online {
            if !rec.peers.contains(&p.id) { rec.peers.push(p.id.clone()); }
        }
    }
    let mut out: Vec<DomainView> = hist.iter().map(|(id, rec)| {
        // 域成员包含自己；昵称优先取发现列表（未配对也能显示）
        let mut ps: Vec<DomainPeer> = Vec::new();
        ps.push(DomainPeer {
            id: my_id.clone(), nick: my_nick.clone(), online: true, last_seen: now,
        });
        for pid in rec.peers.iter().filter(|p| **p != my_id) {
            let on = online.iter().find(|x| &x.id == pid);
            let nick = on.map(|x| x.nick.clone())
                .or_else(|| s.peers.iter().find(|p| &p.id == pid).map(|p| p.nick.clone()))
                .or_else(|| s.contacts_meta.get(pid).map(|m| m.nick.clone()).filter(|n| !n.is_empty()))
                .unwrap_or_else(|| {
                    if pid.len() > 10 { format!("{}…", &pid[..10]) } else { pid.clone() }
                });
            ps.push(DomainPeer {
                id: pid.clone(),
                nick,
                online: on.is_some(),
                last_seen: s.contacts_meta.get(pid).map(|m| m.last_seen).unwrap_or(0),
            });
        }
        ps.sort_by(|a, b| b.online.cmp(&a.online).then(b.last_seen.cmp(&a.last_seen)));
        let custom = s.domains.get(id).cloned().unwrap_or_default();
        DomainView {
            id: id.clone(),
            name: if custom.is_empty() { id.clone() } else { custom.clone() },
            custom: !custom.is_empty(),
            peers: ps,
            first_seen: rec.first_seen,
            last_seen: rec.last_seen,
            is_current: *id == cur,
        }
    }).collect();
    out.sort_by(|a, b| b.is_current.cmp(&a.is_current).then(b.last_seen.cmp(&a.last_seen)));
    out
}

#[tauri::command]
fn rename_domain(domain: String, name: String) -> Result<(), String> {
    let mut s = settings::load();
    if name.trim().is_empty() { s.domains.remove(&domain); } else { s.domains.insert(domain, name.trim().to_string()); }
    settings::save(&s)
}

/// 在线设备 (id, ip, port)，供全量同步使用。
pub fn peers_for_sync() -> Vec<(String, String, u16)> {
    runtime::peers_for_sync()
}

#[tauri::command]
async fn full_sync() -> Result<usize, String> {
    tokio::task::spawn_blocking(transfer::full_sync)
        .await
        .map_err(|e| e.to_string())?
}


// ==================== 存储明细 ====================

#[derive(Serialize)]
struct StorageItem {
    kind: String,   // dm | group | relay
    id: String,
    name: String,
    size: u64,
    count: usize,
    detail: String,
}

#[derive(Serialize)]
struct StorageInfo {
    total: u64,
    items: Vec<StorageItem>,
}

#[tauri::command]
async fn storage_info() -> StorageInfo {
    let base = settings::base_dir();

    let groups = groups::load_groups();
    let s = settings::load();
    let mut items = Vec::new();
    let mut total = 0u64;

    let nick_of = |id: &str| -> String {
        let peer = s.peers.iter().find(|p| p.id == id);
        [peer.map(|p| p.nick.as_str()), s.contacts_meta.get(id).map(|m| m.nick.as_str())]
            .into_iter().flatten()
            .find(|&name| !name.is_empty() && name != id && !(name.starts_with("dev-") && id.starts_with(name)))
            .map(str::to_owned)
            .unwrap_or_else(|| {
                let suffix = id.chars().skip(id.chars().count().saturating_sub(4)).collect::<String>();
                format!("未知设备 {suffix}")
            })
    };

    // 聊天记录
    for (id,size,count) in settings::chat_stats() {
            let (kind, name, detail) = if let Some(g) = groups.iter().find(|g| g.id == id) {
                ("group".to_string(), g.name.clone(),
                 format!("群聊 · {} 人", g.members.len()))
            } else {
                ("dm".to_string(), nick_of(&id), "私聊".to_string())
            };
            total += size;
            items.push(StorageItem { kind, id, name, size, count, detail });
    }

    // 中继缓存：按「发送者 → 接收者」分组
    let relay_path = base.join("relay_store.json");
    if let Ok(raw) = std::fs::read_to_string(&relay_path) {
        if let Ok(arr) = serde_json::from_str::<Vec<serde_json::Value>>(&raw) {
            let mut map: std::collections::HashMap<(String, String), (usize, u64)> =
                std::collections::HashMap::new();
            for it in &arr {
                let from = it["from_id"].as_str().unwrap_or("").to_string();
                let to = it["to"].as_str().unwrap_or("").to_string();
                let sz = it["cipher"].as_str().map(|c| c.len() as u64).unwrap_or(0);
                let ent = map.entry((from, to)).or_insert((0, 0));
                ent.0 += 1;
                ent.1 += sz;
            }
            for ((from, to), (cnt, sz)) in map {
                let name = format!("{} → {}", nick_of(&from), nick_of(&to));
                total += sz;
                items.push(StorageItem {
                    kind: "relay".into(),
                    id: format!("{}>{}", from, to),
                    name,
                    size: sz,
                    count: cnt,
                    detail: format!("{} 发给 {}", nick_of(&from), nick_of(&to)),
                });
            }
        }
    }

    items.sort_by(|a, b| b.size.cmp(&a.size));
    StorageInfo { total, items }
}

#[derive(Serialize)]
struct GraphNode {
    id: String,
    nick: String,
    kind: String,   // self | peer | online
    online: bool,
}

#[derive(Serialize)]
struct GraphEdge {
    from: String,
    to: String,
    kind: String,   // friend | domain | relay
    count: usize,
}

/// 关系图：节点 + 边，用于展示域内的连接与消息流向。
#[tauri::command]
fn graph_data() -> serde_json::Value {
    let s = settings::load();
    let online = peers();
    let mut nodes: Vec<GraphNode> = Vec::new();
    let mut edges: Vec<GraphEdge> = Vec::new();

    nodes.push(GraphNode {
        id: s.device_id.clone(), nick: s.nick.clone(), kind: "self".into(), online: true,
    });

    // 好友（已配对）：只认本机自己的信任列表
    let trusted_ids: std::collections::HashSet<String> = s.peers.iter()
        .filter(|p| p.trusted).map(|p| p.id.clone()).collect();
    for p in s.peers.iter().filter(|p| p.trusted) {
        if p.id == s.device_id { continue; }
        let on = online.iter().any(|x| x.id == p.id);
        let nick = if !p.nick.is_empty() { p.nick.clone() }
            else { s.contacts_meta.get(&p.id).map(|m| m.nick.clone()).filter(|n| !n.is_empty()).unwrap_or_else(|| p.id.clone()) };
        nodes.push(GraphNode { id: p.id.clone(), nick, kind: "peer".into(), online: on });
        edges.push(GraphEdge {
            from: s.device_id.clone(), to: p.id.clone(),
            kind: "friend".into(), count: 0,
        });
    }

    // 同域但未配对（只出现在发现列表或未信任的记录里）→ 浅色虚线
    for p in &online {
        if p.id == s.device_id || trusted_ids.contains(&p.id) { continue; }
        nodes.push(GraphNode { id: p.id.clone(), nick: p.nick.clone(), kind: "online".into(), online: true });
        edges.push(GraphEdge {
            from: s.device_id.clone(), to: p.id.clone(),
            kind: "domain".into(), count: 0,
        });
    }

    // 只显示与本机有关的代收路径，不将广播声明当成好友关系。
    let discovered = runtime::peers();
    let mut ids: std::collections::HashSet<_> = nodes.iter().map(|n| n.id.clone()).collect();
    let mut route = |holder: &str, target: &str, count: usize| {
        if target.is_empty() || holder == target { return; }
        for id in [holder, target] {
            if !ids.insert(id.to_owned()) { continue; }
            let peer = discovered.iter().find(|p| p.id == id);
            let nick = peer.map(|p| p.nick.clone())
                .or_else(|| s.contacts_meta.get(id).map(|m| m.nick.clone()))
                .filter(|n| !n.is_empty())
                .unwrap_or_else(|| format!("设备 {}", id.chars().skip(id.chars().count().saturating_sub(4)).collect::<String>()));
            nodes.push(GraphNode { id: id.into(), nick, kind: "relay".into(), online: peer.is_some() });
        }
        edges.push(GraphEdge { from: holder.into(), to: target.into(), kind: "relay".into(), count });
    };
    for p in discovered.iter().filter(|p| p.v == 2 && p.id != s.device_id) {
        let mut seen = std::collections::HashSet::new();
        for target in &p.relays {
            if seen.insert(target) && (target == &s.device_id ||
                (trusted_ids.contains(&p.id) && trusted_ids.contains(target))) {
                route(&p.id, target, 0);
            }
        }
    }
    for (target, count) in transfer::relay_counts() {
        route(&s.device_id, &target, count);
    }

    serde_json::json!({"nodes": nodes, "edges": edges})
}

/// 清理某个会话的历史（保留会话本身）。
#[tauri::command]
async fn clear_chat_history(id: String) -> Result<(), String> {
    settings::clear_chat(&id)
}

#[tauri::command]
async fn get_retention() -> serde_json::Value { settings::retention() }

#[tauri::command]
async fn set_retention(mode: String, value: i64) -> Result<(), String> {
    settings::set_retention(&mode, value)
}

/// 清空中继缓存。
#[tauri::command]
fn clear_relay_cache() -> Result<(), String> {
    let p = settings::base_dir().join("relay_store.json");
    std::fs::write(p, "[]").map_err(|e| e.to_string())
}

/// 用已有数据（群成员、中继缓存、好友列表）补齐历史设备的昵称。
fn backfill_nick_history() {
    for g in groups::load_groups() {
        for m in &g.members { settings::remember_peer_nick(&m.id, &m.nick); }
    }
    let base = settings::base_dir();
    if let Ok(raw) = std::fs::read_to_string(base.join("relay_store.json")) {
        if let Ok(arr) = serde_json::from_str::<Vec<serde_json::Value>>(&raw) {
            for it in &arr {
                settings::remember_peer_nick(
                    it["from_id"].as_str().unwrap_or(""),
                    it["from_nick"].as_str().unwrap_or(""),
                );
            }
        }
    }
    for p in settings::load().peers {
        settings::remember_peer_nick(&p.id, &p.nick);
    }
}

#[tauri::command]
fn quit_app(app: tauri::AppHandle) {
    app.exit(0);
}

#[cfg(windows)]
fn restore_main(app: &tauri::AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.show();
        let _ = window.unminimize();
        let _ = window.set_focus();
    }
}

#[cfg(windows)]
fn install_tray(app: &tauri::App) -> tauri::Result<()> {
    use tauri::menu::{Menu, MenuItem};
    use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
    let show = MenuItem::with_id(app, "show", "打开闪聊", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, "quit", "退出闪聊", true, None::<&str>)?;
    let menu = Menu::with_items(app, &[&show, &quit])?;
    let tray = TrayIconBuilder::with_id("swiftchat")
        .icon(tauri::image::Image::from_bytes(include_bytes!("../icons/icon.png"))?)
        .tooltip("闪聊 SwiftChat")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| match event.id.as_ref() {
            "show" => restore_main(app),
            "quit" => app.exit(0),
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            if matches!(event, TrayIconEvent::Click {
                button: MouseButton::Left, button_state: MouseButtonState::Up, ..
            }) {
                restore_main(tray.app_handle());
            }
        })
        .build(app)?;
    app.manage(tray);
    Ok(())
}

pub fn run() {
    let builder = tauri::Builder::default();
    #[cfg(windows)]
    let builder = if std::env::var_os("SWIFTSEND_INSTANCE").is_none()
        && std::env::var_os("SWIFTCHAT_DATA_DIR").is_none() {
        builder.plugin(tauri_plugin_single_instance::init(|app, _, _| restore_main(app)))
    } else { builder };
    builder
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_notification::init())
        .setup(|app| {
            #[cfg(windows)]
            install_tray(app)?;
            let _ = APP.set(app.handle().clone());
            // 首次启动生成长期密钥对
            let _ = crypto::load_keys();
            backfill_nick_history();
            // 注册桌面端通知实现
            runtime::set_notify(Box::new(|peer_id, title, body| {
                tauri_notify_impl(peer_id, title, body);
            }));
            // 后台巡检：补公钥 + 定期全量对账（每人都是数据节点）
            std::thread::spawn(|| {
                std::thread::sleep(std::time::Duration::from_secs(10));
                loop {
                    for p in peers() {
                        if p.rank == 0 { continue; }
                        if crypto::has_key(&p.id) { continue; }
                        let _ = transfer::flush_outbox(p.id.clone(), p.ip.clone(), p.port);
                    }
                    // 全量同步：群消息 + 中继密文
                    let _ = transfer::full_sync();
                    // 群主定期广播成员表，让新成员尽快被所有成员知晓
                    let my_id = settings::load().device_id;
                    for g in groups::load_groups() {
                        if g.owner_id == my_id {
                            let _ = transfer::broadcast_members(g.id.clone());
                        }
                    }
                    std::thread::sleep(std::time::Duration::from_secs(300));
                }
            });
            // 离线待发队列：收件人在线且有待发消息时每 3 秒尝试补发一次，不必等 300 秒巡检
            std::thread::spawn(|| {
                std::thread::sleep(std::time::Duration::from_secs(2));
                loop {
                    for p in peers() {
                        if transfer::outbox_has(&p.id) {
                            let _ = transfer::flush_outbox(p.id.clone(), p.ip.clone(), p.port);
                        }
                    }
                    std::thread::sleep(std::time::Duration::from_secs(3));
                }
            });
            Ok(())
        })
        .on_window_event(|window, event| {
            // 维护窗口焦点状态，供通知判断使用
            if let tauri::WindowEvent::Focused(f) = event {
                WINDOW_FOCUSED.store(*f, Ordering::Relaxed);
            }
            // macOS 从 Dock 恢复，Windows 从托盘或再次启动恢复。
            #[cfg(any(target_os = "macos", windows))]
            if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                // 隐藏成功才阻止关闭；失败则按正常关闭处理，避免窗口关不掉
                if window.label() == "main" && window.hide().is_ok() {
                    WINDOW_FOCUSED.store(false, Ordering::Relaxed);
                    api.prevent_close();
                }
            }
            #[cfg(not(target_os = "macos"))]
            let _ = window;
        })
        .invoke_handler(tauri::generate_handler![
            quit_app,
            identity_pattern, identity_status, identity_fingerprint,
            diagnostics::run_diagnostics, diagnostics::repair_network,
            release_tag,
            open_releases,
            about_documents,
            list_groups,
            pick_group,
            bootstrap,
            get_settings,
            save_settings,
            set_nick,
            remove_peer,
            unpair_peer,
            trust_peer,
            start_discovery,
            stop_discovery,
            peers,
            myself,
            local_ip,
            download_dir,
            start_receive,
            pair_request,
            send_files,
            pick_files,
            respond_request,
            feed,
            take_pair_results,
            take_inbox,
            chat_history,
            get_retention,
            set_retention,
            conversations,
            notify,
            platform,
            open_privacy_settings,
            group_list,
            group_create,
            group_invite,
            group_add_member,
            group_send,
            group_history,
            group_sync,
            group_remove_member,
            group_dissolve,
            group_shares,
            flush_outbox,
            outbox_count,
            files_size,
            has_key,
            log_error,
            full_sync,
            contacts,
            rename_domain,
            domains,
            storage_info,
            graph_data,

            clear_relay_cache,
            full_sync,
            contacts,
            rename_domain,
            domains,
            storage_info,
            graph_data,
            clear_chat_history,
            clear_relay_cache,
            notification_granted,
            request_notification,
            set_active_peer,
            clear_items,
        ])
        .build(tauri::generate_context!())
        .expect("error while building tauri application")
        .run(|_app_handle, _event| {
            // macOS：点击 Dock 图标重新显示窗口
            #[cfg(target_os = "macos")]
            if let tauri::RunEvent::Reopen { .. } = _event {
                if let Some(w) = _app_handle.get_webview_window("main") {
                    let _ = w.show();
                    let _ = w.set_focus();
                }
            }
            #[cfg(not(target_os = "macos"))]
            let _ = (_app_handle, _event);
        });
}
