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

fn new_id() -> String { format!("{:032x}", rand::random::<u128>()) }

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

pub fn current_nick(fallback: &str) -> String {
    shared().lock().ok().map(|g| g.nick.clone())
        .filter(|n| !n.is_empty()).unwrap_or_else(|| fallback.to_owned())
}

// Discovery is only a change hint. Confirm the name over the pinned channel.
pub fn refresh_nick(id: String, ip: String, port: u16) {
    std::thread::spawn(move || {
        let Ok(stream) = crate::crypto::channel::connect(&ip, port, &id, "probe") else { return };
        let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
        if let Some(frame) = read_frame(&mut BufReader::new(stream)) {
            if let Some(nick) = frame["nick"].as_str() {
                settings::update_friend_nick(&id, nick);
            }
        }
    });
}

fn handle_incoming(socket: TcpStream) {
    let Ok(mut stream) = crate::crypto::channel::accept(socket) else { return };
    if stream.mode == "probe" {
        let _ = writeln!(stream, "{}", serde_json::json!({"nick":current_nick("")}));
        return;
    }
    if stream.mode != "pair" { stream.set_read_timeout(Some(Duration::from_secs(30))).ok(); }
    let mut reader = BufReader::new(match stream.try_clone() { Ok(v) => v, Err(_) => return });
    let mut line = String::new();
    if reader.read_line(&mut line).unwrap_or(0) == 0 { return; }
    let head: serde_json::Value = match serde_json::from_str(line.trim()) {
        Ok(v) => v,
        Err(_) => return,
    };

    let peer_id = head["id"].as_str().unwrap_or("").to_string();
    let peer_nick = head["nick"].as_str().unwrap_or("未知设备").to_string();
    if peer_id != stream.peer_id { return; }
    let peer_ip = stream.peer_addr().map(|a| a.ip().to_string()).unwrap_or_default();
    let kind = head["t"].as_str().unwrap_or("");
    if matches!(kind, "relay_dm" | "relay_fetch") && !stream.same_domain() { return; }
    match stream.mode.as_str() {
        "pair" if kind == "pair" => {
            let ok = confirm_pair(&mut stream, &mut reader, &peer_nick, &peer_ip, 0);
            if let Ok(mut state) = shared().lock() {
                state.pair_results.push(PairResult {
                    peer_id, peer_nick, ok, code: stream.code.clone(),
                    error: if ok { String::new() } else { "配对未确认".into() },
                });
            }
            return;
        }
        "fetch" if kind == "relay_fetch" && head["to"].as_str() == Some(peer_id.as_str()) => {}
        "chat" if kind != "pair" && kind != "relay_fetch"
            && crate::crypto::peer_key(&peer_id).as_deref() == Some(stream.peer_key.as_str()) => {}
        _ => return,
    }

    if kind == "relay_dm" {
        if process_relay_dm(&head, &peer_id, false) {
            let _ = writeln!(stream, "{}", serde_json::json!({"t":"relay_stored","msg_id":head["msg_id"]}));
        }
        return;
    }
    if kind == "relay_fetch" {
        let recipient_key = stream.peer_key.clone();
        for item in load_relay_all().into_iter().filter(|it| it.to == peer_id && it.to_key == recipient_key) {
            if writeln!(stream, "{}", relay_frame(&item)).is_err() { return; }
            let Some(reply) = read_frame(&mut reader) else { return };
            if reply["msg_id"] != item.msg_id { return; }
            if reply["t"] == "relay_ack" {
                if acknowledge_relay(&item).is_err() { return; }
            } else if reply["t"] != "relay_retry" { return; }
        }
        let _ = writeln!(stream, "{}", serde_json::json!({"t":"relay_end"}));
        return;
    }

    // ---------- 群邀请 ----------
    if kind == "group_invite" {
        if peer_id.is_empty() { return; }
        let gid = head["group"]["id"].as_str().unwrap_or("").to_string();
        let gname = head["group"]["name"].as_str().unwrap_or("群聊").to_string();
        if gid.is_empty() || head["group"]["owner_id"] != peer_id || crate::groups::get(&gid).is_some_and(|g| g.owner_id != peer_id) { return; }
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
                    if crate::groups::upsert(grp).is_err() { return; }
                } else { return; }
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
    if let Some(n) = head["nick"].as_str() { settings::update_friend_nick(&peer_id, n); }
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
                let id = v["msg_id"].as_str().unwrap_or("");
                let name = v["name"].as_str().unwrap_or("");
                let Some(size) = v["size"].as_u64() else { return };
                if id.is_empty() || name.is_empty() || name == "." || name == ".."
                    || name.contains(['/', '\\', ':']) { return; }
                let duplicate = settings::has_message(&peer_id, id);
                if duplicate {
                    if std::io::copy(&mut reader.by_ref().take(size), &mut std::io::sink()).ok() != Some(size) {
                        return;
                    }
                } else {
                    let original = Path::new(&save_dir).join(name);
                    let path = if original.exists() {
                        Path::new(&save_dir).join(format!("{}-{name}", &new_id()[..8]))
                    } else { original };
                    let Some(name) = path.file_name().and_then(|v| v.to_str()) else { return };
                    let temp = Path::new(&save_dir).join(format!(".swiftchat-{}.part", new_id()));
                    let saved = (|| -> std::io::Result<()> {
                        let mut file = File::options().write(true).create_new(true).open(&temp)?;
                        if std::io::copy(&mut reader.by_ref().take(size), &mut file)? != size {
                            return Err(std::io::ErrorKind::UnexpectedEof.into());
                        }
                        file.sync_all()?;
                        std::fs::hard_link(&temp, &path)?;
                        Ok(())
                    })();
                    let _ = std::fs::remove_file(&temp);
                    if saved.is_err() { return; }
                    if settings::append_chat(&peer_id, vec![serde_json::json!({
                        "id": id, "msg_id": id, "peer_id": peer_id, "dir": "in", "type": "file",
                        "name": name, "size": size, "ts": settings::now_ms()
                    })]).is_err() {
                        let _ = std::fs::remove_file(&path);
                        return;
                    }
                    if let Ok(mut g) = shared().lock() {
                        g.items.push(Item {
                            id: id.into(), peer_id: peer_id.clone(), peer_nick: peer_nick.clone(),
                            name: name.into(), size, sent: size, dir: "in".into(), done: true, error: String::new(),
                        });
                    }
                }
                if writeln!(stream, "{}", serde_json::json!({"t":"receipt","msg_id":id})).is_err() {
                    return;
                }
            }
            "msg" => {
                let id = v["msg_id"].as_str().unwrap_or("");
                if id.is_empty() || v["enc"] != true { return; }
                let Some(text) = crate::crypto::decrypt(&peer_id,
                    v["cipher"].as_str().unwrap_or(""), v["nonce"].as_str().unwrap_or("")) else { return };
                let existed = settings::has_message(&peer_id, id);
                let ts = settings::now_ms();
                if settings::append_chat(&peer_id, vec![serde_json::json!({
                    "id": id, "msg_id": id, "peer_id": peer_id, "dir": "in", "type": "msg",
                    "text": text, "ts": ts
                })]).is_err() { return; }
                if !existed {
                    settings::remember_peer_nick(&peer_id, &peer_nick);
                    if let Ok(mut g) = shared().lock() {
                        g.inbox.push(ChatMsg {
                            id: id.to_owned(), peer_id: peer_id.clone(), dir: "in".into(),
                            text: text.clone(), ts,
                        });
                    }
                    crate::notify_background(&peer_id, &peer_nick, &text);
                }
                if writeln!(stream, "{}", serde_json::json!({"t":"receipt","msg_id":id})).is_err() {
                    return;
                }
            }
            "group_msg" => {
                let gid = v["group_id"].as_str().unwrap_or("").to_string();
                let msg_id = v["msg_id"].as_str().unwrap_or("").to_string();
                let from_id = v["from_id"].as_str().unwrap_or(&peer_id).to_string();
                let from_nick = v["from_nick"].as_str().unwrap_or("").to_string();
                settings::remember_peer_nick(&from_id, &from_nick);
                // 群消息用群密钥解密
                let Some(group) = crate::groups::get(&gid) else { continue };
                if msg_id.is_empty() || !group.members.iter().any(|m| m.id == peer_id) || v["enc"] != true { continue; }
                let Some(text) = crate::crypto::decrypt_with_key(&group.key,
                    v["cipher"].as_str().unwrap_or(""), v["nonce"].as_str().unwrap_or("")) else { continue };
                let ts = v["ts"].as_u64().unwrap_or_else(settings::now_ms);
                if gid.is_empty() || text.is_empty() { continue; }
                // 去重：同一条消息只处理一次
                if settings::has_message(&gid, &msg_id) || !mark_seen(&msg_id) { continue; }

                if group.owner_id == peer_id {
                    if let Some(arr) = v["members"].as_array() { merge_members(&gid, arr); }
                }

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
                        let (ip, port) = fresh_addr(&m.id, &m.ip, m.port);
                        let _ = forward_group_msg(&m.id, &ip, port, &gid, &msg_id, &from_id, &from_nick, &text, ts, &grp.members);
                    }
                }
                let gname = crate::groups::get(&gid).map(|g| g.name).unwrap_or_else(|| "群聊".into());
                crate::notify_background(&gid, &format!("{} · {}", gname, from_nick), &text);
            }
            "group_members" => {
                let gid = v["group_id"].as_str().unwrap_or("").to_string();
                if !crate::groups::get(&gid).is_some_and(|g| g.owner_id == peer_id) { continue; }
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
                let Some(group) = crate::groups::get(&gid) else { return };
                if !group.members.iter().any(|m| m.id == peer_id) { return; }
                let mut after = v["after"].as_i64().unwrap_or(0);
                loop {
                    let page = settings::chat_after(&gid, after, 128);
                    if page.is_empty() { return; }
                    let end = page.last().unwrap()["_seq"].as_i64().unwrap_or(0);
                    if end <= after { return; }
                    let ids: Vec<_> = page.iter().map(group_mid).collect();
                    if writeln!(stream,"{}",serde_json::json!({"t":"offer","ids":ids,"end":end})).is_err() { return; }
                    let Some(req) = read_frame(&mut reader) else { return };
                    let Some(want) = req["want"].as_array() else { return };
                    for m in &page {
                        let mid = group_mid(m);
                        if mid.is_empty() || !want.iter().any(|id| id == mid) { continue; }
                        let Some((c,n)) = crate::crypto::encrypt_with_key(&group.key,m["text"].as_str().unwrap_or("")) else { return };
                        let frame = serde_json::json!({"t":"group_msg","group_id":gid,"msg_id":mid,
                            "from_id":m["from_id"],"from_nick":m["from_nick"],"ts":m["ts"],
                            "enc":true,"cipher":c,"nonce":n});
                        if writeln!(stream,"{}",frame).is_err() { return; }
                    }
                    after = end;
                }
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
    std::thread::spawn(move || {
        let mut code = String::new();
        let result = (|| -> Result<bool, String> {
            let mut stream = crate::crypto::channel::connect(&peer_ip, peer_port, &peer_id, "pair")
                .map_err(|e| e.to_string())?;
            code = stream.code.clone();
            let hello = serde_json::json!({"t":"pair","id":my_id,"nick":my_nick});
            writeln!(stream, "{}", hello).map_err(|e| e.to_string())?;
            let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
            Ok(confirm_pair(&mut stream, &mut reader, &peer_nick, &peer_ip, peer_port))
        })();
        let (ok, error) = match result {
            Ok(true) => (true, String::new()),
            Ok(false) => (false, "配对未确认".into()),
            Err(error) => (false, error),
        };
        if let Ok(mut g) = shared().lock() {
            g.pair_results.push(PairResult { peer_id, peer_nick, ok, code, error });
        }
    });
    Ok(String::new())
}

fn confirm_pair(stream: &mut crate::crypto::channel::Stream, reader: &mut impl BufRead,
                nick: &str, ip: &str, port: u16) -> bool {
    let key = new_id();
    if let Ok(mut g) = shared().lock() {
        g.pending.push(Pending {
            key: key.clone(), peer_id: stream.peer_id.clone(), peer_nick: nick.into(),
            ip: ip.into(), code: stream.code.clone(), kind: "pair".into(),
            files: Vec::new(), preview: String::new(), group_name: String::new(),
        });
    } else { return false; }
    let accepted = wait_decision(&key) == Some(true);
    let frame = serde_json::json!({"t":"pair_confirm","ok":accepted});
    if writeln!(stream, "{}", frame).is_err() || !accepted
        || !read_frame(reader).is_some_and(|v| v["t"] == "pair_confirm" && v["ok"] == true)
        || !crate::crypto::pin(&stream.peer_id, &stream.peer_key) {
        return false;
    }
    mark_trusted(&stream.peer_id, nick, ip, port);
    true
}

/// 发送消息/文件：立即返回，实际传输在后台线程。
fn send_message_frame(stream: &mut impl Write, reader: &mut impl BufRead, peer_id: &str, text: &str, id: &str) -> bool {
    let Some((cipher, nonce)) = crate::crypto::encrypt(peer_id, text) else { return false };
    let frame = serde_json::json!({"t":"msg","msg_id":id,"enc":true,"cipher":cipher,"nonce":nonce});
    writeln!(stream, "{}", frame).is_ok() && stream.flush().is_ok()
        && read_frame(reader).is_some_and(|v| v["t"] == "receipt" && v["msg_id"] == id)
}

fn send_file_frame(stream: &mut impl Write, reader: &mut impl BufRead, path: &str, id: &str, name: &str, size: u64) -> bool {
    let Ok(file) = File::open(path) else { return false };
    let frame = serde_json::json!({"t":"file","msg_id":id,"name":name,"size":size});
    writeln!(stream, "{}", frame).is_ok()
        && std::io::copy(&mut file.take(size), stream).ok() == Some(size)
        && stream.flush().is_ok()
        && read_frame(reader).is_some_and(|v| v["t"] == "receipt" && v["msg_id"] == id)
}

pub fn send(peer_ip: String, peer_port: u16, peer_id: String, peer_nick: String,
            paths: Vec<String>, text: Option<String>) -> Result<(), String> {
    if !is_trusted(&peer_id) {
        return Err("尚未配对，请先配对".to_string());
    }
    if crate::crypto::peer_key(&peer_id).is_none() {
        return Err(match crate::crypto::status(&peer_id).as_str() {
            "legacy" => "请对方升级闪聊后再验证",
            "changed" => "设备指纹已变化，请重新核对六位数字",
            _ => "请先在联系人中完成双方验证",
        }.into());
    }
    // Persist each file before connecting. The same ID survives lost receipts and restarts.
    for path in &paths {
        let metadata = std::fs::metadata(path).map_err(|e| e.to_string())?;
        if !metadata.is_file() { return Err("只能发送普通文件".into()); }
        let name = Path::new(path).file_name().and_then(|s| s.to_str()).ok_or("文件名无效")?;
        let item = OutboxItem {
            id: new_id(), peer_id: peer_id.clone(), peer_nick: peer_nick.clone(),
            ip: peer_ip.clone(), port: peer_port, text: String::new(), files: vec![path.clone()],
            ts: settings::now_ms(),
        };
        let id = format!("{}-0", item.id);
        settings::append_chat_with_outbox(&peer_id, serde_json::json!({
            "id": id, "peer_id": peer_id, "dir": "out", "type": "file", "name": name,
            "size": metadata.len(), "ts": item.ts, "delivery": "pending"
        }), &item)?;
        if let Ok(mut g) = shared().lock() {
            g.items.push(Item {
                id, peer_id: peer_id.clone(), peer_nick: peer_nick.clone(), name: name.into(),
                size: metadata.len(), sent: 0, dir: "out".into(), done: false, error: String::new(),
            });
        }
    }

    if let Some(t) = text.filter(|t| !t.is_empty()) {
        let item = OutboxItem {
            id: new_id(), peer_id: peer_id.clone(), peer_nick: peer_nick.clone(),
            ip: peer_ip.clone(), port: peer_port, text: t, files: Vec::new(),
            ts: settings::now_ms(),
        };
        let guard = OUTBOX_FLUSH_LOCK.get_or_init(|| Mutex::new(())).lock().map_err(|e| e.to_string())?;
        settings::append_chat_with_outbox(&peer_id, serde_json::json!({
            "id": item.id, "peer_id": peer_id, "dir": "out", "type": "msg",
            "text": item.text, "ts": item.ts, "delivery": "pending"
        }), &item)?;
        drop(guard);
        let target = peer_id.clone();
        let ip = peer_ip.clone();
        std::thread::spawn(move || {
            let _ = flush_outbox(target.clone(), ip, peer_port);
            if load_outbox().iter().any(|pending| pending.id == item.id)
                && relay_dm(&target, &item.text, &item.id, false).unwrap_or(false) {
                if let Ok(_guard) = OUTBOX_FLUSH_LOCK.get_or_init(|| Mutex::new(())).lock() {
                    if load_outbox().iter().any(|pending| pending.id == item.id) {
                        let _ = settings::update_delivery(&target, &item.id, "relayed");
                    }
                }
            }
        });
    }
    if !paths.is_empty() {
        std::thread::spawn(move || { let _ = flush_outbox(peer_id, peer_ip, peer_port); });
    }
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
fn forward_group_msg(target: &str, ip: &str, port: u16, gid: &str, msg_id: &str,
                     from_id: &str, from_nick: &str, text: &str, ts: u64,
                     members: &[crate::groups::Member]) -> Result<(), String> {
    if ip.is_empty() || port == 0 { return Err("成员地址缺失".into()); }
    let mut stream = crate::crypto::channel::connect(ip, port, target, "chat").map_err(|e| e.to_string())?;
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
            None => return Err("群消息加密失败".into()),
        }
    } else { return Err("群密钥缺失".into()); };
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
    let msg_id = new_id();
    mark_seen(&msg_id);

    settings::append_chat(&group_id, vec![serde_json::json!({
        "id": new_id(), "peer_id": group_id, "dir": "out", "type": "msg",
        "text": text, "ts": ts, "from_id": my_id, "from_nick": my_nick,
        "msg_id": msg_id
    })])?;

    // 泛洪：发给所有其他成员，失败的忽略（离线成员靠上线同步补齐）
    for m in grp.members.iter().filter(|m| m.id != my_id) {
        let (ip, port) = fresh_addr(&m.id, &m.ip, m.port);
        let _ = forward_group_msg(&m.id, &ip, port, &group_id, &msg_id, &my_id, &my_nick, &text, ts, &grp.members);
    }
    Ok(())
}

/// 邀请某设备加入群。
pub fn invite_to_group(group_id: String, ip: String, port: u16, target: String) -> Result<serde_json::Value, String> {
    let grp = crate::groups::get(&group_id).ok_or("群不存在")?;
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    if grp.owner_id != my_id || target.is_empty() { return Err("仅群主可以邀请已验证好友".into()) }
    let mut stream = crate::crypto::channel::connect(&ip, port, &target, "chat").map_err(|e| format!("连接失败：{}", e))?;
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
    let mut total = 0usize;
    for m in grp.members.iter().filter(|m| m.id != my_id) {
        // 优先用发现到的最新地址，换网络后 IP 会变
        let (ip, port) = fresh_addr(&m.id, &m.ip, m.port);
        if ip.is_empty() || port == 0 { continue; }
        // 问遍所有成员取并集，重复由 append_chat 去重
        if let Ok(n) = pull_from(&ip, port, &group_id, &my_id, &my_nick, &m.id) {
            total += n;
        }
    }
    Ok(total)
}

/// 从指定成员拉取 since 之后的群消息。
fn pull_from(ip: &str, port: u16, gid: &str, my_id: &str, my_nick: &str, member: &str) -> Result<usize, String> {
    let mut stream = crate::crypto::channel::connect(ip, port, member, "chat").map_err(|e| e.to_string())?;
    stream.set_nodelay(true).ok();
    stream.set_read_timeout(Some(Duration::from_secs(8))).ok();

    let hello = serde_json::json!({"t":"send","id":my_id,"nick":my_nick,"files":[]});
    stream.write_all(format!("{}\n", hello).as_bytes()).map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut resp = String::new();
    let _ = reader.read_line(&mut resp);

    let key = crate::groups::get(gid).ok_or("群不存在")?.key;
    let path = settings::base_dir().join(format!("cursor-{}-{}",hex_id(gid),hex_id(member)));
    let mut after = std::fs::read_to_string(&path).ok().and_then(|s| s.parse::<i64>().ok()).unwrap_or(0);
    writeln!(stream,"{}",serde_json::json!({"t":"group_sync","group_id":gid,"after":after})).map_err(|e| e.to_string())?;
    let mut count = 0;
    while let Some(offer) = read_frame(&mut reader) {
        let end = offer["end"].as_i64().unwrap_or(0);
        let ids = offer["ids"].as_array().ok_or("群同步格式错误")?;
        if end <= after || ids.len()>128 { break; }
        let mut want: std::collections::HashSet<_> = ids.iter().filter_map(|x|x.as_str())
            .filter(|id| !id.is_empty() && !settings::has_message(gid,id)).collect();
        writeln!(stream,"{}",serde_json::json!({"want":want})).map_err(|e|e.to_string())?;
        let mut batch = Vec::new();
        while !want.is_empty() {
            let v = read_frame(&mut reader).ok_or("群同步中断")?;
            let mid = v["msg_id"].as_str().unwrap_or("");
            if v["group_id"]!=gid || v["enc"]!=true || !want.remove(mid) { return Err("群消息不匹配".into()); }
            let text = crate::crypto::decrypt_with_key(&key,v["cipher"].as_str().unwrap_or(""),v["nonce"].as_str().unwrap_or("")).ok_or("解密失败")?;
            batch.push(serde_json::json!({"id":mid,"msg_id":mid,"peer_id":gid,"type":"msg","dir":if v["from_id"]==my_id {"out"} else {"in"},
                "text":text,"ts":v["ts"],"from_id":v["from_id"],"from_nick":v["from_nick"]}));
        }
        count += batch.len();
        if !batch.is_empty() { settings::append_chat(gid,batch)?; }
        after = end;
        let _ = std::fs::write(&path,end.to_string());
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
        let (ip, port) = fresh_addr(&m.id, &m.ip, m.port);
        let _ = push_members(&m.id, &ip, port, &group_id, &my_id, &my_nick, &grp.members);
    }
    Ok(())
}

fn push_members(target: &str, ip: &str, port: u16, gid: &str, my_id: &str, my_nick: &str,
                members: &[crate::groups::Member]) -> Result<(), String> {
    let mut stream = crate::crypto::channel::connect(ip, port, target, "chat").map_err(|e| e.to_string())?;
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


fn load_outbox() -> Vec<OutboxItem> {
    settings::load_outbox::<OutboxItem>()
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
    if crate::crypto::peer_key(&peer_id).is_none() { return Ok(0); }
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
    let mut stream = crate::crypto::channel::connect(&ip, port, &peer_id, "chat").map_err(|e| e.to_string())?;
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
    if !resp.contains("\"ok\":true") { return Err("对方未接受".into()); }
    // 没有待发消息时结束连接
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
            if !send_message_frame(&mut stream, &mut reader, &peer_id, &it.text, &it.id) { break; }
        }

        // 文件：直连传输，逐个发
        for (index, path) in it.files.iter().enumerate() {
            let p = Path::new(path);
            let name = p.file_name().and_then(|x| x.to_str()).unwrap_or("file");
            let size = match std::fs::metadata(p) { Ok(m) => m.len(), Err(_) => { ok = false; continue; } };
            let id = format!("{}-{index}", it.id);
            if !send_file_frame(&mut stream, &mut reader, path, &id, name, size) {
                return Err("未收到文件保存回执，保留待发记录".into());
            }
            settings::append_chat(&peer_id, vec![serde_json::json!({
                "id": id, "peer_id": peer_id, "dir": "out", "type": "file",
                "name": name, "size": size, "ts": settings::now_ms(), "delivery": "delivered"
            })])?;
            settings::update_delivery(&peer_id, &id, "delivered")?;
            if let Ok(mut g) = shared().lock() {
                if let Some(entry) = g.items.iter_mut().find(|entry| entry.id == id) {
                    entry.sent = size;
                    entry.done = true;
                }
            }
        }

        if ok {
            if !it.text.is_empty() && settings::has_message(&peer_id, &it.id) { settings::update_delivery(&peer_id, &it.id, "delivered")?; }
            settings::remove_outbox(&it.id)?;
            sent_ids.push(it.id.clone());
        }
    }
    let _ = stream.write_all(b"{\"t\":\"bye\"}\n");
    let _ = stream.flush();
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
fn relay_frame(item: &RelayItem) -> serde_json::Value {
    let id = shared().lock().map(|g| g.device_id.clone()).unwrap_or_default();
    serde_json::json!({
        "t":"relay_dm","id":id,"to":item.to,"to_key":item.to_key,"from_id":item.from_id,
        "from_nick":item.from_nick,"cipher":item.cipher,"nonce":item.nonce,
        "msg_id":item.msg_id,"ts":item.ts,"depth":item.depth,"holders":item.holders
    })
}

fn forward_relay(item: &RelayItem, peer: &str, ip: &str, port: u16) -> bool {
    let Ok(mut stream) = crate::crypto::channel::connect(ip, port, peer, "chat") else { return false };
    if !stream.same_domain() || writeln!(stream, "{}", relay_frame(item)).is_err() { return false; }
    read_frame(&mut BufReader::new(stream)).is_some_and(|v| v["t"] == "relay_stored" && v["msg_id"] == item.msg_id)
}

fn relay_dm(peer_id: &str, text: &str, msg_id: &str, receipt: bool) -> Result<bool, String> {
    let (my_id, my_nick) = {
        let g = shared().lock().map_err(|e| e.to_string())?;
        (g.device_id.clone(), g.nick.clone())
    };
    let key = crate::crypto::peer_key(peer_id).ok_or("收件人尚未验证")?;
    let payload = serde_json::json!({"id":msg_id,"to":peer_id,"kind":if receipt {"receipt"} else {"msg"},"text":text});
    let (cipher, nonce) = crate::crypto::encrypt(peer_id, &payload.to_string()).ok_or("无法加密中继")?;
    let item = RelayItem {
        to: peer_id.into(), to_key: key, from_id: my_id.clone(), from_nick: my_nick,
        cipher, nonce, msg_id: msg_id.into(), ts: settings::now_ms(), depth: 1, holders: Vec::new(),
    };
    let online = crate::peers_for_sync();
    if receipt && online.iter().any(|(id, ip, port)| id == peer_id && forward_relay(&item,id,ip,*port)) {
        return Ok(true);
    }
    let known = load_relay_lists().lists.get(peer_id).cloned().unwrap_or_default();
    let mut holders = Vec::new();
    for preferred in [true, false] {
        for (id, ip, port) in &online {
            if id == peer_id || id == &my_id || known.contains(id) != preferred
                || crate::crypto::peer_key(id).is_none() { continue; }
            if forward_relay(&item, id, ip, *port) { holders.push(id.clone()); }
        }
        if !holders.is_empty() { break; }
    }
    remember_relay_holders(peer_id, &holders);
    Ok(!holders.is_empty())
}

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
    relay_counts().into_keys().collect()
}

pub fn relay_counts() -> std::collections::BTreeMap<String, usize> {
    let cutoff = settings::now_ms().saturating_sub(604_800_000);
    let mut counts = std::collections::BTreeMap::new();
    for item in load_relay_all() {
        if item.ts >= cutoff && !item.to.is_empty() {
            *counts.entry(item.to).or_default() += 1;
        }
    }
    counts
}

/// 发现层发现设备上线（或 relays 声明变化）时调用：
/// 更新名单；上线或新增持有声明时定向取件，仅上线时补发待发队列。
pub fn on_peer_online(peer_id: &str, relays: &[String], is_new: bool) {
    let pid = peer_id.to_string();
    let relays: Vec<String> = relays.to_vec();
    std::thread::spawn(move || {
        remember_peer_relays(&pid, &relays);
        let (ip, port) = fresh_addr(&pid, "", 0);
        // 新上线设备先补发离线待发队列（不论其是否为中继者）
        if is_new && !ip.is_empty() && port > 0 {
            let _ = flush_outbox(pid.clone(), ip.clone(), port);
            // 缓存可能在发现恢复前已存在，好友上线时补齐第二跳。
            if crate::crypto::peer_key(&pid).is_some() {
                for mut item in load_relay_all().into_iter()
                    .filter(|it| it.depth == 1 && it.from_id != pid && it.to != pid) {
                    item.depth = 2;
                    forward_relay(&item, &pid, &ip, port);
                }
            }
        }
        let my_id = shared().lock().map(|g| g.device_id.clone()).unwrap_or_default();
        if my_id.is_empty() || pid == my_id { return; }
        let known = load_relay_lists().lists.get(&my_id).cloned().unwrap_or_default();
        let holds_for_me = relays.iter().any(|t| t == &my_id);
        // 名单为空时任何新上线设备都问一句（兼容不声明 relays 的旧中继）
        if !holds_for_me && (!is_new || (!known.is_empty() && !known.contains(&pid))) { return; }
        if ip.is_empty() || port == 0 { return; }
        let _ = pull_from_holder(&pid, &ip, port, &my_id);
    });
}

// ==================== 中继密文存储（每人都是数据节点） ====================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RelayItem {
    pub to: String,
    #[serde(default)]
    pub to_key: String,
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

static RELAY_STORE_LOCK: Mutex<()> = Mutex::new(());

fn store_relay(item: RelayItem) -> Result<(), String> {
    let _guard = RELAY_STORE_LOCK.lock().map_err(|e| e.to_string())?;
    let mut items = load_relay_all();
    if let Some(existing) = items.iter().find(|it| it.msg_id == item.msg_id && it.from_id == item.from_id && it.to == item.to) {
        return if existing.to_key == item.to_key { Ok(()) } else { Err("中继收件人密钥不匹配".into()) };
    }
    items.push(item);
    save_relay_all(&items)
}

fn acknowledge_relay(item: &RelayItem) -> Result<(), String> {
    let _guard = RELAY_STORE_LOCK.lock().map_err(|e| e.to_string())?;
    let mut items = load_relay_all();
    items.retain(|it| it.msg_id != item.msg_id || it.from_id != item.from_id || it.to != item.to || it.to_key != item.to_key);
    save_relay_all(&items)
}

fn save_relay_all(items: &[RelayItem]) -> Result<(), String> {
    let path = relay_path();
    let temp = path.with_extension(format!("{}.tmp", new_id()));
    let result = (|| -> Result<(), Box<dyn std::error::Error>> {
        let mut file = File::options().write(true).create_new(true).open(&temp)?;
        serde_json::to_writer(&mut file, &items)?;
        file.sync_all()?;
        std::fs::rename(&temp, path)?;
        Ok(())
    })();
    if result.is_err() { let _ = std::fs::remove_file(&temp); }
    result.map_err(|e| e.to_string())
}

fn pull_relay(holder: &str, ip: &str, port: u16, target_id: &str) -> Result<usize, String> {
    let mut stream = crate::crypto::channel::connect(ip, port, holder, "fetch").map_err(|e| e.to_string())?;
    if !stream.same_domain() { return Err("中继设备不在同一域".into()); }
    writeln!(stream, "{}", serde_json::json!({"t":"relay_fetch","id":target_id,"to":target_id}))
        .map_err(|e| e.to_string())?;
    let mut reader = BufReader::new(stream.try_clone().map_err(|e| e.to_string())?);
    let mut got = 0;
    while let Some(frame) = read_frame(&mut reader) {
        if frame["t"] == "relay_end" { return Ok(got); }
        if frame["t"] != "relay_dm" { return Err("中继帧无效".into()); }
        let origin = frame["from_id"].as_str().unwrap_or("");
        let id = frame["msg_id"].as_str().unwrap_or("");
        let existed = settings::has_message(origin, id);
        let accepted = process_relay_dm(&frame, holder, true);
        if !existed && settings::has_message(origin, id) { got += 1; }
        let reply = serde_json::json!({"t":if accepted {"relay_ack"} else {"relay_retry"},"msg_id":id});
        writeln!(stream, "{}", reply).map_err(|e| e.to_string())?;
    }
    Err("中继拉取中断".into())
}

/// 从单个持有者拉取并更新「目标|持有者」水位与名单；连接失败返回 None。
fn pull_from_holder(holder_id: &str, ip: &str, port: u16, target_id: &str) -> Option<usize> {
    pull_relay(holder_id, ip, port, target_id).ok()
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
    let mut queried = std::collections::HashSet::new();
    let mut total = 0;
    for preferred in [true, false] {
        for (holder, ip, port) in &online {
            if known.contains(holder) == preferred && queried.insert(holder) {
                total += pull_from_holder(holder, ip, *port, my_id).unwrap_or(0);
            }
        }
    }
    total
}


/// 取件不要求收件人与持有者配对；缓存和转发要求当前一跳为已验证好友。
fn process_relay_dm(v: &serde_json::Value, peer_id: &str, fetched: bool) -> bool {
    let Ok(mut item) = serde_json::from_value::<RelayItem>(v.clone()) else { return false };
    if item.msg_id.is_empty() || item.to.is_empty() || item.to_key.is_empty() || item.from_id.is_empty()
        || item.cipher.is_empty() || item.nonce.is_empty() || !(1..=2).contains(&item.depth) { return false; }
    let my_id = shared().lock().map(|g| g.device_id.clone()).unwrap_or_default();
    if item.to == my_id {
        if item.to_key != crate::crypto::my_public() || crate::crypto::peer_key(&item.from_id).is_none() { return false; }
        let Some(clear) = crate::crypto::decrypt(&item.from_id, &item.cipher, &item.nonce) else { return false };
        let Ok(payload) = serde_json::from_str::<serde_json::Value>(&clear) else { return false };
        if payload["id"] != item.msg_id || payload["to"] != my_id { return false; }
        let text = payload["text"].as_str().unwrap_or("");
        match payload["kind"].as_str() {
            Some("receipt") => {
                let Ok(_guard) = OUTBOX_FLUSH_LOCK.get_or_init(|| Mutex::new(())).lock() else { return false };
                if load_outbox().iter().any(|it| it.id == text && it.peer_id == item.from_id)
                    && ((settings::has_message(&item.from_id, text) && settings::update_delivery(&item.from_id, text, "delivered").is_err())
                        || settings::remove_outbox(text).is_err()) { return false; }
            }
            Some("msg") => {
                let existed = settings::has_message(&item.from_id, &item.msg_id);
                if settings::append_chat(&item.from_id, vec![serde_json::json!({
                    "id":item.msg_id,"msg_id":item.msg_id,"peer_id":item.from_id,"dir":"in",
                    "type":"msg","text":text,"ts":item.ts,"relayed":true
                })]).is_err() { return false; }
                if !existed {
                    if let Ok(mut g) = shared().lock() {
                        g.inbox.push(ChatMsg { id:item.msg_id.clone(), peer_id:item.from_id.clone(),
                            dir:"in".into(),text:text.into(),ts:item.ts });
                    }
                    crate::notify_background(&item.from_id, &item.from_nick, text);
                }
                if fetched {
                    return relay_dm(&item.from_id, &item.msg_id, &format!("receipt-{}",item.msg_id), true).unwrap_or(false);
                }
                std::thread::spawn(move || {
                    let _ = relay_dm(&item.from_id, &item.msg_id, &format!("receipt-{}",item.msg_id), true);
                });
            }
            _ => return false,
        }
        return true;
    }
    if fetched || crate::crypto::peer_key(peer_id).is_none() || (item.depth == 1 && item.from_id != peer_id) { return false; }
    item.holders = vec![my_id.clone()];
    if store_relay(item.clone()).is_err() { return false; }
    if item.depth == 1 {
        let source = peer_id.to_owned();
        item.depth = 2;
        std::thread::spawn(move || {
            for (id, ip, port) in crate::peers_for_sync() {
                if id != source && id != item.to && id != my_id && crate::crypto::peer_key(&id).is_some() {
                    forward_relay(&item, &id, &ip, port);
                }
            }
        });
    }
    true
}

fn group_mid(m:&serde_json::Value)->&str {
    m["msg_id"].as_str().filter(|s| !s.is_empty()).or_else(||m["id"].as_str()).unwrap_or("")
}
fn hex_id(s:&str)->String { s.bytes().map(|b|format!("{:02x}",b)).collect() }
fn read_frame(r:&mut impl BufRead)->Option<serde_json::Value>{
    let mut line=String::new();
    r.read_line(&mut line).ok()?;
    serde_json::from_str(&line).ok()
}
