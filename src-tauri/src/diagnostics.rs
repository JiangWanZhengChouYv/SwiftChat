use crate::{config, runtime};
use std::{
    io::ErrorKind,
    net::{Ipv4Addr, TcpStream},
    time::Duration,
};

#[derive(serde::Serialize)]
pub(crate) struct Item {
    name: &'static str,
    status: &'static str,
    detail: String,
    suggestion: &'static str,
}
fn item(
    name: &'static str,
    status: &'static str,
    detail: impl Into<String>,
    suggestion: &'static str,
) -> Item {
    Item {
        name,
        status,
        detail: detail.into(),
        suggestion,
    }
}
fn allowed(ip: Ipv4Addr, port: u16) -> bool {
    (ip.is_private() || ip == Ipv4Addr::LOCALHOST) && config::all_ports().contains(&port)
}
fn probe(name: &'static str, ip: Ipv4Addr, port: u16, hint: &'static str) -> Item {
    if !allowed(ip, port) {
        return item(name, "unchecked", "地址或端口不在诊断范围内", hint);
    }
    match TcpStream::connect_timeout(&(ip, port).into(), Duration::from_millis(1500)) {
        Ok(_) => item(name, "ok", format!("TCP {port} 连接成功"), ""),
        Err(e) => match e.kind() {
            ErrorKind::TimedOut | ErrorKind::WouldBlock => {
                item(name, "timeout", "连接超时，原因未确定", hint)
            }
            ErrorKind::ConnectionRefused => item(name, "error", "连接被拒绝", hint),
            _ => item(name, "error", e.to_string(), hint),
        },
    }
}
fn port() -> Option<u16> {
    runtime::myself()
        .map(|x| x.3)
        .filter(|p| config::all_ports().contains(p))
}
#[cfg(windows)]
fn shell() -> std::process::Command {
    use std::os::windows::process::CommandExt;
    let mut cmd = std::process::Command::new(
        std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap_or_default())
            .join(r"System32\WindowsPowerShell\v1.0\powershell.exe"),
    );
    cmd.creation_flags(0x08000000)
        .args(["-NoProfile", "-NonInteractive", "-Command"]);
    cmd
}
fn local() -> String {
    #[cfg(windows)]
    {
        shell().arg("Get-NetIPAddress -AddressFamily IPv4 -AddressState Preferred | Where-Object {$_.IPAddress -notmatch '^(127|169[.]254|198[.]1[89])[.]'} | Select-Object -First 1 -ExpandProperty IPAddress").output().ok().map(|o|String::from_utf8_lossy(&o.stdout).trim().to_owned()).unwrap_or_default()
    }
    #[cfg(not(windows))]
    {
        crate::local_ip_impl()
    }
}
fn run(id: Option<String>) -> Vec<Item> {
    let ip = local();
    let mut rows = vec![if ip
        .parse::<Ipv4Addr>()
        .is_ok_and(|a| !a.is_loopback() && !a.is_unspecified())
    {
        item("本机网络", "ok", ip, "")
    } else {
        item(
            "本机网络",
            "unchecked",
            "未检测到局域网 IPv4",
            "请检查 Wi-Fi 或网线",
        )
    }];
    let now = crate::discovery::now_ms();
    let peers: Vec<_> = runtime::visible_peers()
        .into_iter()
        .filter(|p| now.checked_sub(p.seen).is_some_and(|d| d <= 10000))
        .collect();
    let peer = peers.iter().find(|p| Some(&p.id) == id.as_ref());
    rows.push(if peers.is_empty() {
        item(
            "UDP 发现",
            "unchecked",
            "近 10 秒未发现设备",
            "请检查本地网络权限、新好友图案和无线隔离",
        )
    } else {
        item(
            "UDP 发现",
            "ok",
            format!("近 10 秒发现 {} 台设备", peers.len()),
            "",
        )
    });
    rows.push(match port() {
        Some(p) => probe(
            "TCP 接收",
            Ipv4Addr::LOCALHOST,
            p,
            "请重启闪聊并检查端口占用",
        ),
        None => item("TCP 接收", "unchecked", "服务未启动", "请启动闪聊网络服务"),
    });
    rows.push(
        match peer.and_then(|p| Some((p.ip.parse().ok()?, p.port))) {
            Some((ip, p)) => probe("设备连接", ip, p, "请对方检查接收服务、防火墙和局域网权限"),
            None => item(
                "设备连接",
                "unchecked",
                "未选择设备或设备离线",
                "请选择最近发现的在线设备",
            ),
        },
    );
    let state = id.as_deref().map(crate::crypto::status).unwrap_or_default();
    let mut version = item("协议兼容", "unchecked", "尚无兼容性证据", "请双方检查版本");
    let mut auth = item(
        "加密握手",
        "unchecked",
        "未执行认证握手",
        "请双方完成身份核验并确认 TCP 可达",
    );
    if state == "legacy" {
        version = item("协议兼容", "error", "对方协议过旧", "请对方升级闪聊");
    } else if state == "changed" {
        auth = item(
            "加密握手",
            "error",
            "设备指纹变化，通信已暂停",
            "请双方重新核对六位数字",
        );
    } else if let Some(p) = peer
        .filter(|p| rows.last().unwrap().status == "ok" && crate::crypto::peer_key(&p.id).is_some())
    {
        auth = match crate::crypto::channel::connect(&p.ip, p.port, &p.id, "probe") {
            Ok(_) => {
                version = item("协议兼容", "ok", "双方协议兼容", "");
                item("加密握手", "ok", "好友身份认证成功", "")
            }
            Err(e) if matches!(e.kind(), ErrorKind::TimedOut | ErrorKind::WouldBlock) => {
                item("加密握手", "timeout", "握手超时", "请对方检查网络后重试")
            }
            Err(_) => item(
                "加密握手",
                "error",
                "认证握手未完成",
                "请双方检查版本、域和身份验证状态",
            ),
        };
    }
    rows.extend([version, auth]);
    rows.push(match port(){
 Some(p) if cfg!(windows)=>item("修复范围","unchecked",format!("仅允许当前闪聊程序在专用网络接收本地子网的 UDP 和 TCP 入站连接，端口 {p}。需管理员授权。"),""),
 _=>item("修复范围","unchecked","未提供自动修复","请检查系统网络设置")
 });
    rows
}

#[cfg(windows)]
fn apply(p: u16) -> Result<(), String> {
    use base64::{engine::general_purpose::STANDARD, Engine};
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let path = exe
        .to_str()
        .ok_or("程序路径无效")?
        .trim_start_matches(r"\\?\")
        .replace(char::from(39), "''");
    let script = format!(
        r#"
 $ErrorActionPreference='Stop'
 $app='{path}'
 $created=@()
 try {{
 foreach($proto in 'TCP','UDP'){{
 $label="SwiftChat LAN $proto {p}"
 $existing=Get-NetFirewallRule -DisplayName $label -ErrorAction SilentlyContinue | Where-Object {{
 $_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' -and $_.Profile -eq 'Private' -and
 ($_ | Get-NetFirewallApplicationFilter).Program -eq $app -and
 ($_ | Get-NetFirewallPortFilter).LocalPort -eq '{p}' -and
 ($_ | Get-NetFirewallPortFilter).Protocol -eq $proto -and
 ($_ | Get-NetFirewallAddressFilter).RemoteAddress -contains 'LocalSubnet'
 }}
 if(!$existing){{$created+=New-NetFirewallRule -DisplayName $label -Program $app -Profile Private -Direction Inbound -RemoteAddress LocalSubnet -Protocol $proto -LocalPort {p} -Action Allow}}
 }}
 }} catch {{ $created | Remove-NetFirewallRule; exit 1 }}
 "#
    );
    let encoded = STANDARD.encode(
        script
            .encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect::<Vec<_>>(),
    );
    let cmd = format!(
        r#"try {{ $p=Start-Process "$PSHOME\powershell.exe" -Verb RunAs -Wait -PassThru -ArgumentList '-NoProfile -NonInteractive -EncodedCommand {encoded}' -ErrorAction Stop; exit $p.ExitCode }} catch {{exit 2}}"#
    );
    let status = shell().arg(cmd).status().map_err(|e| e.to_string())?;
    if status.success() {
        Ok(())
    } else {
        Err("授权取消或规则配置失败".into())
    }
}
#[tauri::command]
pub(crate) async fn run_diagnostics(peer_id: Option<String>) -> Result<Vec<Item>, String> {
    tokio::task::spawn_blocking(move || run(peer_id))
        .await
        .map_err(|e| e.to_string())
}
#[tauri::command]
pub(crate) async fn repair_network(
    peer_id: Option<String>,
    authorized: bool,
) -> Result<Vec<Item>, String> {
    if !authorized {
        return Err("未授权，未执行修复".into());
    }
    #[cfg(windows)]
    {
        tokio::task::spawn_blocking(move || {
            let result = apply(port().ok_or("当前没有有效监听端口")?);
            let mut rows = run(peer_id);
            rows.insert(
                0,
                match result {
                    Ok(()) => item("防火墙", "ok", "已检查或添加规则并复测", ""),
                    Err(e) => item("防火墙", "error", e, "请检查系统授权"),
                },
            );
            Ok(rows)
        })
        .await
        .map_err(|e| e.to_string())?
    }
    #[cfg(not(windows))]
    {
        let _ = peer_id;
        Err("请在系统设置检查网络权限".into())
    }
}
#[test]
fn limited_targets() {
    assert!(allowed(Ipv4Addr::LOCALHOST, 51660));
    assert!(!allowed(Ipv4Addr::LOCALHOST, 80));
    assert!(!allowed(Ipv4Addr::new(8, 8, 8, 8), 51660));
}
