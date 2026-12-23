use super::{base_dir, now_ms};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;
use std::{fs, path::Path, sync::Once, time::Duration};
type DbResult<T> = Result<T, Box<dyn std::error::Error>>;
fn get(c: &Connection, k: &str) -> DbResult<Option<String>> {
    Ok(
        c.query_row("SELECT v FROM metadata WHERE k=?", [k], |r| r.get(0))
            .optional()?,
    )
}
fn put(c: &Connection, k: &str, v: &str) -> DbResult<()> {
    c.execute("INSERT OR REPLACE INTO metadata VALUES(?,?)", [k, v])?;
    Ok(())
}
// Structural identity keeps legacy records without IDs deduplicated across JSON encoders.
fn message_key(c: &Connection, m: &Value) -> DbResult<String> {
    if let Some(key) = ["msg_id", "id"]
        .iter()
        .find_map(|k| m[*k].as_str().filter(|v| !v.is_empty()))
    {
        return Ok(key.to_owned());
    }
    let mut stmt =
        c.prepare_cached("SELECT fullkey,type,atom FROM json_tree(?) ORDER BY fullkey")?;
    let mut rows = stmt.query([m.to_string()])?;
    let mut parts = Vec::new();
    while let Some(row) = rows.next()? {
        let path: String = row.get(0)?;
        let mut kind: String = row.get(1)?;
        let atom = match kind.as_str() {
            "integer" => {
                kind = "number".into();
                row.get::<_, i64>(2)?.to_string()
            }
            "real" => {
                kind = "number".into();
                let f: f64 = row.get(2)?;
                if f >= i64::MIN as f64 && f < -(i64::MIN as f64) && f.fract() == 0.0 {
                    (f as i64).to_string()
                } else {
                    format!("f{:016x}", f.to_bits())
                }
            }
            "text" => row.get::<_, String>(2)?,
            "true" => "1".into(),
            "false" => "0".into(),
            _ => String::new(),
        };
        parts.push([path, kind, atom]);
    }
    Ok(format!("legacy:{}", serde_json::to_string(&parts)?))
}
fn insert(c: &Connection, id: &str, items: &[Value]) -> DbResult<()> {
    let mut stmt = c.prepare_cached(
        "INSERT INTO messages(chat,mid,ts,body) VALUES(?,?,?,?) ON CONFLICT(chat,mid) DO NOTHING",
    )?;
    for item in items {
        let mut m = item.clone();
        if !m.is_object() {
            return Err("invalid chat record".into());
        }
        m.as_object_mut().unwrap().remove("_seq");
        let body = m.to_string();
        let key = message_key(c, &m)?;
        stmt.execute(params![id, key, m["ts"].as_u64().unwrap_or(0), body])?;
    }
    Ok(())
}
fn backup(path: &Path, root: &Path) -> DbResult<Vec<Value>> {
    let bytes = fs::read(path)?;
    let dest = root.join("history-backup").join(path.strip_prefix(root)?);
    fs::create_dir_all(dest.parent().unwrap())?;
    fs::write(&dest, &bytes)?;
    if fs::read(dest)? != bytes {
        return Err("backup mismatch".into());
    }
    Ok(serde_json::from_slice(&bytes)?)
}
fn migrate(c: &mut Connection) -> DbResult<()> {
    let root = base_dir();
    let tx = c.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    tx.execute_batch(include_str!("history.sql"))?;
    if get(&tx, "version")?.is_none() {
        let dir = root.join("chats");
        if dir.try_exists()? {
            for entry in fs::read_dir(dir)? {
                let p = entry?.path();
                if p.extension().and_then(|x| x.to_str()) != Some("json") {
                    continue;
                }
                let id = p
                    .file_stem()
                    .and_then(|x| x.to_str())
                    .ok_or("bad filename")?;
                let rows = backup(&p, &root)?;
                insert(&tx, id, &rows)?;
                let n: usize =
                    tx.query_row("SELECT count(*) FROM messages WHERE chat=?", [id], |r| {
                        r.get(0)
                    })?;
                let mut keys = std::collections::HashSet::new();
                for item in &rows {
                    let mut m = item.clone();
                    if let Some(obj) = m.as_object_mut() {
                        obj.remove("_seq");
                    }
                    keys.insert(message_key(&tx, &m)?);
                }
                let expected = keys.len();
                if n != expected {
                    return Err("history count mismatch".into());
                }
            }
        }
        let p = root.join("outbox.json");
        if p.try_exists()? {
            let rows = backup(&p, &root)?;
            if rows.iter().any(|v| !v.is_object()) {
                return Err("invalid outbox record".into());
            }
            save_queue(&tx, &rows)?;
        }
        put(&tx, "version", "1")?;
    }
    tx.commit()?;
    Ok(())
}
fn open() -> DbResult<Connection> {
    let root = base_dir();
    fs::create_dir_all(&root)?;
    let mut c = Connection::open(root.join("history.sqlite3"))?;
    c.busy_timeout(Duration::from_secs(30))?;
    c.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;")?;
    let version = c
        .query_row("SELECT v FROM metadata WHERE k='version'", [], |r| {
            r.get::<_, String>(0)
        })
        .optional();
    if !matches!(version, Ok(Some(_))) {
        migrate(&mut c)?;
    }
    static START: Once = Once::new();
    START.call_once(|| {
        std::thread::spawn(|| loop {
            std::thread::sleep(Duration::from_secs(60));
            let _ = cleanup();
        });
    });
    Ok(c)
}
fn write(f: impl FnOnce(&Connection) -> DbResult<()>) -> Result<(), String> {
    (|| -> DbResult<()> {
        let mut c = open()?;
        let tx = c.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        f(&tx)?;
        tx.commit()?;
        Ok(())
    })()
    .map_err(|e| e.to_string())
}
fn read<T: Default>(f: impl FnOnce(&Connection) -> DbResult<T>) -> T {
    open().and_then(|c| f(&c)).unwrap_or_else(|e| {
        eprintln!("history: {e}");
        T::default()
    })
}
pub fn append_chat(id: &str, items: Vec<Value>) -> Result<(), String> {
    write(|c| insert(c, id, &items))
}
pub fn update_chat(id: &str, msg_id: &str, fields: Value) -> Result<(), String> {
    write(|c| {
        let changed = c.execute("UPDATE messages SET body=json_patch(body,?) WHERE chat=? AND mid=? AND body IS NOT NULL", [fields.to_string().as_str(),id,msg_id])?;
        if changed == 0 {
            return Err("message not found".into());
        }
        Ok(())
    })
}
fn save_queue<T: Serialize>(c: &Connection, items: &[T]) -> DbResult<()> {
    let json = serde_json::to_string(items)?;
    put(c, "outbox", &json)?;
    if get(c, "outbox")?.as_ref() != Some(&json) {
        return Err("outbox mismatch".into());
    }
    Ok(())
}
pub fn load_outbox<T: DeserializeOwned>() -> Vec<T> {
    read(|c| {
        Ok(serde_json::from_str(
            &get(c, "outbox")?.unwrap_or_else(|| "[]".into()),
        )?)
    })
}
pub fn save_outbox<T: Serialize>(items: &[T]) -> Result<(), String> {
    write(|c| save_queue(c, items))
}
pub fn enqueue(id: &str, message: Value, item: &impl Serialize) -> Result<(), String> {
    write(|c| {
        let mut q: Vec<Value> =
            serde_json::from_str(&get(c, "outbox")?.unwrap_or_else(|| "[]".into()))?;
        let v = serde_json::to_value(item)?;
        if !q.iter().any(|i| i["id"] == v["id"]) {
            q.push(v);
            save_queue(c, &q)?
        }
        insert(c, id, &[message])
    })
}
fn page(c: &Connection, id: &str, cursor: i64, n: i64, forward: bool) -> DbResult<Vec<Value>> {
    let mut s=c.prepare_cached(if forward{"SELECT seq,body FROM messages WHERE chat=? AND body IS NOT NULL AND seq>? ORDER BY seq LIMIT ?"}else{"SELECT seq,body FROM messages WHERE chat=? AND body IS NOT NULL AND seq<? ORDER BY seq DESC LIMIT ?"})?;
    let mut rows = s.query(params![id, cursor, n])?;
    let mut result = vec![];
    while let Some(row) = rows.next()? {
        let body: String = row.get(1)?;
        let Ok(mut m) = serde_json::from_str::<Value>(&body) else {
            continue;
        };
        if !m.is_object() {
            continue;
        }
        m["_seq"] = row.get::<_, i64>(0)?.into();
        result.push(m)
    }
    if !forward {
        result.reverse()
    }
    Ok(result)
}
pub fn chat_page(id: &str, before: Option<i64>, limit: usize) -> Vec<Value> {
    read(|c| {
        page(
            c,
            id,
            before.unwrap_or(i64::MAX),
            limit.clamp(1, 500) as i64,
            false,
        )
    })
}
pub fn chat_after(id: &str, after: i64, limit: usize) -> Vec<Value> {
    read(|c| page(c, id, after, limit.clamp(1, 500) as i64, true))
}
pub fn load_chat(id: &str) -> Vec<Value> {
    read(|c| page(c, id, 0, -1, true))
}
pub fn summaries(ids: &[&str]) -> Vec<Option<Value>> {
    read(|c| {
        ids.iter()
            .map(|id| Ok(page(c, id, i64::MAX, 1, false)?.pop()))
            .collect()
    })
}
pub fn chat_stats() -> Vec<(String, u64, usize)> {
    read(|c| {
        let mut s=c.prepare("SELECT chat,sum(length(cast(body as blob))),count(*) FROM messages WHERE body IS NOT NULL GROUP BY chat")?;
        let rows = s.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        Ok(rows.collect::<Result<_, _>>()?)
    })
}
pub fn clear_chat(id: &str) -> Result<(), String> {
    write(|c| {
        c.execute(
            "UPDATE messages SET body=NULL WHERE chat=? AND body IS NOT NULL",
            [id],
        )?;
        Ok(())
    })
}
pub fn retention() -> Value {
    read(|c| {
        Ok(serde_json::from_str(&get(c, "policy")?.unwrap_or_else(
            || r#"{"mode":"forever","value":0}"#.into(),
        ))?)
    })
}
pub fn set_retention(mode: &str, value: i64) -> Result<(), String> {
    if mode != "forever"
        && (!matches!(mode, "days" | "count") || !(1..=i32::MAX as i64).contains(&value))
    {
        return Err("invalid retention".into());
    }
    write(|c| {
        put(
            c,
            "policy",
            &serde_json::json!({"mode":mode,"value":value}).to_string(),
        )
    })?;
    std::thread::spawn(|| {
        let _ = cleanup();
    });
    Ok(())
}
pub fn cleanup() -> DbResult<()> {
    let mut c = open()?;
    let Some(policy) = get(&c, "policy")? else {
        return Ok(());
    };
    let p: Value = serde_json::from_str(&policy)?;
    let n = p["value"].as_i64().ok_or("bad policy")?;
    if p["mode"] != "forever" && !(1..=i32::MAX as i64).contains(&n) {
        return Err("bad policy".into());
    }
    let mut jobs = vec![];
    match p["mode"].as_str() {
        Some("days") => jobs.push((String::new(), now_ms() as i64 - n * 86400000)),
        Some("count") => {
            let mut s = c.prepare("SELECT DISTINCT chat FROM messages WHERE body IS NOT NULL")?;
            for id in s.query_map([], |r| r.get::<_, String>(0))? {
                let id = id?;
                if let Some(seq)=c.query_row("SELECT seq FROM messages WHERE chat=? AND body IS NOT NULL ORDER BY seq DESC LIMIT 1 OFFSET ?",params![id,n-1],|r|r.get(0)).optional()?{jobs.push((id,seq))}
            }
        }
        _ => return Ok(()),
    }
    for (id, bound) in jobs {
        loop {
            let tx = c.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            if get(&tx, "policy")?.as_ref() != Some(&policy) {
                return Ok(());
            }
            let count = if p["mode"] == "days" {
                tx.execute("UPDATE messages SET body=NULL WHERE seq IN(SELECT seq FROM messages WHERE body IS NOT NULL AND coalesce(json_extract(CASE WHEN json_valid(body) THEN body ELSE '{}' END,'$.delivery'),'') NOT IN ('pending','relayed') AND ts<? LIMIT 500)",[bound])?
            } else {
                tx.execute("UPDATE messages SET body=NULL WHERE seq IN(SELECT seq FROM messages WHERE body IS NOT NULL AND coalesce(json_extract(CASE WHEN json_valid(body) THEN body ELSE '{}' END,'$.delivery'),'') NOT IN ('pending','relayed') AND chat=? AND seq<? LIMIT 500)",params![id,bound])?
            };
            tx.commit()?;
            if count < 500 {
                break;
            }
            std::thread::yield_now();
        }
    }
    Ok(())
}
pub fn has_message(id: &str, msg_id: &str) -> bool {
    read(|c| {
        Ok(c.query_row(
            "SELECT EXISTS(SELECT 1 FROM messages WHERE chat=? AND mid=?)",
            [id, msg_id],
            |r| r.get(0),
        )?)
    })
}

/// Atomically persist a message and its pending delivery record.
pub fn append_chat_with_outbox<T: Serialize>(
    id: &str,
    message: Value,
    item: &T,
) -> Result<(), String> {
    enqueue(id, message, item)
}
pub fn remove_outbox(id: &str) -> Result<(), String> {
    write(|c| {
        let mut q: Vec<Value> =
            serde_json::from_str(&get(c, "outbox")?.unwrap_or_else(|| "[]".into()))?;
        q.retain(|v| v["id"].as_str() != Some(id));
        save_queue(c, &q)
    })
}
pub fn update_delivery(chat: &str, id: &str, delivery: &str) -> Result<(), String> {
    update_chat(chat, id, serde_json::json!({"delivery": delivery}))
}
