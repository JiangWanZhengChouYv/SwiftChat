//! 端到端加密：X25519 密钥交换 + AES-256-GCM。
//! 消息在中继设备上始终是密文，中继无法解密。

use aes_gcm::{aead::{Aead, KeyInit, OsRng, rand_core::RngCore}, Aes256Gcm, Nonce};
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use x25519_dalek::{PublicKey, StaticSecret};

#[derive(Serialize, Deserialize, Default)]
pub struct Keys {
    /// 本机长期私钥（base64）
    pub secret: String,
    /// 本机公钥（base64）
    pub public: String,
    /// 已配对设备的公钥
    #[serde(default)] pub verified: HashMap<String,String>,
    #[serde(default)] pub account_id: Option<String>,
    pub peers: HashMap<String, String>,
}


fn keys_path() -> PathBuf { crate::settings::base_dir().join("keys.json") }

static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
pub fn load_keys() -> Keys {
    let _guard=LOCK.lock().unwrap();
    read_keys()
}
fn read_keys()->Keys {
    let mut k: Keys = fs::read_to_string(keys_path())
        .ok()
        .and_then(|v| serde_json::from_str(&v).ok())
        .unwrap_or_default();
    if k.secret.is_empty() || k.public.is_empty() {
        let mut raw = [0u8; 32];
        OsRng.fill_bytes(&mut raw);
        let secret = StaticSecret::from(raw);
        let public = PublicKey::from(&secret);
        k.secret = B64.encode(raw);
        k.public = B64.encode(public.as_bytes());
        let _ = save_keys(&k);
    }
    k
}

fn save_keys(k: &Keys) -> Result<(), String> {
    let p = keys_path();
    if let Some(d) = p.parent() { fs::create_dir_all(d).map_err(|e| e.to_string())?; }
    fs::write(&p, serde_json::to_string_pretty(k).map_err(|e| e.to_string())?)
        .map_err(|e| e.to_string())
}

/// 本机公钥（配对时交换给对方）。
pub fn my_public() -> String { load_keys().public }

#[path="channel.rs"] pub mod channel;
use std::sync::{Mutex,LazyLock};
use sha2::{Digest,Sha256};
static PATTERN:Mutex<String>=Mutex::new(String::new());
static STATE:LazyLock<Mutex<HashMap<String,String>>>=LazyLock::new(Default::default);
pub fn set_pattern(p:String){*PATTERN.lock().unwrap()=p}
pub fn pattern()->String{PATTERN.lock().unwrap().clone()}
pub fn pattern_tag() -> String {
    let value = pattern();
    if value.is_empty() { String::new() } else { digest(&format!("SwiftChat-discovery-v2:{value}")) }
}
pub fn known(id:&str)->bool{crate::settings::load().peers.iter().any(|p|p.id==id && p.trusted)}
pub fn digest(v:&str)->String{format!("{:x}",Sha256::digest(v.as_bytes()))}
pub fn fingerprint(id:&str)->String{
 let k=load_keys();
 if id.is_empty(){digest(&k.public)}else{k.peers.get(id).map(|v|digest(v)).unwrap_or_default()}
}
pub fn observe(id:&str,fp:&str){
 let k=load_keys();
 let mut g=STATE.lock().unwrap();
 if fp.is_empty(){g.insert(id.into(),"legacy".into());}
 else if k.verified.get(id).is_some_and(|v|v!=fp){g.insert(id.into(),"changed".into());}
 else if g.get(id).is_some_and(|v|v=="legacy"){g.remove(id);}
}
pub fn status(id:&str)->String{
 if let Some(v)=STATE.lock().unwrap().get(id){return v.clone()}
 if !known(id){return "new".into()}
 let k=load_keys();
 if k.verified.get(id).is_some_and(|v|Some(v)==k.peers.get(id).map(|x|digest(x)).as_ref()){"verified"}else{"pending"}.into()
}
pub fn peer_key(id:&str)->Option<String>{
 if status(id)!="verified"{return None}
 load_keys().peers.get(id).cloned()
}
pub fn pin(id:&str,key:&str)->bool{
 let _g=LOCK.lock().unwrap();
 let mut k=read_keys();
 k.peers.insert(id.into(),key.into());
 k.verified.insert(id.into(),digest(key));
 if save_keys(&k).is_err(){return false}
 STATE.lock().unwrap().remove(id);true
}
/// 计算与某设备的共享密钥。
fn shared_key(peer_id: &str) -> Option<[u8; 32]> {
    let k = load_keys();
    let peer_pub = peer_key(peer_id)?;
    let mut raw = [0u8; 32];
    let sec_raw = B64.decode(&k.secret).ok()?;
    let pub_raw = B64.decode(peer_pub).ok()?;
    if sec_raw.len() != 32 || pub_raw.len() != 32 { return None; }
    raw.copy_from_slice(&sec_raw);
    let secret = StaticSecret::from(raw);
    let mut pk = [0u8; 32];
    pk.copy_from_slice(&pub_raw);
    let shared = secret.diffie_hellman(&PublicKey::from(pk));
    shared.was_contributory().then_some(*shared.as_bytes())
}

/// 加密：返回 (base64 密文, base64 nonce)。
pub fn encrypt(peer_id: &str, plaintext: &str) -> Option<(String, String)> {
    let key = shared_key(peer_id)?;
    let cipher = Aes256Gcm::new_from_slice(&key).ok()?;
    let mut nonce_bytes = [0u8; 12];
    OsRng.fill_bytes(&mut nonce_bytes);
    let nonce = Nonce::from_slice(&nonce_bytes);
    let ct = cipher.encrypt(nonce, plaintext.as_bytes()).ok()?;
    Some((B64.encode(ct), B64.encode(nonce_bytes)))
}

/// 解密。
pub fn decrypt(peer_id: &str, cipher_b64: &str, nonce_b64: &str) -> Option<String> {
    let key = shared_key(peer_id)?;
    let cipher = Aes256Gcm::new_from_slice(&key).ok()?;
    let ct = B64.decode(cipher_b64).ok()?;
    let nb = B64.decode(nonce_b64).ok()?;
    if nb.len() != 12 { return None; }
    let nonce = Nonce::from_slice(&nb);
    let pt = cipher.decrypt(nonce, ct.as_ref()).ok()?;
    String::from_utf8(pt).ok()
}

/// 是否已与某设备建立加密通道。
pub fn has_key(peer_id: &str) -> bool {
    peer_key(peer_id).is_some()
}


// ---------- 对称密钥加解密（群消息） ----------

/// 用给定 base64 密钥加密。
pub fn encrypt_with_key(key_b64: &str, plaintext: &str) -> Option<(String, String)> {
    let key = B64.decode(key_b64).ok()?;
    if key.len() != 32 { return None; }
    let cipher = Aes256Gcm::new_from_slice(&key).ok()?;
    let mut nonce_bytes = [0u8; 12];
    OsRng.fill_bytes(&mut nonce_bytes);
    let nonce = Nonce::from_slice(&nonce_bytes);
    let ct = cipher.encrypt(nonce, plaintext.as_bytes()).ok()?;
    Some((B64.encode(ct), B64.encode(nonce_bytes)))
}

/// 用给定 base64 密钥解密。
pub fn decrypt_with_key(key_b64: &str, cipher_b64: &str, nonce_b64: &str) -> Option<String> {
    let key = B64.decode(key_b64).ok()?;
    if key.len() != 32 { return None; }
    let cipher = Aes256Gcm::new_from_slice(&key).ok()?;
    let ct = B64.decode(cipher_b64).ok()?;
    let nb = B64.decode(nonce_b64).ok()?;
    if nb.len() != 12 { return None; }
    let nonce = Nonce::from_slice(&nb);
    let pt = cipher.decrypt(nonce, ct.as_ref()).ok()?;
    String::from_utf8(pt).ok()
}
