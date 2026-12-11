//! `pair`: mint a one-time token from the running `serve` and print the pairing
//! QR code and link.

use std::path::{Path, PathBuf};

use anyhow::{bail, Result};
use at_proto::{PairCode, PairTransport, PAIR_SCHEME};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use qrcode::render::unicode;
use qrcode::QrCode;

use crate::discover;
use crate::pairing::{self, MintReply, MintRequest, Who};

#[derive(Debug, Clone)]
pub struct PairOptions {
    /// `ip:port` the phone dials; osewa listens on the tailnet address.
    pub addr: Option<String>,
    pub pair_url: Option<String>,
    pub host: Option<String>,
    pub mint_socket: Option<PathBuf>,
    /// Mint a post-quantum SSH pairing code instead of osewa.
    pub ssh: bool,
    pub ssh_port: Option<u16>,
    pub ssh_user: Option<String>,
    pub ssh_host_key: Option<PathBuf>,
}

/// The link a phone opens: `redil://pair?d=<base64url(JSON PairCode)>`.
pub fn link_for(code: &PairCode) -> Result<String> {
    let json = serde_json::to_vec(code)?;
    Ok(format!("{}://pair?d={}", PAIR_SCHEME, URL_SAFE_NO_PAD.encode(json)))
}

pub fn qr_text(link: &str) -> Result<String> {
    let code = QrCode::new(link.as_bytes())?;
    Ok(code.render::<unicode::Dense1x2>().quiet_zone(false).build())
}

pub async fn run(options: PairOptions) -> Result<()> {
    let socket = match options.mint_socket {
        Some(path) => path,
        None => running_host().await?,
    };
    let ssh_port = options.ssh_port.unwrap_or(22);
    let reply: MintReply = if options.ssh {
        pairing::mint_request_from(
            &socket,
            &MintRequest {
                op: "token".into(),
                transport: Some(PairTransport::Ssh),
                ssh_port: options.ssh_port,
                ssh_user: options.ssh_user,
                ssh_host_key: options.ssh_host_key,
            },
        )
        .await?
    } else {
        pairing::mint_from(&socket).await?
    };
    let key_missing = !options.ssh && reply.server_key.trim().is_empty();
    let pair_port = reply.pair_port;
    let mut code = reply.into_pair_code(at_proto::PROTO_VERSION);
    if let Some(addr) = options.addr {
        code.addr = addr;
    }
    if let Some(pair_url) = options.pair_url {
        code.pair_url = pair_url;
    }
    if let Some(host) = options.host {
        code.host = host;
    }
    if code.addr.trim().is_empty() {
        let Some(ip) = discover::this_tailnet_ip() else {
            bail!("could not find this computer's Tailscale address: is Tailscale running and signed in (`tailscale ip -4`)? Or pass --addr <HOST:PORT>");
        };
        code.addr = format!("{ip}:{}", if options.ssh { ssh_port } else { discover::OSEWA_PORT });
    }
    if code.pair_url.trim().is_empty() {
        let published = pair_port.and_then(discover::this_pair_url);
        let Some(url) = published else {
            let port = pair_port.map_or_else(|| "<pair port>".to_owned(), |port| port.to_string());
            bail!("pairing is not published on Tailscale: run `tailscale serve --bg --https=8455 http://127.0.0.1:{port}`, or pass --pair-url <URL>");
        };
        code.pair_url = url;
    }
    let link = link_for(&code)?;
    println!("{}", qr_text(&link)?);
    println!("{link}");
    if code.transport == Some(PairTransport::Ssh) {
        println!(
            "host {} · session {} · ssh {}@{} · host-key {} · gateway {} · pair {} · expires in {}s",
            code.host,
            code.session,
            code.ssh_user.as_deref().unwrap_or("?"),
            code.addr,
            code.server_key,
            code.gateway_port,
            code.pair_url,
            code.expires - now_secs()
        );
    } else {
        println!(
            "host {} · session {} · osewa {} · gateway {} · pair {} · expires in {}s",
            code.host,
            code.session,
            code.addr,
            code.gateway_port,
            code.pair_url,
            code.expires - now_secs()
        );
    }
    if key_missing {
        println!(
            "no osewa server key yet: this link still pairs, and the phone keeps the key osewa reports when it enrolls"
        );
    }
    Ok(())
}

/// The one host running on this computer, found by asking each mint socket
/// who it is; a stale socket file with nobody behind it is skipped.
async fn running_host() -> Result<PathBuf> {
    let Some(runtime) = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from) else {
        return pairing::mint_socket_path();
    };
    let mut live: Vec<(PathBuf, Who)> = Vec::new();
    for socket in pairing::mint_socket_candidates(&runtime) {
        if let Ok(who) = ask(&socket).await {
            live.push((socket, who));
        }
    }
    pairing::choose_host(&live)
}

async fn ask(socket: &Path) -> Result<Who> {
    tokio::time::timeout(std::time::Duration::from_secs(2), pairing::who_from(socket)).await?
}

fn now_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn code() -> PairCode {
        PairCode {
            v: 1,
            host: "workstation".into(),
            addr: "100.64.0.1:7322".into(),
            server_key: "k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=".into(),
            session: "at-test".into(),
            token: "0123456789abcdef0123456789abcdef".into(),
            expires: 1_700_000_000,
            pair_url: "https://host.example:8455/pair".into(),
            gateway_port: 7461,
            transport: None,
            ssh_user: None,
            ssh_host_key_type: None,
        }
    }

    #[test]
    fn the_link_is_the_scheme_plus_base64url_json() {
        let link = link_for(&code()).expect("link");
        let payload = link
            .strip_prefix("redil://pair?d=")
            .expect("the documented prefix");
        assert!(!payload.contains('='), "base64url without padding");
        let raw = URL_SAFE_NO_PAD.decode(payload).expect("base64url");
        let decoded: PairCode = serde_json::from_slice(&raw).expect("JSON");
        assert_eq!(decoded, code());
    }

    #[test]
    fn renders_a_qr_code_as_half_blocks() {
        let text = qr_text(&link_for(&code()).expect("link")).expect("qr");
        assert!(text.contains('█') || text.contains('▀') || text.contains('▄'));
        let rows: Vec<&str> = text.lines().collect();
        assert!(rows.len() > 8, "a pairing link needs a real grid");
    }
}
