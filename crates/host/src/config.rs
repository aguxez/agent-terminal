//! Host configuration file (`~/.config/redil/config.toml`).
//!
//! Precedence in the CLI is: CLI flags > environment variables > `config.toml` > defaults.

use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use serde::Deserialize;

/// Terminal runtime selected in `config.toml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RuntimeKind {
    Tui,
    Core,
}

/// Values read from `~/.config/redil/config.toml` (all optional).
#[derive(Debug, Default, Clone, PartialEq, Eq, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Config {
    pub session: Option<String>,
    pub host_name: Option<String>,
    pub addr: Option<String>,
    pub pair_url: Option<String>,
    pub runtime: Option<RuntimeKind>,
    pub gateway_port: Option<u16>,
    pub pair_port: Option<u16>,
    pub socket: Option<PathBuf>,
    pub mint_socket: Option<PathBuf>,
    pub osewa_bin: Option<PathBuf>,
    pub board_url: Option<String>,
    pub board_cli: Option<PathBuf>,
    pub agents_config: Option<PathBuf>,
    pub a2a_socket: Option<PathBuf>,
}

impl Config {
    /// Expand leading `~/` on path fields using `home`.
    pub fn expand_tilde(mut self, home: Option<&Path>) -> Self {
        let Some(home) = home else {
            return self;
        };
        let expand = |path: PathBuf| -> PathBuf {
            if let Some(rest) = path.to_str().and_then(|s| s.strip_prefix("~/")) {
                home.join(rest)
            } else {
                path
            }
        };
        self.socket = self.socket.map(expand);
        self.mint_socket = self.mint_socket.map(expand);
        self.osewa_bin = self.osewa_bin.map(expand);
        self.board_cli = self.board_cli.map(expand);
        self.agents_config = self.agents_config.map(expand);
        self.a2a_socket = self.a2a_socket.map(expand);
        self
    }
}

/// Starter config written by `redil init`.
pub const STARTER: &str = r#"# Redil host configuration (~/.config/redil/config.toml)
# SETUP.md in the Redil repository explains every step and every setting.
# Command-line flags and REDIL_* environment variables override what is set here.

# The herdr-core session whose agents the phone shows (HC_SESSION for `hc`).
session = "default"

# The name the app shows for this computer (default: its hostname).
# host_name = "Home desktop"

# Pairing: both go into the code `redil pair` shows, so a new phone can find
# this computer. Without them `redil pair` cannot make a usable code.
#
# addr: where the phone connects, this computer's Tailscale IP (`tailscale ip -4`)
# and osewa's port. For SSH pairing (`redil pair --ssh`) the SSH port is used instead.
# addr = "100.64.0.1:7322"
#
# pair_url: the HTTPS address the phone sends its key to once, when it pairs.
# Publish it with `tailscale serve --bg --https=8455 http://127.0.0.1:7462`.
# pair_url = "https://my-host.tail1234.ts.net:8455/pair"

# Rarely needed; the settings above are all a first setup needs.
# runtime = "tui"                          # read the herdr app instead of herdr-core
# gateway_port = 7461                      # change only if the port is taken
# pair_port = 7462                         # keep in step with the `tailscale serve` above
# mint_socket = "~/.local/state/redil/pair.sock"   # needed on macOS (no XDG_RUNTIME_DIR)
# osewa_bin = "~/.local/bin/osewa"         # the osewa that enrolls phones
# agents_config = "~/.config/redil/agents.toml"    # harness and model new agents start on
# board_url = "http://127.0.0.1:4100/api/board"    # a local Board (advanced)
"#;

/// Default config file path: `$XDG_CONFIG_HOME/redil/config.toml`, else `$HOME/.config/redil/config.toml`.
pub fn default_path() -> Result<PathBuf> {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".config")))
        .ok_or_else(|| anyhow::anyhow!("neither XDG_CONFIG_HOME nor HOME is set"))?;
    Ok(base.join("redil").join("config.toml"))
}

/// Load `explicit` (erroring if missing), or the default config path if it exists.
pub fn load(explicit: Option<&Path>) -> Result<Config> {
    let path = match explicit {
        Some(path) => path.to_path_buf(),
        None => {
            let Ok(path) = default_path() else {
                return Ok(Config::default());
            };
            if !path.exists() {
                return Ok(Config::default());
            }
            path
        }
    };
    load_file(&path)
}

/// Parse one TOML config file and expand `~/` on its path fields.
pub fn load_file(path: &Path) -> Result<Config> {
    let text = std::fs::read_to_string(path)
        .with_context(|| format!("reading config {}", path.display()))?;
    let cfg: Config = toml::from_str(&text)
        .with_context(|| format!("parsing config {}", path.display()))?;
    let home = std::env::var_os("HOME").map(PathBuf::from);
    Ok(cfg.expand_tilde(home.as_deref()))
}

/// Write `STARTER` to `path`, creating parent directories. Refuses to overwrite unless `force`.
pub fn write_starter(path: &Path, force: bool) -> Result<()> {
    if path.exists() && !force {
        bail!("{} already exists (pass --force to overwrite)", path.display());
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("creating {}", parent.display()))?;
    }
    std::fs::write(path, STARTER)
        .with_context(|| format!("writing {}", path.display()))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("redil-config-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    #[test]
    fn starter_parses_cleanly() {
        let cfg: Config = toml::from_str(STARTER).expect("starter TOML parses");
        assert_eq!(cfg.session.as_deref(), Some("default"));
        assert_eq!(cfg.addr, None);
        assert_eq!(cfg.pair_url, None);
    }

    #[test]
    fn starter_examples_name_real_settings() {
        let uncommented: String = STARTER
            .lines()
            .map(|line| match line.strip_prefix("# ") {
                Some(rest) if rest.split_once(" = ").is_some_and(|(key, _)| key.chars().all(|c| c.is_ascii_lowercase() || c == '_')) => rest,
                _ => line,
            })
            .map(|line| format!("{line}\n"))
            .collect();
        let cfg: Config = toml::from_str(&uncommented).expect("every example in the starter is a setting");
        assert_eq!(cfg.addr.as_deref(), Some("100.64.0.1:7322"));
        assert_eq!(cfg.mint_socket, Some(PathBuf::from("~/.local/state/redil/pair.sock")));
    }

    #[test]
    fn unknown_field_is_rejected() {
        let err = toml::from_str::<Config>("bogus = 1\n").expect_err("unknown key fails");
        assert!(err.to_string().contains("unknown field"), "{err}");
    }

    #[test]
    fn load_file_parses_fields_and_expands_tilde() {
        let dir = temp_dir("fields");
        let path = dir.join("config.toml");
        std::fs::write(
            &path,
            r#"
session = "work"
host_name = "box"
addr = "100.64.0.1:7322"
pair_url = "https://host.example:8455/pair"
runtime = "core"
gateway_port = 7500
agents_config = "~/.config/redil/agents.toml"
"#,
        )
        .expect("write config");
        let parsed: Config = toml::from_str(&std::fs::read_to_string(&path).expect("read")).expect("parse");
        let cfg = parsed.expand_tilde(Some(Path::new("/home/u")));
        assert_eq!(cfg.session.as_deref(), Some("work"));
        assert_eq!(cfg.host_name.as_deref(), Some("box"));
        assert_eq!(cfg.addr.as_deref(), Some("100.64.0.1:7322"));
        assert_eq!(cfg.pair_url.as_deref(), Some("https://host.example:8455/pair"));
        assert_eq!(cfg.runtime, Some(RuntimeKind::Core));
        assert_eq!(cfg.gateway_port, Some(7500));
        assert_eq!(cfg.agents_config, Some(PathBuf::from("/home/u/.config/redil/agents.toml")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn explicit_missing_file_errors() {
        let dir = temp_dir("missing");
        let missing = dir.join("nope.toml");
        assert!(load(Some(&missing)).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn write_starter_creates_refuses_overwrite_and_forces() {
        let dir = temp_dir("init");
        let path = dir.join("nested/config.toml");
        write_starter(&path, false).expect("initial write");
        assert_eq!(std::fs::read_to_string(&path).expect("read"), STARTER);
        assert!(write_starter(&path, false).is_err(), "refuses overwrite without --force");
        std::fs::write(&path, "session = \"custom\"\n").expect("modify");
        write_starter(&path, true).expect("force overwrite");
        assert_eq!(std::fs::read_to_string(&path).expect("read after force"), STARTER);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
