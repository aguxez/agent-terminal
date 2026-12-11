//! What `redil pair` finds out for itself, so a host needs no `addr` or
//! `pair_url` set: the tailnet address osewa listens on, from `tailscale ip`,
//! and the HTTPS address `tailscale serve` publishes the pairing port at.
//! The parsing is pure; `tailscale` is the only I/O.

use std::net::Ipv4Addr;
use std::process::Command;

use serde_json::Value;

/// osewa's own default listening port.
pub const OSEWA_PORT: u16 = 7322;

/// The first IPv4 address `tailscale ip -4` printed.
pub fn tailnet_ip(stdout: &str) -> Option<Ipv4Addr> {
    stdout.lines().find_map(|line| line.trim().parse().ok())
}

/// The pairing URL `tailscale serve status --json` publishes for
/// `127.0.0.1:<pair_port>`, ending in `/pair`. The first in name order when
/// several do, so the answer does not change from run to run.
pub fn published_pair_url(status_json: &str, pair_port: u16) -> Option<String> {
    let status: Value = serde_json::from_str(status_json).ok()?;
    let backends = [format!("127.0.0.1:{pair_port}"), format!("localhost:{pair_port}")];
    let mut found: Vec<String> = Vec::new();
    for (site, service) in status.get("Web")?.as_object()? {
        let Some((_, port)) = site.rsplit_once(':') else { continue };
        let https = status
            .pointer(&format!("/TCP/{port}/HTTPS"))
            .and_then(Value::as_bool)
            .unwrap_or(true);
        let Some(handlers) = service.get("Handlers").and_then(Value::as_object) else { continue };
        for (path, handler) in handlers {
            let Some(proxy) = handler.get("Proxy").and_then(Value::as_str) else { continue };
            let backend = proxy.split_once("://").map_or(proxy, |(_, rest)| rest).trim_end_matches('/');
            if !backends.iter().any(|wanted| wanted == backend) {
                continue;
            }
            let (scheme, default_port) = if https { ("https", "443") } else { ("http", "80") };
            let host = if port == default_port { site.rsplit_once(':').map_or(site.as_str(), |(host, _)| host) } else { site.as_str() };
            found.push(format!("{scheme}://{host}{}/pair", path.trim_end_matches('/')));
        }
    }
    found.sort();
    found.into_iter().next()
}

/// The tailnet ports `tailscale serve status --json` already publishes.
pub fn published_ports(status_json: &str) -> Vec<u16> {
    let Ok(status) = serde_json::from_str::<Value>(status_json) else { return Vec::new() };
    let mut ports: Vec<u16> = status.get("TCP").and_then(Value::as_object).map(|tcp| tcp.keys().filter_map(|port| port.parse().ok()).collect()).unwrap_or_default();
    ports.sort_unstable();
    ports
}

/// `tailscale serve status --json`, if Tailscale answers.
pub fn serve_status() -> Option<String> {
    tailscale(&["serve", "status", "--json"])
}

/// This computer's tailnet IPv4 address, if Tailscale is up.
pub fn this_tailnet_ip() -> Option<Ipv4Addr> {
    tailscale(&["ip", "-4"]).as_deref().and_then(tailnet_ip)
}

/// The pairing URL published for `pair_port`, if any.
pub fn this_pair_url(pair_port: u16) -> Option<String> {
    serve_status().and_then(|json| published_pair_url(&json, pair_port))
}

fn tailscale(args: &[&str]) -> Option<String> {
    let output = Command::new("tailscale").args(args).output().ok()?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    const DEVBOX: &str = r#"{
        "TCP": {"443": {"HTTPS": true}, "8451": {"HTTPS": true}, "8456": {"HTTPS": true}},
        "Web": {
            "devbox.tail5b0feb.ts.net:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:4180"}}},
            "devbox.tail5b0feb.ts.net:8451": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3080"}}},
            "devbox.tail5b0feb.ts.net:8456": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:27492"}}}
        }
    }"#;

    #[test]
    fn published_ports_are_the_tcp_keys() {
        assert_eq!(published_ports(DEVBOX), vec![443, 8451, 8456]);
        assert!(published_ports("{}").is_empty());
    }

    #[test]
    fn the_first_ipv4_line_is_the_address() {
        assert_eq!(tailnet_ip("100.89.161.105\n"), Some(Ipv4Addr::new(100, 89, 161, 105)));
        assert_eq!(tailnet_ip("\nnot an ip\n100.64.0.1\n"), Some(Ipv4Addr::new(100, 64, 0, 1)));
        assert_eq!(tailnet_ip(""), None);
    }

    #[test]
    fn the_slot_proxying_the_pair_port_is_the_url() {
        assert_eq!(published_pair_url(DEVBOX, 27492).as_deref(), Some("https://devbox.tail5b0feb.ts.net:8456/pair"));
    }

    #[test]
    fn nothing_published_for_the_port_is_none() {
        assert_eq!(published_pair_url(DEVBOX, 7462), None);
        assert_eq!(published_pair_url("{}", 7462), None);
        assert_eq!(published_pair_url("not json", 7462), None);
    }

    #[test]
    fn the_default_port_and_a_mount_path_are_honoured() {
        let json = r#"{"TCP": {"443": {"HTTPS": true}, "80": {"HTTPS": false}},
            "Web": {"box.ts.net:443": {"Handlers": {"/redil/": {"Proxy": "http://localhost:7462/"}}},
                    "box.ts.net:80": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:7463"}}}}}"#;
        assert_eq!(published_pair_url(json, 7462).as_deref(), Some("https://box.ts.net/redil/pair"));
        assert_eq!(published_pair_url(json, 7463).as_deref(), Some("http://box.ts.net/pair"));
    }
}
