// SC2: commit client hello before receiving server randomness (six-digit SAS).
// HKDF binds the exact wire transcript, roles and four X25519 outputs.
use super::*;
use std::{io::{self,Read,Write},net::TcpStream,sync::Arc,time::Duration};
use hkdf::Hkdf;
fn bad()->io::Error{io::Error::other("协议、指纹或握手验证失败")}
fn put(s:&mut TcpStream,b:&[u8])->io::Result<()>{
 s.write_all(&(b.len() as u32).to_be_bytes())?;s.write_all(b)
}
fn get(s:&mut TcpStream,max:usize)->io::Result<Vec<u8>>{
 let mut n=[0;4];s.read_exact(&mut n)?;let n=u32::from_be_bytes(n) as usize;
 if n==0||n>max{return Err(bad())}let mut b=vec![0;n];s.read_exact(&mut b)?;Ok(b)
}
struct Direction { cipher:Aes256Gcm,counter:u64,buf:io::Cursor<Vec<u8>> }
impl Direction{
 fn nonce(&mut self)->io::Result<[u8;12]>{
 self.counter=self.counter.checked_add(1).ok_or_else(bad)?;
 let mut n=[0;12];n[4..].copy_from_slice(&self.counter.to_be_bytes());Ok(n)
 }
}
#[derive(Clone)]
pub struct Stream{
 socket:Arc<TcpStream>,rx:Arc<Mutex<Direction>>,tx:Arc<Mutex<Direction>>,
 pub peer_id:String,pub peer_key:String,pub mode:String,pub code:String
}
impl Stream{
 // Domains in the desktop settings use the first three IPv4 octets.
 pub fn same_domain(&self) -> bool {
     match (self.socket.local_addr(), self.socket.peer_addr()) {
         (Ok(std::net::SocketAddr::V4(a)), Ok(std::net::SocketAddr::V4(b))) =>
             a.ip().octets()[..3] == b.ip().octets()[..3],
         _ => false,
     }
 }
 pub fn try_clone(&self)->io::Result<Self>{Ok(self.clone())}
 pub fn set_read_timeout(&self,t:Option<Duration>)->io::Result<()>{self.socket.set_read_timeout(t)}
 pub fn set_write_timeout(&self,t:Option<Duration>)->io::Result<()>{self.socket.set_write_timeout(t)}
 pub fn set_nodelay(&self,b:bool)->io::Result<()>{self.socket.set_nodelay(b)}
 pub fn peer_addr(&self)->io::Result<std::net::SocketAddr>{self.socket.peer_addr()}
}
impl Write for Stream{
 fn flush(&mut self)->io::Result<()>{Ok(())}
 fn write(&mut self,b:&[u8])->io::Result<usize>{
 if b.is_empty(){return Ok(0)}
 let mut d=self.tx.lock().unwrap();let n=d.nonce()?;let len=b.len().min(65536);
 let ct=d.cipher.encrypt(Nonce::from_slice(&n),&b[..len]).map_err(|_|bad())?;
 put(&mut self.socket.try_clone()?,&ct)?;Ok(len)
 }
}
impl Read for Stream{
 fn read(&mut self,b:&mut[u8])->io::Result<usize>{
 if b.is_empty(){return Ok(0)}
 let mut d=self.rx.lock().unwrap();
 if d.buf.position() as usize==d.buf.get_ref().len(){
 let ct=get(&mut self.socket.try_clone()?,65552)?;let n=d.nonce()?;
 let pt=d.cipher.decrypt(Nonce::from_slice(&n),ct.as_ref()).map_err(|_|bad())?;
 if pt.is_empty(){return Err(bad())}d.buf=io::Cursor::new(pt);
 }
 d.buf.read(b)
 }
}
pub fn connect(ip:&str,port:u16,id:&str,mode:&str)->io::Result<Stream>{
 let addr=std::net::SocketAddr::new(ip.parse().map_err(|_|bad())?,port);
 let id=if id.is_empty(){crate::runtime::peers().into_iter().find(|p|p.ip==ip&&p.port==port).ok_or_else(bad)?.id}else{id.into()};
 handshake(TcpStream::connect_timeout(&addr,Duration::from_secs(5))?,Some((&id,mode)))
}
pub fn accept(s:TcpStream)->io::Result<Stream>{handshake(s,None)}
fn handshake(mut s:TcpStream,dest:Option<(&str,&str)>)->io::Result<Stream>{
 s.set_nodelay(true)?;s.set_read_timeout(Some(Duration::from_secs(6)))?;s.set_write_timeout(Some(Duration::from_secs(6)))?;
 let client=dest.is_some();
 let k=load_keys();let id=crate::settings::load().device_id;
 let decode=|v:&str|->io::Result<[u8;32]>{B64.decode(v).map_err(|_|bad())?.try_into().map_err(|_|bad())};
 let sk=StaticSecret::from(decode(&k.secret)?);
 if PublicKey::from(&sk).to_bytes()!=decode(&k.public)?{return Err(bad())}
 let ek=StaticSecret::random_from_rng(OsRng);
 let hello=serde_json::to_vec(&serde_json::json!({"v":2,"id":id,"pk":k.public,"ep":B64.encode(PublicKey::from(&ek).as_bytes()),"pattern":pattern_tag(),"account_id":k.account_id}))?;
 let (a,b,mode)=if let Some((_,mode))=dest{
 let mut c=format!("SC2:{mode}:").into_bytes();c.extend(Sha256::digest(&hello));put(&mut s,&c)?;
 let b=get(&mut s,2048)?;put(&mut s,&hello)?;(hello,b,mode.to_owned())
 }else{
 let c=get(&mut s,64)?;if c.len()<38||!c.starts_with(b"SC2:")||c[c.len()-33]!=58{return Err(bad())}
 let mode=String::from_utf8(c[4..c.len()-33].into()).map_err(|_|bad())?;
 put(&mut s,&hello)?;let a=get(&mut s,2048)?;
 if Sha256::digest(&a)[..]!=c[c.len()-32..]{return Err(bad())}(a,hello,mode)
 };
 let h:serde_json::Value=serde_json::from_slice(if client{&b}else{&a})?;
 let pid=h["id"].as_str().ok_or_else(bad)?;
 let pk=h["pk"].as_str().ok_or_else(bad)?;
 if h["v"]!=2||pid.is_empty()||pid==id||pk==k.public||dest.is_some_and(|(i,_)|i!=pid){return Err(bad())}
 match mode.as_str(){
 "pair" if known(pid)||(!pattern_tag().is_empty()&&h["pattern"]==pattern_tag())=>(),
 "fetch" if !known(pid)=>(),
 "chat"|"probe"|"fetch" if peer_key(pid).as_deref()==Some(pk)=>(),
 _=>return Err(bad())
 }
 let p=PublicKey::from(decode(pk)?);let e=PublicKey::from(decode(h["ep"].as_str().ok_or_else(bad)?)?);
 let mut dh=[ek.diffie_hellman(&e),sk.diffie_hellman(&p),ek.diffie_hellman(&p),sk.diffie_hellman(&e)];
 if !client{dh.swap(2,3)}
 let mut ikm=Vec::new();for x in dh{if !x.was_contributory(){return Err(bad())}ikm.extend(x.as_bytes())}
 let salt=Sha256::new().chain_update(format!("SC2:{mode}:")).chain_update(a).chain_update(b).finalize();
 let mut keys=[0;68];Hkdf::<Sha256>::new(Some(&salt),&ikm).expand(b"SwiftChat-v2",&mut keys).map_err(|_|bad())?;
 let dir=|i:usize|Arc::new(Mutex::new(Direction{cipher:Aes256Gcm::new_from_slice(&keys[i..i+32]).unwrap(),counter:0,buf:Default::default()}));
 let mut stream=Stream{socket:Arc::new(s),tx:dir(if client{0}else{32}),rx:dir(if client{32}else{0}),peer_id:pid.into(),peer_key:pk.into(),mode,code:format!("{:06}",u32::from_be_bytes(keys[64..].try_into().unwrap())%1000000)};
 stream.write_all(b"SC2")?;let mut ack=[0;3];stream.read_exact(&mut ack)?;if &ack!=b"SC2"{return Err(bad())}
 if stream.mode=="pair"{stream.set_read_timeout(Some(Duration::from_secs(75)))?}
 Ok(stream)
}
