//! 配对与传输：先配对（配对码 + 对方同意），配对成功后才可发消息与文件。

use crate::settings;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Item {
    pub id: String,
    pub peer_id: String,
    pub peer_nick: String,
    pub name: String,
    pub size: u64,
    pub sent: u64,
    pub dir: String,
    pub done: bool,
    pub error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Pending {
    pub key: String,
    pub peer_id: String,
    pub peer_nick: String,
    pub ip: String,
    pub code: String,
    pub kind: String, // "pair" | "send" | "group"
    pub files: Vec<String>,
    pub preview: String,
    pub group_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChatMsg {
    pub id: String,
    pub peer_id: String,
    pub dir: String,
    pub text: String,
    pub ts: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairResult {
    pub peer_id: String,
    pub peer_nick: String,
    pub ok: bool,
    pub code: String,
    pub error: String,
}

pub struct Inner {
    pub items: Vec<Item>,
    pub pending: Vec<Pending>,
    pub inbox: Vec<ChatMsg>,
    pub decisions: VecDeque<(String, bool, bool)>,
    pub pair_results: Vec<PairResult>,
    pub save_dir: String,
    pub nick: String,
    pub device_id: String,
}

pub type Shared = Arc<Mutex<Inner>>;

/// 已处理过的群消息 ID，防止泛洪风暴。
static SEEN_MSGS: OnceLock<Mutex<std::collections::HashSet<String>>> = OnceLock::new();

fn mark_seen(msg_id: &str) -> bool {
    let m = SEEN_MSGS.get_or_init(|| Mutex::new(std::collections::HashSet::new()));
    let mut g = match m.lock() { Ok(v) => v, Err(_) => return true };
    if g.contains(msg_id) { return false; }
    g.insert(msg_id.to_string());
    if g.len() > 4000 { g.clear(); g.insert(msg_id.to_string()); }
    true
}

fn shared() -> &'static Shared {
    static S: OnceLock<Shared> = OnceLock::new();
    S.get_or_init(|| Arc::new(Mutex::new(Inner {
        items: Vec::new(),
        pending: Vec::new(),
        inbox: Vec::new(),
        decisions: VecDeque::new(),
        pair_results: Vec::new(),
        save_dir: String::new(),
        nick: String::new(),
        device_id: String::new(),
    })))
}

pub fn state() -> Shared { Arc::clone(shared()) }

fn new_id() -> String { format!("{}", settings::now_ms()) }

/// 生成 6 位配对码。
fn gen_code() -> String {
    use rand::Rng;
    format!("{:06}", rand::thread_rng().gen_range(0..1_000_000u32))
}

pub fn start_receiver(port: u16, save_dir: String, nick: String, device_id: String) -> Result<String, String> {
    let listener = TcpListener::bind(("0.0.0.0", port))
        .map_err(|e| format!("监听端口 {} 失败：{}", port, e))?;
    {
        let s = shared();
        let mut g = s.lock().map_err(|e| e.to_string())?;
        g.save_dir = save_dir.clone();
        g.nick = nick;
        g.device_id = device_id;
    }
    std::thread::spawn(move || {
        for conn in listener.incoming() {
            if let Ok(stream) = conn {
                std::thread::spawn(move || handle_incoming(stream));
            }
        }
    });
    Ok(format!("0.0.0.0:{}", port))
}

fn is_trusted(peer_id: &str) -> bool {
    settings::load().peers.iter().any(|p| p.id == peer_id && p.trusted)
}

pub fn mark_trusted(peer_id: &str, nick: &str, ip: &str, port: u16) {
    let mut s = settings::load();
    settings::upsert_peer(&mut s, settings::PeerRecord {
        id: peer_id.to_string(),
        nick: nick.to_string(),
        ip: ip.to_string(),
        port,
        trusted: true,
        last_seen: settings::now_ms(),
    });
    let _ = settings::save(&s);
}

/// 等待前端对某个 pending 做决定，最多等 60 秒。
fn wait_decision(key: &str) -> Option<bool> {
    let mut waited = 0u32;
    loop {
        std::thread::sleep(Duration::from_millis(150));
        waited += 150;
        let sh = shared();
        let mut g = match sh.lock() { Ok(v) => v, Err(_) => return None };
        if let Some(pos) = g.decisions.iter().position(|(k, _, _)| k == key) {
            let d = g.decisions.remove(pos)?;
            g.pending.retain(|p| p.key != key);
            return Some(d.1);
        }
        if waited > 60000 {
            g.pending.retain(|p| p.key != key);
            return None;
        }
    }
}

fn handle_incoming(mut stream: TcpStream) {
    stream.set_read_timeout(Some(Duration::from_secs(30))).ok();
    let mut reader = BufReader::new(match stream.try_clone() { Ok(v) => v, Err(_) => return });
    let mut line = String::new();
    if reader.read_line(&mut line).unwrap_or(0) == 0 { return; }
    let head: serde_json::Value = match serde_json::from_str(line.trim()) {
        Ok(v) => v,
        Err(_) => return,
    };

    let peer_id = head["id"].as_str().unwrap_or("").to_string();
    let peer_nick = head["nick"].as_str().unwrap_or("未知设备").to_string();
    // 自动交换公钥：无需重新配对即可建立加密通道
    if let Some(pk) = head["pub"].as_str() {
        if !pk.is_empty() && !peer_id.is_empty() {
            crate::crypto::remember_peer(&peer_id, pk);
        }
    }
    let peer_ip = stream.peer_addr().map(|a| a.ip().to_string()).unwrap_or_default();
    let kind = head["t"].as_str().unwrap_or("");

    // ---------- 配对请求 ----------
    if kind == "pair" {
        if peer_id.is_empty() { return; }
        // 私聊限制：设了「仅群成员可私聊」且对方不在任何共同群，则拒绝
        let my_groups = crate::groups::load_groups();
        let has_restrict = my_groups.iter().any(|g| g.restrict_dm);
        let in_any = my_groups.iter().any(|g| g.members.iter().any(|m| m.id == peer_id));
        if has_restrict && !in_any {
            let _ = stream.write_all(b"{\"ok\":false,\"reason\":\"restrict_dm\"}\n");
            let _ = stream.flush();
            return;
        }
        if let Some(pk) = head["pub"].as_str() {
            crate::crypto::remember_peer(&peer_id, pk);
        }
        let my_pub = crate::crypto::my_public();
        if is_trusted(&peer_id) {
            let resp = serde_json::json!({"ok": true, "already": true, "pub": my_pub});
            let _ = stream.write_all(format!("{}\n", resp).as_bytes());
            let _ = stream.flush();
            return;
        }
        let code = head["code"].as_str().unwrap_or("------").to_string();
        let key = new_id();
        {
            let sh = shared();
            let mut g = match sh.lock() { Ok(v) => v, Err(_) => return };
            g.pending.push(Pending {
                key: key.clone(),
                peer_id: peer_id.clone(),
                peer_nick: peer_nick.clone(),
                ip: peer_ip.clone(),
                code: code.clone(),
                kind: "pair".into(),
                files: Vec::new(),
                preview: String::new(),
                group_name: String::new(),
            });
        }
        match wait_decision(&key) {
            Some(true) => {
                mark_trusted(&peer_id, &peer_nick, &peer_ip, 0);
                let resp = serde_json::json!({"ok": true, "pub": my_pub});
                let _ = stream.write_all(format!("{}\n", resp).as_bytes());
                let _ = stream.flush();
            }
            _ => {
                let _ = stream.write_all(b"{\"ok\":false}\n");
                let _ = stream.flush();
            }
        }
        return;
    }

    // ---------- 匿名中继：不要求已配对，只处理密文 ----------
    if kind == "relay_dm" {
        process_relay_dm(&head);
        return;
    }
    if kind == "relay_fetch" {
        let to = head["to"].as_str().unwrap_or("").to_string();
        let since = head["since"].as_u64().unwrap_or(0);
        if !to.is_empty() {
            for it in load_relay_for(&to, since) {
                let frame = serde_json::json!({
                    "t":"relay_dm","to":it.to,"from_id":it.from_id,"from_nick":it.from_nick,
                    "cipher":it.cipher,"nonce":it.nonce,"msg_id":it.msg_id,"ts":it.ts,
                    "holders":it.holders,"replay":true
                });
                if stream.write_all(format!("{}\n", frame).as_bytes()).is_err() { break; }
            }
            let _ = stream.flush();
        }
        return;
    }

    // ---------- 群邀请 ----------
    if kind == "group_invite" {
        if peer_id.is_empty() { return; }
        let gid = head["group"]["id"].as_str().unwrap_or("").to_string();
        let gname = head["group"]["name"].as_str().unwrap_or("群聊").to_string();
        if gid.is_empty() { return; }
        let key = new_id();
        {
            let sh = shared();
            let mut g = match sh.lock() { Ok(v) => v, Err(_) => return };
            g.pending.push(Pending {
                key: key.clone(),
                peer_id: peer_id.clone(),
                peer_nick: peer_nick.clone(),
                ip: peer_ip.clone(),
                code: gid.clone(),
                kind: "group".into(),
                files: Vec::new(),
                preview: String::new(),
                group_name: gname,
            });
        }
        match wait_decision(&key) {
            Some(true) => {
                // 保存群信息并建立信任
                if let Ok(grp) = serde_json::from_value::<crate::groups::Group>(head["group"].clone()) {
                    let _ = crate::groups::upsert(grp);
                }
                mark_trusted(&peer_id, &peer_nick, &peer_ip, 0);
                let _ = stream.write_all(b"{\"ok\":true}\n");
                let _ = stream.flush();
            }
            _ => { let _ = stream.write_all(b"{\"ok\":false}\n"); let _ = stream.flush(); }
        }
        return;
    }

    // ---------- 收发消息/文件（必须已配对） ----------
    if !is_trusted(&peer_id) {
        let _ = stream.write_all(b"{\"ok\":false,\"reason\":\"not_paired\"}\n");
        let _ = stream.flush();
        return;
    }
    let ok_resp = serde_json::json!({"ok": true, "pub": crate::crypto::my_public()});
    let _ = stream.write_all(format!("{}\n", ok_resp).as_bytes());
    let _ = stream.flush();

    let save_dir = shared().lock().map(|g| g.save_dir.clone()).unwrap_or_default();
    loop {
        let mut h = String::new();
        match reader.read_line(&mut h) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let v: serde_json::Value = match serde_json::from_str(h.trim()) {
            Ok(v) => v, Err(_) => break,
        };
        match v["t"].as_str().unwrap_or("") {
            "file" => {
                let name = v["name"].as_str().unwrap_or("file").to_string();
                let size = v["size"].as_u64().unwrap_or(0);
                let id = new_id();
                {
                    let sh = shared();
                    let mut g = match sh.lock() { Ok(v) => v, Err(_) => return };
                    g.items.push(Item {
                        id: id.clone(), peer_id: peer_id.clone(), peer_nick: peer_nick.clone(),
                        name: name.clone(), size, sent: 0, dir: "in".into(), done: false, error: String::new(),
                    });
                }
                let path = Path::new(&save_dir).join(&name);
                let mut f = match File::create(&path) { Ok(v) => v, Err(_) => return };
                let mut left = size;
                let mut buf = [0u8; 65536];
                while left > 0 {
                    let n = match reader.read(&mut buf) { Ok(0) | Err(_) => break, Ok(n) => n };
                    let take = std::cmp::min(n as u64, left) as usize;
                    if f.write_all(&buf[..take]).is_err() { break; }
                    left -= take as u64;
                    let got = size - left;
                    if let Ok(mut g) = shared().lock() {
                        if let Some(it) = g.items.iter_mut().find(|x| x.id == id) { it.sent = got; }
                    }
                }
                let _ = f.flush();
                if let Ok(mut g) = shared().lock() {
                    if let Some(it) = g.items.iter_mut().find(|x| x.id == id) { it.done = true; }
                }
                let _ = settings::append_chat(&peer_id, vec![serde_json::json!({
                    "id": id, "peer_id": peer_id, "dir": "in", "type": "file",
                    "name": name, "size": size, "ts": settings::now_ms()
                })]);
            }
            "msg" => {
                settings::remember_peer_nick(&peer_id, &peer_nick);
                let text = if v["enc"].as_bool().unwrap_or(false) {
                    let cipher = v["cipher"].as_str().unwrap_or("");
                    let nonce = v["nonce"].as_str().unwrap_or("");
                    match crate::crypto::decrypt(&peer_id, cipher, nonce) {
                        Some(t) => t,
                        None => "[无法解密的消息，可能密钥已更新]".to_string()
                    }
                } else {
                    v["text"].as_str().unwrap_or("").to_string()
                };
                if let Ok(mut g) = shared().lock() {
                    g.inbox.push(ChatMsg {
                        id: new_id(), peer_id: peer_id.clone(), dir: "in".into(),
                        text: text.clone(), ts: settings::now_ms(),
                    });
                }
                let _ = settings::append_chat(&peer_id, vec![serde_json::json!({
                    "id": new_id(), "peer_id": peer_id, "dir": "in", "type": "msg",
                    "text": text, "ts": settings::now_ms()
                })]);
                // 后台直接发通知，不依赖前端轮询
                crate::notify_background(&peer_id, &peer_nick, &text);
            }
            "group_msg" => {
                let gid = v["group_id"].as_str().unwrap_or("").to_string();
                let msg_id = v["msg_id"].as_str().unwrap_or("").to_string();
                let from_id = v["from_id"].as_str().unwrap_or(&peer_id).to_string();
                let from_nick = v["from_nick"].as_str().unwrap_or("").to_string();
                settings::remember_peer_nick(&from_id, &from_nick);
                // 群消息用群密钥解密
                let text = if v["enc"].as_bool().unwrap_or(false) {
                    let key = crate::groups::get(&gid).map(|g| g.key).unwrap_or_default();
                    if key.is_empty() { String::new() }
                    else {
                        crate::crypto::decrypt_with_key(&key,
                            v["cipher"].as_str().unwrap_or(""),
                            v["nonce"].as_str().unwrap_or(""))
                            .unwrap_or_default()
                    }
                } else {
                    v["text"].as_str().unwrap_or("").to_string()
                };
                let ts = v["ts"].as_u64().unwrap_or_else(settings::now_ms);
                if gid.is_empty() || text.is_empty() { continue; }
                // 去重：同一条消息只处理一次
                if !msg_id.is_empty() && !mark_seen(&msg_id) { continue; }

                // 合并对方带来的成员表（去中心化：每个人都持有完整记录）
                if let Some(arr) = v["members"].as_array() { merge_members(&gid, arr); }

                let _ = settings::append_chat(&gid, vec![serde_json::json!({
                    "id": new_id(), "peer_id": gid, "dir": "in", "type": "msg",
                    "text": text, "ts": ts, "from_id": from_id, "from_nick": from_nick,
                    "msg_id": msg_id
                })]);
                // 推给前端，用于未读红点
                if let Ok(mut g) = shared().lock() {
                    g.inbox.push(ChatMsg {
                        id: new_id(), peer_id: gid.clone(), dir: "in".into(),
                        text: text.clone(), ts,
                    });
                }

                // 泛洪：转发给除来源和自己以外的所有成员
                let my_id = shared().lock().map(|g| g.device_id.clone()).unwrap_or_default();
                if let Some(grp) = crate::groups::get(&gid) {
                    for m in grp.members.iter().filter(|m| m.id != from_id && m.id != my_id) {
                        if m.ip.is_empty() || m.port == 0 { continue; }
                        let _ = forward_group_msg(&m.ip, m.port, &gid, &msg_id, &from_id, &from_nick, &text, ts, &grp.members);
                    }
                }
                let gname = crate::groups::get(&gid).map(|g| g.name).unwrap_or_else(|| "群聊".into());
                crate::notify_background(&gid, &format!("{} · {}", gname, from_nick), &text);
            }
            "relay_dm" => { process_relay_dm(&v); }
            "relay_fetch" => {
                let to = v["to"].as_str().unwrap_or("").to_string();
                let since = v["since"].as_u64().unwrap_or(0);
                if to.is_empty() { continue; }
                let items = load_relay_for(&to, since);
                for it in items {
                    let frame = serde_json::json!({
                        "t":"relay_dm","group_id":v["group_id"].as_str().unwrap_or(""),
                        "to":it.to,"from_id":it.from_id,"from_nick":it.from_nick,
                        "cipher":it.cipher,"nonce":it.nonce,"msg_id":it.msg_id,"ts":it.ts,
                        "holders":it.holders,"replay":true
                    });
                    if stream.write_all(format!("{}\n", frame).as_bytes()).is_err() { break; }
                }
                let _ = stream.flush();
            }
            "group_members" => {
                let gid = v["group_id"].as_str().unwrap_or("").to_string();
                if gid.is_empty() { continue; }
                if let Some(arr) = v["members"].as_array() { merge_members(&gid, arr); }
                // 同步群密钥（新成员或密钥轮换时）
                if let Some(k) = v["key"].as_str() {
                    if !k.is_empty() {
                        if let Some(mut g) = crate::groups::get(&gid) {
                            if g.key != k { g.key = k.to_string(); let _ = crate::groups::upsert(g); }
                        }
                    }
                }
            }
            "group_sync" => {
                let gid = v["group_id"].as_str().unwrap_or("").to_string();
                let since = v["since"].as_u64().unwrap_or(0);
                if gid.is_empty() { continue; }
                let my_id = shared().lock().map(|g| g.device_id.clone()).unwrap_or_default();
                let _grp = match crate::groups::get(&gid) { Some(g) => g, None => continue };
                let _ = my_id;
                // 把 since 之后的群消息逐条推回
                let hist = settings::load_chat(&gid);
                for m in hist.iter() {
                    let ts = m["ts"].as_u64().unwrap_or(0);
                    if ts <= since { continue; }
                    if m["type"].as_str() != Some("msg") { continue; }
                    let frame = serde_json::json!({
                        "t": "group_msg",
                        "group_id": gid,
                        "from_id": m["from_id"].as_str().unwrap_or(""),
                        "from_nick": m["from_nick"].as_str().unwrap_or(""),
                        "text": m["text"].as_str().unwrap_or(""),
                        "ts": ts,
                        "replay": true
                    });
                    if stream.write_all(format!("{}\n", frame).as_bytes()).is_err() { break; }
                }
                let _ = stream.flush();
            }
            "bye" => break,
            _ => {}
        }
    }
}

/// 发起配对：立即返回配对码，结果通过 pair_results 异步通知前端。
pub fn pair_request(peer_ip: String, peer_port: u16, peer_id: String, peer_nick: String)
    -> Result<String, String>
{
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    let code = gen_code();
    let code2 = code.clone();
    std::thread::spawn(move || {
        let (ok, err) = do_pair(&peer_ip, peer_port, &peer_id, &peer_nick, &my_id, &my_nick, &code2);
        if ok {
            mark_trusted(&peer_id, &peer_nick, &peer_ip, peer_port);
        }
        if let Ok(mut g) = shared().lock() {
            g.pair_results.push(PairResult {
                peer_id: peer_id.clone(),
                peer_nick: peer_nick.clone(),
                ok,
                code: code2.clone(),
                error: err,
            });
        }
    });
    Ok(code)
}

/// 实际执行配对握手，返回 (是否成功, 错误信息)。
fn do_pair(peer_ip: &str, peer_port: u16, _peer_id: &str, _peer_nick: &str,
           my_id: &str, my_nick: &str, code: &str) -> (bool, String) {
    let mut stream = match TcpStream::connect((peer_ip, peer_port)) {
        Ok(s) => s,
        Err(e) => return (false, format!("连接失败 {}:{}（{}）", peer_ip, peer_port, e)),
    };
    stream.set_nodelay(true).ok();
    stream.set_read_timeout(Some(Duration::from_secs(75))).ok();

    let hello = serde_json::json!({
        "t": "pair", "id": my_id, "nick": my_nick, "code": code,
        "pub": crate::crypto::my_public()
    });
    if stream.write_all(format!("{}\n", hello).as_bytes()).is_err() {
        return (false, "发送失败".to_string());
    }
    let _ = stream.flush();

    let mut reader = BufReader::new(match stream.try_clone() { Ok(v) => v, Err(_) => return (false, "连接异常".into()) });
    let mut resp = String::new();
    if reader.read_line(&mut resp).unwrap_or(0) == 0 {
        return (false, "对方未响应".to_string());
    }
    if resp.contains("\"ok\":true") {
        (true, String::new())
    } else {
        (false, "对方拒绝配对".to_string())
    }
}

/// 发送消息/文件：立即返回，实际传输在后台线程。
pub fn send(peer_ip: String, peer_port: u16, peer_id: String, peer_nick: String,
            paths: Vec<String>, text: Option<String>) -> Result<(), String> {
    if !is_trusted(&peer_id) {
        return Err("尚未配对，请先配对".to_string());
    }
    let items = state();
    let mut pending: Vec<(String, String, u64, String)> = Vec::new();
    for p in &paths {
        let name = Path::new(p).file_name().and_then(|x| x.to_str()).unwrap_or("file").to_string();
        let size = std::fs::metadata(p).map(|m| m.len()).unwrap_or(0);
        let id = new_id();
        if let Ok(mut g) = items.lock() {
            g.items.push(Item {
                id: id.clone(), peer_id: peer_id.clone(), peer_nick: peer_nick.clone(),
                name: name.clone(), size, sent: 0, dir: "out".into(), done: false, error: String::new(),
            });
        }
        pending.push((id, p.clone(), size, name));
    }

    // 本地先记录文字消息，界面立即显示
    if let Some(ref t) = text {
        let _ = settings::append_chat(&peer_id, vec![serde_json::json!({
            "id": new_id(), "peer_id": peer_id, "dir": "out", "type": "msg",
            "text": t, "ts": settings::now_ms()
        })]);
    }

    std::thread::spawn(move || {
        // 地址未知（对方从没在线过）直接走中继/离线队列，不做无意义连接
        let conn = if peer_ip.is_empty() || peer_port == 0 {
            Err(std::io::Error::new(std::io::ErrorKind::AddrNotAvailable, "地址未知"))
        } else {
            TcpStream::connect((peer_ip.clone(), peer_port))
        };
        let mut stream = match conn {
            Ok(s) => s,
            Err(e) => {
                if let Ok(mut g) = items.lock() {
                    for (id, _, _, _) in &pending {
                        if let Some(it) = g.items.iter_mut().find(|x| &x.id == id) {
                            it.done = true; it.error = format!("连接失败：{}", e);
                        }
                    }
                }
                // 文字：先借共同群中继（对方可能通过群成员收到）
                let mut relayed = false;
                if let Some(ref t) = text {
                    relayed = relay_dm(&peer_id, &peer_nick, t).unwrap_or(false);
                }
                // 仍未投出：进离线队列；文件超过 10MB 不排队，必须在线
                const MAX_OFFLINE: u64 = 10 * 1024 * 1024;
                let total: u64 = pending.iter().map(|x| x.2).sum();
                let can_queue = total <= MAX_OFFLINE;
                if !relayed || !pending.is_empty() {
                    if can_queue {
                        queue_outbox(&peer_id, &peer_nick, &peer_ip, peer_port,
                                     text.as_deref().unwrap_or(""),
                                     pending.iter().map(|x| x.1.clone()).collect());
                    } else {
                        if let Ok(mut g) = items.lock() {
                            for (id, _, _, _) in &pending {
                                if let Some(it) = g.items.iter_mut().find(|x| &x.id == id) {
                                    it.error = "文件超过 10MB，需对方在线才能发送".to_string();
                                }
                            }
                        }
                    }
                }
                return;
            }
        };
        stream.set_nodelay(true).ok();
        stream.set_read_timeout(Some(Duration::from_secs(15))).ok();

        let (my_id, my_nick) = {
            let g = match items.lock() { Ok(v) => v, Err(_) => return };
            (g.device_id.clone(), g.nick.clone())
        };
        let hello = serde_json::json!({
            "t": "send", "id": my_id, "nick": my_nick,
            "pub": crate::crypto::my_public(),
            "files": pending.iter().map(|x| x.3.clone()).collect::<Vec<_>>(),
        });
        if stream.write_all(format!("{}\n", hello).as_bytes()).is_err() { return; }
        let _ = stream.flush();

        let mut reader = BufReader::new(match stream.try_clone() { Ok(v) => v, Err(_) => return });
        let mut resp = String::new();
        let got = reader.read_line(&mut resp).map(|n| n > 0).unwrap_or(false);
        // 每次连接都刷新对方公钥，避免缓存过期导致对方解不开
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(resp.trim()) {
            if let Some(pk) = v["pub"].as_str() {
                crate::crypto::remember_peer(&peer_id, pk);
            }
        }
        let accepted = got && resp.contains("\"ok\":true");
        if !accepted {
            if let Ok(mut g) = items.lock() {
                for (id, _, _, _) in &pending {
                    if let Some(it) = g.items.iter_mut().find(|x| &x.id == id) {
                        it.done = true;
                        it.error = "对方未配对或已拒绝".to_string();
                    }
                }
            }
            return;
        }

        if let Some(ref t) = text {
            // 端到端加密：中继设备只能看到密文
            let frame = match crate::crypto::encrypt(&peer_id, t) {
                Some((cipher, nonce)) => serde_json::json!({
                    "t": "msg", "enc": true, "cipher": cipher, "nonce": nonce
                }),
                None => serde_json::json!({"t": "msg", "text": t}),
            };
            let _ = stream.write_all(format!("{}\n", frame).as_bytes());
        }

        for (id, path, size, name) in pending {
            let head = serde_json::json!({"t": "file", "name": name, "size": size});
            if stream.write_all(format!("{}\n", head).as_bytes()).is_err() {
                if let Ok(mut g) = items.lock() {
                    if let Some(it) = g.items.iter_mut().find(|x| x.id == id) {
                        it.done = true; it.error = "写入失败".to_string();
                    }
                }
                continue;
            }
            let mut f = match File::open(&path) { Ok(v) => v, Err(_) => continue };
            let mut buf = [0u8; 65536];
            let mut sent = 0u64;
            loop {
                match f.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        if stream.write_all(&buf[..n]).is_err() { break; }
                        sent += n as u64;
                        if let Ok(mut g) = items.lock() {
                            if let Some(it) = g.items.iter_mut().find(|x| x.id == id) { it.sent = sent; }
                        }
                    }
                    Err(_) => break,
                }
            }
            if let Ok(mut g) = items.lock() {
                if let Some(it) = g.items.iter_mut().find(|x| x.id == id) { it.done = true; }
            }
            let _ = settings::append_chat(&peer_id, vec![serde_json::json!({
                "id": id, "peer_id": peer_id, "dir": "out", "type": "file",
                "name": name, "size": size, "ts": settings::now_ms()
            })]);
        }
        let _ = stream.write_all(b"{\"t\":\"bye\"}\n");
        let _ = stream.flush();
    });

    Ok(())
}

pub fn decide(key: String, accept: bool, remember: bool) -> Result<(), String> {
    let sh = shared();
    let mut g = sh.lock().map_err(|e| e.to_string())?;
    g.decisions.push_back((key, accept, remember));
    Ok(())
}

// ==================== 群组操作 ====================

/// 合并对方带来的成员表（去中心化：所有人都持有完整记录）。
fn merge_members(gid: &str, arr: &[serde_json::Value]) {
    let mut grp = match crate::groups::get(gid) { Some(g) => g, None => return };
    let mut changed = false;
    for v in arr {
        let id = v["id"].as_str().unwrap_or("");
        if id.is_empty() { continue; }
        let ip = v["ip"].as_str().unwrap_or("").to_string();
        let port = v["port"].as_u64().unwrap_or(0) as u16;
        let nick = v["nick"].as_str().unwrap_or("").to_string();
        if let Some(m) = grp.members.iter_mut().find(|m| m.id == id) {
            if !ip.is_empty() && port > 0 && (m.ip != ip || m.port != port) {
                m.ip = ip; m.port = port; changed = true;
            }
            if !nick.is_empty() && m.nick != nick { m.nick = nick; changed = true; }
        } else {
            grp.members.push(crate::groups::Member {
                id: id.to_string(), nick, ip, port,
                role: "member".into(), last_seen: settings::now_ms(),
            });
            changed = true;
        }
    }
    if changed { let _ = crate::groups::upsert(grp); }
}

/// 转发一条群消息给某成员（带消息 ID 与完整成员表，供对方补全记录）。
fn forward_group_msg(ip: &str, port: u16, gid: &str, msg_id: &str,
                     from_id: &str, from_nick: &str, text: &str, ts: u64,
                     members: &[crate::groups::Member]) -> Result<(), String> {
    if ip.is_empty() || port == 0 { return Err("成员地址缺失".into()); }
    let mut stream = TcpStream::connect((ip, port)).map_err(|e| e.to_string())?;
    stream.set_nodelay(true).ok();
    stream.set_read_timeout(Some(Duration::from_secs(5))).ok();
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    let hello = serde_json::json!({"t":"send","id":my_id,"nick":my_nick,"pub":crate::crypto::my_public(),"files":[]});
    stream.write_all(format!("{}\n", hello).as_bytes()).map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut resp = String::new();
    let _ = reader.read_line(&mut resp);
    let key = crate::groups::get(gid).map(|g| g.key).unwrap_or_default();
    let frame = if !key.is_empty() {
        match crate::crypto::encrypt_with_key(&key, text) {
            Some((c, n)) => serde_json::json!({
                "t":"group_msg","group_id":gid,"msg_id":msg_id,
                "from_id":from_id,"from_nick":from_nick,"enc":true,"cipher":c,"nonce":n,
                "ts":ts,"members":members
            }),
            None => serde_json::json!({
                "t":"group_msg","group_id":gid,"msg_id":msg_id,
                "from_id":from_id,"from_nick":from_nick,"text":text,"ts":ts,"members":members
            }),
        }
    } else {
        serde_json::json!({
            "t":"group_msg","group_id":gid,"msg_id":msg_id,
            "from_id":from_id,"from_nick":from_nick,"text":text,"ts":ts,"members":members
        })
    };
    stream.write_all(format!("{}\n", frame).as_bytes()).map_err(|e| e.to_string())?;
    let _ = stream.write_all(b"{\"t\":\"bye\"}\n");
    let _ = stream.flush();
    Ok(())
}

/// 发送群消息：先落本地（离线也能发），再尽力广播给在线成员。
/// 转发失败不影响发送结果，对方上线后会通过 group_sync 补齐。
pub fn send_group_msg(group_id: String, text: String) -> Result<(), String> {
    let grp = crate::groups::get(&group_id).ok_or("群不存在")?;
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    let ts = settings::now_ms();
    let msg_id = format!("m{}-{}", ts, &new_id()[..6.min(new_id().len())]);
    mark_seen(&msg_id);

    let _ = settings::append_chat(&group_id, vec![serde_json::json!({
        "id": new_id(), "peer_id": group_id, "dir": "out", "type": "msg",
        "text": text, "ts": ts, "from_id": my_id, "from_nick": my_nick,
        "msg_id": msg_id
    })]);

    // 泛洪：发给所有其他成员，失败的忽略（离线成员靠上线同步补齐）
    for m in grp.members.iter().filter(|m| m.id != my_id) {
        if m.ip.is_empty() || m.port == 0 { continue; }
        let _ = forward_group_msg(&m.ip, m.port, &group_id, &msg_id, &my_id, &my_nick, &text, ts, &grp.members);
    }
    Ok(())
}

/// 邀请某设备加入群。
pub fn invite_to_group(group_id: String, ip: String, port: u16) -> Result<serde_json::Value, String> {
    let grp = crate::groups::get(&group_id).ok_or("群不存在")?;
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    let mut stream = TcpStream::connect((ip.as_str(), port)).map_err(|e| format!("连接失败：{}", e))?;
    stream.set_nodelay(true).ok();
    stream.set_read_timeout(Some(Duration::from_secs(70))).ok();
    let hello = serde_json::json!({
        "t":"group_invite","id":my_id,"nick":my_nick,"group":grp
    });
    stream.write_all(format!("{}\n", hello).as_bytes()).map_err(|e| e.to_string())?;
    let _ = stream.flush();
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut resp = String::new();
    if reader.read_line(&mut resp).unwrap_or(0) == 0 {
        return Err("对方未响应".into());
    }
    Ok(serde_json::json!({"ok": resp.contains("\"ok\":true")}))
}

/// 群主把成员信息同步进群（加入成功后调用）。
pub fn add_group_member(group_id: String, id: String, nick: String, ip: String, port: u16) -> Result<(), String> {
    crate::groups::add_member(&group_id, crate::groups::Member {
        id, nick, ip, port, role: "member".into(), last_seen: settings::now_ms(),
    })?;
    // 立刻把最新成员表广播给全体，避免其他成员还不知道新成员
    let _ = broadcast_members(group_id);
    Ok(())
}

/// 成员上线后向任意在线成员拉取缺失的群消息（去中心化，不依赖群主）。
pub fn sync_group(group_id: String) -> Result<usize, String> {
    let grp = crate::groups::get(&group_id).ok_or("群不存在")?;
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    // 从 0 拉全量：新成员才能补齐入群前的历史，重复由 append_chat 去重
    let since = 0u64;

    let mut total = 0usize;
    for m in grp.members.iter().filter(|m| m.id != my_id) {
        if m.ip.is_empty() || m.port == 0 { continue; }
        // 优先用发现到的最新地址，换网络后 IP 会变
        let (ip, port) = fresh_addr(&m.id, &m.ip, m.port);
        if ip.is_empty() || port == 0 { continue; }
        // 问遍所有成员取并集，重复由 append_chat 去重
        if let Ok(n) = pull_from(&ip, port, &group_id, &my_id, &my_nick, since) {
            total += n;
        }
    }
    Ok(total)
}

/// 从指定成员拉取 since 之后的群消息。
fn pull_from(ip: &str, port: u16, gid: &str, my_id: &str, my_nick: &str, since: u64) -> Result<usize, String> {
    let mut stream = TcpStream::connect((ip, port)).map_err(|e| e.to_string())?;
    stream.set_nodelay(true).ok();
    stream.set_read_timeout(Some(Duration::from_secs(8))).ok();

    let hello = serde_json::json!({"t":"send","id":my_id,"nick":my_nick,"files":[]});
    stream.write_all(format!("{}\n", hello).as_bytes()).map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut resp = String::new();
    let _ = reader.read_line(&mut resp);

    let req = serde_json::json!({"t":"group_sync","group_id":gid,"since":since});
    stream.write_all(format!("{}\n", req).as_bytes()).map_err(|e| e.to_string())?;
    let _ = stream.write_all(b"{\"t\":\"bye\"}\n");
    let _ = stream.flush();

    let mut count = 0usize;
    loop {
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let v: serde_json::Value = match serde_json::from_str(line.trim()) {
            Ok(v) => v,
            Err(_) => break,
        };
        if v["t"].as_str() != Some("group_msg") { continue; }
        let ts = v["ts"].as_u64().unwrap_or(0);
        let text = v["text"].as_str().unwrap_or("");
        if text.is_empty() { continue; }
        if let Some(arr) = v["members"].as_array() { merge_members(gid, arr); }
        let exists = settings::load_chat(gid).iter().any(|m| {
            m["ts"].as_u64() == Some(ts) && m["text"].as_str() == Some(text)
        });
        if exists { continue; }
        let _ = settings::append_chat(gid, vec![serde_json::json!({
            "id": new_id(), "peer_id": gid, "dir": "in", "type": "msg",
            "text": text, "ts": ts,
            "from_id": v["from_id"].as_str().unwrap_or(""),
            "from_nick": v["from_nick"].as_str().unwrap_or("")
        })]);
        count += 1;
    }
    Ok(count)
}

/// 把最新成员表推给所有成员（成员变更后调用）。
pub fn broadcast_members(group_id: String) -> Result<(), String> {
    let grp = crate::groups::get(&group_id).ok_or("群不存在")?;
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    for m in grp.members.iter().filter(|m| m.id != my_id) {
        if m.ip.is_empty() || m.port == 0 { continue; }
        let _ = push_members(&m.ip, m.port, &group_id, &my_id, &my_nick, &grp.members);
    }
    Ok(())
}

fn push_members(ip: &str, port: u16, gid: &str, my_id: &str, my_nick: &str,
                members: &[crate::groups::Member]) -> Result<(), String> {
    let mut stream = TcpStream::connect((ip, port)).map_err(|e| e.to_string())?;
    stream.set_nodelay(true).ok();
    stream.set_read_timeout(Some(Duration::from_secs(4))).ok();
    let hello = serde_json::json!({"t":"send","id":my_id,"nick":my_nick,"files":[]});
    stream.write_all(format!("{}\n", hello).as_bytes()).map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut resp = String::new();
    let _ = reader.read_line(&mut resp);
    let key = crate::groups::get(gid).map(|g| g.key).unwrap_or_default();
    let frame = serde_json::json!({"t":"group_members","group_id":gid,"members":members,"key":key});
    stream.write_all(format!("{}\n", frame).as_bytes()).map_err(|e| e.to_string())?;
    let _ = stream.write_all(b"{\"t\":\"bye\"}\n");
    let _ = stream.flush();
    Ok(())
}

// ==================== 离线消息队列 ====================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutboxItem {
    pub id: String,
    pub peer_id: String,
    pub peer_nick: String,
    pub ip: String,
    pub port: u16,
    pub text: String,
    #[serde(default)]
    pub files: Vec<String>,
    pub ts: u64,
}


fn outbox_path() -> std::path::PathBuf {
    crate::settings::base_dir().join("outbox.json")
}

fn load_outbox() -> Vec<OutboxItem> {
    std::fs::read_to_string(outbox_path())
        .ok()
        .and_then(|v| serde_json::from_str(&v).ok())
        .unwrap_or_default()
}

fn save_outbox(items: &[OutboxItem]) {
    let p = outbox_path();
    if let Some(d) = p.parent() { let _ = std::fs::create_dir_all(d); }
    if let Ok(v) = serde_json::to_string_pretty(items) {
        let _ = std::fs::write(&p, v);
    }
}

/// 把发不出去的文字消息存进队列（本地明文，发送时再加密）。
fn queue_outbox(peer_id: &str, peer_nick: &str, ip: &str, port: u16, text: &str, files: Vec<String>) {
    let mut list = load_outbox();
    list.push(OutboxItem {
        id: new_id(), peer_id: peer_id.to_string(), peer_nick: peer_nick.to_string(),
        ip: ip.to_string(), port, text: text.to_string(), files, ts: settings::now_ms(),
    });
    save_outbox(&list);
}

/// 待发送数量（前端展示用）。
pub fn outbox_count() -> usize { load_outbox().len() }

/// 某个联系人是否有待发离线消息。
pub fn outbox_has(peer_id: &str) -> bool {
    load_outbox().iter().any(|x| x.peer_id == peer_id)
}

/// 串行化补发，避免定时重试与上线触发并发发送同一条消息。
static OUTBOX_FLUSH_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

/// 对方上线后补发离线消息；返回成功送出的条数。
pub fn flush_outbox(peer_id: String, ip: String, port: u16) -> Result<usize, String> {
    let _flush_guard = OUTBOX_FLUSH_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .map_err(|e| e.to_string())?;
    let list = load_outbox();
    if list.is_empty() { return Ok(0); }
    let mine: Vec<OutboxItem> = list.iter().filter(|x| x.peer_id == peer_id).cloned().collect();

    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    let mut stream = TcpStream::connect((ip.as_str(), port)).map_err(|e| e.to_string())?;
    stream.set_nodelay(true).ok();
    stream.set_read_timeout(Some(Duration::from_secs(6))).ok();
    let hello = serde_json::json!({
        "t":"send","id":my_id,"nick":my_nick,
        "pub":crate::crypto::my_public(),"files":[]
    });
    stream.write_all(format!("{}\n", hello).as_bytes()).map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut resp = String::new();
    let _ = reader.read_line(&mut resp);
    // 刷新对方公钥后再加密，避免缓存过期
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(resp.trim()) {
        if let Some(pk) = v["pub"].as_str() {
            crate::crypto::remember_peer(&peer_id, pk);
        }
    }
    if !resp.contains("\"ok\":true") { return Err("对方未接受".into()); }
    // 没有待发消息也到此为止：上面的握手已完成公钥交换
    if mine.is_empty() {
        let _ = stream.write_all(b"{\"t\":\"bye\"}\n");
        let _ = stream.flush();
        return Ok(0);
    }

    let mut sent_ids = Vec::new();
    for it in &mine {
        let mut ok = true;

        // 文字：加密后发送
        if !it.text.is_empty() {
            let frame = match crate::crypto::encrypt(&peer_id, &it.text) {
                Some((cipher, nonce)) => serde_json::json!({
                    "t":"msg","enc":true,"cipher":cipher,"nonce":nonce
                }),
                None => serde_json::json!({"t":"msg","text":it.text}),
            };
            if stream.write_all(format!("{}\n", frame).as_bytes()).is_err() { ok = false; }
        }

        // 文件：直连传输，逐个发
        for path in &it.files {
            if !ok { break; }
            let p = Path::new(path);
            let name = p.file_name().and_then(|x| x.to_str()).unwrap_or("file").to_string();
            let size = match std::fs::metadata(p) { Ok(m) => m.len(), Err(_) => { ok = false; break; } };
            let head = serde_json::json!({"t":"file","name":name,"size":size});
            if stream.write_all(format!("{}\n", head).as_bytes()).is_err() { ok = false; break; }
            let mut f = match File::open(p) { Ok(v) => v, Err(_) => { ok = false; break; } };
            let mut buf = [0u8; 65536];
            loop {
                match f.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => { if stream.write_all(&buf[..n]).is_err() { ok = false; break; } }
                    Err(_) => { ok = false; break; }
                }
            }
            if ok {
                let _ = settings::append_chat(&peer_id, vec![serde_json::json!({
                    "id": new_id(), "peer_id": peer_id, "dir": "out", "type": "file",
                    "name": name, "size": size, "ts": settings::now_ms()
                })]);
            }
        }

        if ok { sent_ids.push(it.id.clone()); }
    }
    let _ = stream.write_all(b"{\"t\":\"bye\"}\n");
    let _ = stream.flush();

    if !sent_ids.is_empty() {
        let mut rest = load_outbox();
        rest.retain(|x| !sent_ids.contains(&x.id));
        save_outbox(&rest);
    }
    Ok(sent_ids.len())
}

// ==================== 私聊中继 ====================

/// 优先用发现服务里的最新地址（换 WiFi 后 IP 会变）。
fn fresh_addr(id: &str, fallback_ip: &str, fallback_port: u16) -> (String, u16) {
    for (pid, ip, port) in crate::peers_for_sync() {
        if pid == id && !ip.is_empty() && port > 0 {
            return (ip, port);
        }
    }
    (fallback_ip.to_string(), fallback_port)
}

/// 转发一条私聊中继帧给某成员。
fn forward_relay(ip: &str, port: u16, _gid: &str, to: &str, from_id: &str, from_nick: &str,
                 cipher: &str, nonce: &str, msg_id: &str, ts: u64, ttl: u64,
                 holders: &[String]) -> Result<(), String> {
    if ip.is_empty() || port == 0 { return Err("地址缺失".into()); }
    let mut stream = TcpStream::connect((ip, port)).map_err(|e| e.to_string())?;
    stream.set_nodelay(true).ok();
    stream.set_write_timeout(Some(Duration::from_secs(4))).ok();
    // 首帧即中继请求：接收方无需认识我，也不需要配对
    let frame = serde_json::json!({
        "t":"relay_dm","to":to,"from_id":from_id,"from_nick":from_nick,
        "cipher":cipher,"nonce":nonce,"msg_id":msg_id,"ts":ts,"ttl":ttl,"holders":holders
    });
    stream.write_all(format!("{}\n", frame).as_bytes()).map_err(|e| e.to_string())?;
    let _ = stream.flush();
    let _ = stream.write_all(b"{\"t\":\"bye\"}\n");
    Ok(())
}

pub fn relay_dm(peer_id: &str, peer_nick: &str, text: &str) -> Result<bool, String> {
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    let (cipher, nonce) = crate::crypto::encrypt(peer_id, text).ok_or("缺少对方密钥，无法加密中继")?;
    let msg_id = format!("r{}-{}", settings::now_ms(), new_id());
    mark_seen(&msg_id);
    let now = settings::now_ms();
    let mut delivered = false;
    let online = crate::peers_for_sync();

    // 优先只交给对方名单里的在线持有者，TTL=1 限制扩散深度
    let known = load_relay_lists().lists.get(peer_id).cloned().unwrap_or_default();
    let mut targets: Vec<(String, String, u16)> = Vec::new();
    if !known.is_empty() {
        for (pid, ip, port) in &online {
            if pid != peer_id && pid != &my_id && known.iter().any(|h| h == pid) {
                targets.push((pid.clone(), ip.clone(), *port));
            }
        }
    }
    // 名单未知或名单里的持有者都不在线：退回同域所有在线设备
    if targets.is_empty() {
        for (pid, ip, port) in &online {
            if pid != peer_id && pid != &my_id {
                targets.push((pid.clone(), ip.clone(), *port));
            }
        }
    }
    for (_pid, ip, port) in targets {
        if forward_relay(&ip, port, "", peer_id, &my_id, &my_nick,
                         &cipher, &nonce, &msg_id, now, 1, &[my_id.clone()]).is_ok() {
            delivered = true;
        }
    }
    // 收件人若恰好在线，直接送
    for (pid, ip, port) in &online {
        if pid != peer_id { continue; }
        if forward_relay(ip, *port, "", peer_id, &my_id, &my_nick,
                         &cipher, &nonce, &msg_id, now, 1, &[my_id.clone()]).is_ok() {
            delivered = true;
        }
    }
    let _ = peer_nick;
    Ok(delivered)
}

// ==================== 中继者名单（每人一份，持久化） ====================

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct RelayListStore {
    /// 目标设备 id -> 为其代收过消息的持有者设备 id 列表
    #[serde(default)]
    lists: std::collections::HashMap<String, Vec<String>>,
    /// "目标|持有者" -> 已从该持有者拉取到的最大消息时间戳
    #[serde(default)]
    since: std::collections::HashMap<String, u64>,
}

fn relay_lists_path() -> std::path::PathBuf {
    crate::settings::base_dir().join("relay_lists.json")
}

fn load_relay_lists() -> RelayListStore {
    std::fs::read_to_string(relay_lists_path())
        .ok()
        .and_then(|v| serde_json::from_str(&v).ok())
        .unwrap_or_default()
}

fn save_relay_lists(store: &RelayListStore) {
    let p = relay_lists_path();
    if let Some(d) = p.parent() { let _ = std::fs::create_dir_all(d); }
    if let Ok(v) = serde_json::to_string(store) {
        let _ = std::fs::write(&p, v);
    }
}

fn watermark_key(target: &str, holder: &str) -> String {
    format!("{}|{}", target, holder)
}

/// 把持有者合并进目标设备的名单，返回是否有变化。
fn merge_holders(store: &mut RelayListStore, target: &str, holders: &[String]) -> bool {
    if target.is_empty() || holders.is_empty() { return false; }
    let entry = store.lists.entry(target.to_string()).or_default();
    let mut changed = false;
    for h in holders {
        if h.is_empty() || h == target { continue; }
        if !entry.iter().any(|x| x == h) {
            entry.push(h.clone());
            changed = true;
        }
    }
    changed
}

/// 记住某目标设备的持有者名单并落盘。
pub fn remember_relay_holders(target: &str, holders: &[String]) {
    let mut store = load_relay_lists();
    if merge_holders(&mut store, target, holders) {
        save_relay_lists(&store);
    }
}

/// discovery 收到对方 HELLO/HERE：对方声明自己正在为 relays 里的设备代收消息。
fn remember_peer_relays(peer_id: &str, relays: &[String]) {
    if peer_id.is_empty() || relays.is_empty() { return; }
    let mut store = load_relay_lists();
    let mut changed = false;
    for target in relays {
        if target.is_empty() || target == peer_id { continue; }
        if merge_holders(&mut store, target, &[peer_id.to_string()]) { changed = true; }
    }
    if changed { save_relay_lists(&store); }
}

/// 本机当前为哪些设备代收着未过期密文（随 HELLO 广播，供别人拼出中继者名单）。
pub fn relay_targets() -> Vec<String> {
    let cutoff = settings::now_ms().saturating_sub(7 * 24 * 3600 * 1000);
    let mut out: Vec<String> = Vec::new();
    for it in load_relay_all() {
        if it.ts < cutoff || it.to.is_empty() { continue; }
        if !out.iter().any(|x| x == &it.to) { out.push(it.to); }
    }
    out
}

/// 发现层发现设备上线（或 relays 声明变化）时调用：
/// 更新名单；如果它刚上线且可能持有我的密文，立刻定向拉取。
pub fn on_peer_online(peer_id: &str, relays: &[String], is_new: bool) {
    let pid = peer_id.to_string();
    let relays: Vec<String> = relays.to_vec();
    std::thread::spawn(move || {
        remember_peer_relays(&pid, &relays);
        if !is_new { return; }
        let (ip, port) = fresh_addr(&pid, "", 0);
        // 新上线设备先补发离线待发队列（不论其是否为中继者）
        if !ip.is_empty() && port > 0 {
            let _ = flush_outbox(pid.clone(), ip.clone(), port);
        }
        let my_id = shared().lock().map(|g| g.device_id.clone()).unwrap_or_default();
        if my_id.is_empty() || pid == my_id { return; }
        let known = load_relay_lists().lists.get(&my_id).cloned().unwrap_or_default();
        let holds_for_me = relays.iter().any(|t| t == &my_id);
        // 名单为空时任何新上线设备都问一句（兼容不声明 relays 的旧中继）
        if !holds_for_me && !known.is_empty() { return; }
        if ip.is_empty() || port == 0 { return; }
        let _ = pull_from_holder(&pid, &ip, port, &my_id);
    });
}

// ==================== 中继密文存储（每人都是数据节点） ====================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RelayItem {
    pub to: String,
    pub from_id: String,
    pub from_nick: String,
    pub cipher: String,
    pub nonce: String,
    pub msg_id: String,
    pub ts: u64,
    /// 已知缓存过这条消息的设备
    #[serde(default)]
    pub holders: Vec<String>,
    /// 本机缓存时的深度：1 = 好友发的，2 = 好友的好友发的
    #[serde(default)]
    pub depth: u64,
}

fn relay_path() -> std::path::PathBuf {
    crate::settings::base_dir().join("relay_store.json")
}

fn load_relay_all() -> Vec<RelayItem> {
    std::fs::read_to_string(relay_path())
        .ok()
        .and_then(|v| serde_json::from_str(&v).ok())
        .unwrap_or_default()
}

fn save_relay_all(items: &[RelayItem]) {
    let p = relay_path();
    if let Some(d) = p.parent() { let _ = std::fs::create_dir_all(d); }
    if let Ok(v) = serde_json::to_string(items) {
        let _ = std::fs::write(&p, v);
    }
}

/// 保存一条中继密文（同一 msg_id 只存一次，但新得知的持有者要合并）。
fn store_relay(item: RelayItem) {
    let mut list = load_relay_all();
    // 7 天过期
    let cutoff = settings::now_ms().saturating_sub(7 * 24 * 3600 * 1000);
    list.retain(|x| x.ts >= cutoff);
    if let Some(existing) = list.iter_mut().find(|x| x.msg_id == item.msg_id) {
        let mut changed = false;
        for h in item.holders {
            if !h.is_empty() && !existing.holders.contains(&h) {
                existing.holders.push(h);
                changed = true;
            }
        }
        if changed {
            existing.holders.sort();
            existing.holders.dedup();
            save_relay_all(&list);
        }
        return;
    }
    list.push(item);
    if list.len() > 5000 { list.drain(0..1000); }
    save_relay_all(&list);
}

/// 取出某人的密文（since 之后）。
fn load_relay_for(to: &str, since: u64) -> Vec<RelayItem> {
    load_relay_all().into_iter()
        .filter(|x| x.to == to && x.ts > since)
        .collect()
}

struct PullOutcome {
    got: usize,
    holders: Vec<String>,
    max_ts: u64,
}

/// 向某设备拉取发给 target_id 的中继密文（since 之后）。
fn pull_relay(ip: &str, port: u16, target_id: &str, since: u64) -> Result<PullOutcome, String> {
    let mut stream = TcpStream::connect((ip, port)).map_err(|e| e.to_string())?;
    stream.set_nodelay(true).ok();
    stream.set_read_timeout(Some(Duration::from_secs(8))).ok();

    // 首帧就是取件请求，接收方无需认识我
    let req = serde_json::json!({"t":"relay_fetch","to":target_id,"since":since});
    stream.write_all(format!("{}\n", req).as_bytes()).map_err(|e| e.to_string())?;
    let _ = stream.flush();

    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut got = 0usize;
    let mut holders: Vec<String> = Vec::new();
    let mut max_ts = 0u64;
    loop {
        let mut line = String::new();
        match reader.read_line(&mut line) { Ok(0) | Err(_) => break, Ok(_) => {} }
        let v: serde_json::Value = match serde_json::from_str(line.trim()) { Ok(v) => v, Err(_) => break };
        if v["t"].as_str() != Some("relay_dm") { continue; }
        if let Some(arr) = v["holders"].as_array() {
            for h in arr {
                if let Some(s2) = h.as_str() {
                    if s2 != target_id && !holders.iter().any(|x| x == s2) {
                        holders.push(s2.to_string());
                    }
                }
            }
        }
        let from_id = v["from_id"].as_str().unwrap_or("").to_string();
        let from_nick = v["from_nick"].as_str().unwrap_or("").to_string();
        let cipher = v["cipher"].as_str().unwrap_or("");
        let nonce = v["nonce"].as_str().unwrap_or("");
        let msg_id = v["msg_id"].as_str().unwrap_or("").to_string();
        let ts = v["ts"].as_u64().unwrap_or(0);
        if ts > max_ts { max_ts = ts; }
        if msg_id.is_empty() || !mark_seen(&msg_id) { continue; }
        if let Some(text) = crate::crypto::decrypt(&from_id, cipher, nonce) {
            settings::remember_peer_nick(&from_id, &from_nick);
            let _ = settings::append_chat(&from_id, vec![serde_json::json!({
                "id": new_id(), "peer_id": from_id, "dir": "in", "type": "msg",
                "text": text, "ts": ts, "msg_id": msg_id, "relayed": true,
                "from_id": from_id, "from_nick": from_nick
            })]);
            // 补拉回来的中继消息也要进入收件箱并触发通知/未读
            if let Ok(mut g) = shared().lock() {
                g.inbox.push(ChatMsg {
                    id: new_id(), peer_id: from_id.clone(), dir: "in".into(),
                    text: text.clone(), ts,
                });
            }
            crate::notify_background(&from_id, &from_nick, &text);
            got += 1;
        }
    }
    Ok(PullOutcome { got, holders, max_ts })
}

/// 从单个持有者拉取并更新「目标|持有者」水位与名单；连接失败返回 None。
fn pull_from_holder(holder_id: &str, ip: &str, port: u16, target_id: &str) -> Option<usize> {
    let mut store = load_relay_lists();
    let since = store.since.get(&watermark_key(target_id, holder_id)).copied().unwrap_or(0);
    let outcome = pull_relay(ip, port, target_id, since).ok()?;
    let mut changed = false;
    if outcome.max_ts > since {
        store.since.insert(watermark_key(target_id, holder_id), outcome.max_ts);
        changed = true;
    }
    if merge_holders(&mut store, target_id, &outcome.holders) { changed = true; }
    if changed { save_relay_lists(&store); }
    Some(outcome.got)
}

/// 全量对账：补齐群消息，并向我的中继者名单拉取发给我的中继密文。
pub fn full_sync() -> Result<usize, String> {
    let my_id = shared().lock().map(|g| g.device_id.clone()).unwrap_or_default();
    if my_id.is_empty() { return Ok(0); }
    let mut total = 0usize;

    // 1) 各群补消息
    for g in crate::groups::load_groups() {
        if let Ok(n) = sync_group(g.id.clone()) { total += n; }
    }

    // 2) 拉取发给我的中继密文
    total += sync_relay_inbox(&my_id);
    Ok(total)
}

/// 优先问名单里的在线持有者；名单为空或全部连不上时回退到其它在线设备。
fn sync_relay_inbox(my_id: &str) -> usize {
    let online: Vec<(String, String, u16)> = crate::peers_for_sync()
        .into_iter()
        .filter(|(pid, ip, port)| pid != my_id && !ip.is_empty() && *port > 0)
        .collect();
    if online.is_empty() { return 0; }

    let known = load_relay_lists().lists.get(my_id).cloned().unwrap_or_default();
    let mut targets: Vec<(String, String, u16)> = online.iter()
        .filter(|(pid, _, _)| known.iter().any(|h| h == pid))
        .cloned()
        .collect();
    let used_fallback = targets.is_empty();
    if used_fallback { targets = online.clone(); }

    let mut total = 0usize;
    let mut any_ok = false;
    let mut queried: std::collections::HashSet<String> = std::collections::HashSet::new();
    for (hid, ip, port) in &targets {
        queried.insert(hid.clone());
        if let Some(n) = pull_from_holder(hid, ip, *port, my_id) {
            any_ok = true;
            total += n;
        }
    }
    // 名单里的持有者全都没连上：退回问其它在线设备，尽量避免漏消息
    if !used_fallback && !any_ok {
        for (hid, ip, port) in &online {
            if queried.contains(hid) { continue; }
            if let Some(n) = pull_from_holder(hid, ip, *port, my_id) { total += n; }
        }
    }
    total
}


/// 处理一条私聊中继（缓存 / 转发 / 收件人解密），不依赖配对关系。
fn process_relay_dm(v: &serde_json::Value) {
    let to = v["to"].as_str().unwrap_or("").to_string();
    let from_id = v["from_id"].as_str().unwrap_or("").to_string();
    let from_nick = v["from_nick"].as_str().unwrap_or("").to_string();
    let msg_id = v["msg_id"].as_str().unwrap_or("").to_string();
    let ts = v["ts"].as_u64().unwrap_or_else(settings::now_ms);
    if to.is_empty() || from_id.is_empty() { return; }
    settings::remember_peer_nick(&from_id, &from_nick);
    let already_seen = !msg_id.is_empty() && !mark_seen(&msg_id);

    let my_id = shared().lock().map(|g| g.device_id.clone()).unwrap_or_default();
    let cipher = v["cipher"].as_str().unwrap_or("");
    let nonce = v["nonce"].as_str().unwrap_or("");
    let mut holders: Vec<String> = v["holders"].as_array()
        .map(|a| a.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect())
        .unwrap_or_default();

    if to == my_id {
        // 收件人：解密落库并通知
        if already_seen { return; }
        remember_relay_holders(&to, &holders);
        if let Some(text) = crate::crypto::decrypt(&from_id, cipher, nonce) {
            let _ = settings::append_chat(&from_id, vec![serde_json::json!({
                "id": new_id(), "peer_id": from_id, "dir": "in", "type": "msg",
                "text": text, "ts": ts, "msg_id": msg_id, "relayed": true,
                "from_id": from_id, "from_nick": from_nick
            })]);
            if let Ok(mut g) = shared().lock() {
                g.inbox.push(ChatMsg {
                    id: new_id(), peer_id: from_id.clone(), dir: "in".into(),
                    text: text.clone(), ts,
                });
            }
            crate::notify_background(&from_id, &from_nick, &text);
        }
        return;
    }

    // 中继者：合并持有者信息；缓存密文（深度 <2 才存）并按剩余深度继续扩散
    let ttl = v["ttl"].as_u64().unwrap_or(1);
    if !my_id.is_empty() && !holders.iter().any(|h| h == &my_id) {
        holders.push(my_id.clone());
    }
    holders.sort(); holders.dedup();
    remember_relay_holders(&to, &holders);
    // 重复帧只用来补充持有者名单，不再重复缓存/转发
    if already_seen { return; }

    if ttl >= 1 {
        store_relay(RelayItem {
            to: to.clone(), from_id: from_id.clone(), from_nick: from_nick.clone(),
            cipher: cipher.to_string(), nonce: nonce.to_string(),
            msg_id: msg_id.clone(), ts, holders: holders.clone(),
            depth: 2 - ttl,
        });
    }
    if ttl > 0 {
        for (pid, ip, port) in crate::peers_for_sync() {
            if pid == from_id || pid == my_id || pid == to { continue; }
            let _ = forward_relay(&ip, port, "", &to, &from_id, &from_nick,
                                   cipher, nonce, &msg_id, ts, ttl - 1, &holders);
        }
    }
}
