//! `pair`: mint a one-time token from the running `serve` and print the pairing
//! QR code and link.

use std::path::PathBuf;

use anyhow::{bail, Result};
use at_proto::{PairCode, PairTransport, PAIR_SCHEME};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use qrcode::render::unicode;
use qrcode::QrCode;

use crate::pairing::{self, MintReply, MintRequest};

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
        None => pairing::mint_socket_path()?,
    };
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
        bail!("no server address configured: pass --addr <HOST:PORT> (or set REDIL_ADDR) to `redil serve` or `redil pair`");
    }
    if code.pair_url.trim().is_empty() {
        bail!("no pairing URL configured: pass --pair-url <URL> (or set REDIL_PAIR_URL) to `redil serve` or `redil pair`");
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
