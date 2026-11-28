//! A channel's own harness and model for its lead and its workers (Open
//! Design decision BO, goal-threads phase 4), over the agents config.
//!
//! Board 0.54.0 keeps nothing per channel but its path (`GET /channels`
//! answers `{ path, lastIndex?, messages?, threads? }` and `POST /channels`
//! refuses any key but `path`), so the settings are host state, in
//! `$XDG_STATE_HOME/redil/channel-settings.json`, keyed by channel. A change
//! applies from the next goal (Decided 2): a goal's lead carries the workers
//! choice it started under as labels on its terminal, and that goal's
//! workers start on it.

use std::collections::BTreeMap;
use std::io::Write as _;
use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use anyhow::{anyhow, Context, Result};
use at_harness::models::Model;
use at_proto::{AgentRole, ChannelId, RoleChoice, RoleSetting, ServerMsg};
use serde::{Deserialize, Serialize};

use crate::agents::{AgentsConfig, Role};
use crate::model_lists::ModelLists;
use crate::runtime::RuntimeFleet;

/// The lead's terminal labels that keep the workers choice its goal started
/// under.
pub const HARNESS_LABEL: &str = "worker.harness";
pub const MODEL_LABEL: &str = "worker.model";
pub const PROVIDER_LABEL: &str = "worker.provider";
pub const EFFORT_LABEL: &str = "worker.effort";

const MAX_MODEL_PART: usize = 200;
const MAX_CHANNEL: usize = 2048;
/// The file keeps settings for at most this many channels, so a phone cannot
/// grow it one made-up channel at a time.
const MAX_CHANNELS: usize = 256;

/// One channel's own choices; a role without one is the host's default.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Own {
    pub lead: Option<Role>,
    pub workers: Option<Role>,
}

impl Own {
    fn put(&mut self, role: AgentRole, choice: Option<Role>) {
        match role {
            AgentRole::Lead => self.lead = choice,
            AgentRole::Workers => self.workers = choice,
        }
    }
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ChannelShape {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    lead: Option<RoleShape>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    workers: Option<RoleShape>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct RoleShape {
    harness: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    model: Option<ModelShape>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    effort: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ModelShape {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    provider: Option<String>,
    id: String,
}

impl From<RoleShape> for Role {
    fn from(shape: RoleShape) -> Self {
        Role {
            harness: shape.harness,
            model: shape.model.map(|model| Model { provider: model.provider, id: model.id }),
            effort: shape.effort,
        }
    }
}

impl From<&Role> for RoleShape {
    fn from(role: &Role) -> Self {
        RoleShape {
            harness: role.harness.clone(),
            model: role.model.as_ref().map(|model| ModelShape { provider: model.provider.clone(), id: model.id.clone() }),
            effort: role.effort.clone(),
        }
    }
}

/// Every channel's own settings: a file the host owns, or memory alone for a
/// host with nowhere to keep them (tests).
#[derive(Debug)]
pub struct Store {
    path: Option<PathBuf>,
    /// Serialises read-modify-write, and is the store itself without a path.
    kept: Mutex<BTreeMap<String, Own>>,
}

impl Store {
    pub fn at(path: PathBuf) -> Self {
        Self { path: Some(path), kept: Mutex::new(BTreeMap::new()) }
    }

    pub fn in_memory() -> Self {
        Self { path: None, kept: Mutex::new(BTreeMap::new()) }
    }

    /// `$XDG_STATE_HOME/redil/channel-settings.json`, beside the board cursor.
    pub fn default_path() -> Result<PathBuf> {
        crate::board::state_file("channel-settings.json")
    }

    /// `channel`'s own settings. A file that does not read is an error
    /// naming it, so a bad edit is said rather than read as no settings.
    pub fn own(&self, channel: &str) -> Result<Own> {
        let kept = self.kept.lock().map_err(|_| anyhow!("the channel settings lock is poisoned"))?;
        Ok(self.read(&kept)?.remove(channel).unwrap_or_default())
    }

    /// Set or clear one role of `channel`; a channel left with neither role is
    /// dropped from the file.
    pub fn set(&self, channel: &str, role: AgentRole, choice: Option<Role>) -> Result<()> {
        channel_path(channel).map_err(|reason| anyhow!(reason))?;
        let mut kept = self.kept.lock().map_err(|_| anyhow!("the channel settings lock is poisoned"))?;
        let mut all = self.read(&kept)?;
        let mut own = all.remove(channel).unwrap_or_default();
        own.put(role, choice);
        if own != Own::default() {
            if !all.contains_key(channel) && all.len() >= MAX_CHANNELS {
                return Err(anyhow!("settings are kept for at most {MAX_CHANNELS} channels"));
            }
            all.insert(channel.to_owned(), own);
        }
        if let Some(path) = &self.path {
            write(path, &all)?;
        }
        *kept = all;
        Ok(())
    }

    fn read(&self, kept: &BTreeMap<String, Own>) -> Result<BTreeMap<String, Own>> {
        let Some(path) = &self.path else { return Ok(kept.clone()) };
        let text = match std::fs::read_to_string(path) {
            Ok(text) => text,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(BTreeMap::new()),
            Err(error) => return Err(error).with_context(|| format!("reading the channel settings {}", path.display())),
        };
        let shape: BTreeMap<String, ChannelShape> =
            serde_json::from_str(&text).map_err(|error| anyhow!("the channel settings {} do not read: {error}", path.display()))?;
        Ok(shape
            .into_iter()
            .map(|(channel, shape)| (channel, Own { lead: shape.lead.map(Role::from), workers: shape.workers.map(Role::from) }))
            .collect())
    }
}

/// Through a file beside it, so a crash mid-write leaves the last one whole;
/// readable by its owner only.
fn write(path: &Path, all: &BTreeMap<String, Own>) -> Result<()> {
    if let Some(folder) = path.parent() {
        std::fs::create_dir_all(folder).with_context(|| format!("making {}", folder.display()))?;
    }
    let shape: BTreeMap<&str, ChannelShape> = all
        .iter()
        .map(|(channel, own)| {
            (channel.as_str(), ChannelShape { lead: own.lead.as_ref().map(RoleShape::from), workers: own.workers.as_ref().map(RoleShape::from) })
        })
        .collect();
    let text = serde_json::to_string_pretty(&shape).context("encoding the channel settings")?;
    let fresh = path.with_extension("json.new");
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&fresh)
        .with_context(|| format!("creating {}", fresh.display()))?;
    // A leftover file keeps its own mode through `mode`, which only applies
    // to a file it creates.
    file.set_permissions(std::fs::Permissions::from_mode(0o600)).with_context(|| format!("restricting {}", fresh.display()))?;
    file.write_all(text.as_bytes()).with_context(|| format!("writing {}", fresh.display()))?;
    file.sync_data().with_context(|| format!("syncing {}", fresh.display()))?;
    std::fs::rename(&fresh, path).with_context(|| format!("replacing {}", path.display()))
}

/// What a goal's lead starts on, and whether it is the channel's own: the
/// channel's, else the agents config's, else the harness of the channel's
/// lead, else Hermes, on the harness's default model.
pub fn lead(own: &Own, config: Option<&AgentsConfig>, channel_lead: Option<&str>) -> (Role, bool) {
    if let Some(role) = &own.lead {
        return (role.clone(), true);
    }
    let role = config.and_then(|config| config.lead.clone()).unwrap_or_else(|| Role {
        harness: channel_lead.unwrap_or(crate::serve::HERMES).to_owned(),
        model: None,
        effort: None,
    });
    (role, false)
}

/// What a channel's workers start on when something chose it: the
/// channel's, else the agents config's. None keeps the rule from before
/// configuration (a task's `agent=` label, else its lead's harness).
pub fn workers(own: &Own, config: Option<&AgentsConfig>) -> Option<Role> {
    own.workers.clone().or_else(|| config.and_then(|config| config.worker.clone()))
}

/// The workers choice a task's worker starts on: a goal's, as its lead
/// recorded it when the goal started, else the agents config's, so a
/// channel change made mid-goal waits for the next goal; a task with no goal
/// takes the channel's current setting, else the config's.
pub fn worker_for(goal: Option<&str>, recorded: Option<&Role>, own: &Own, config: Option<&AgentsConfig>) -> Option<Role> {
    match goal {
        Some(_) => recorded.cloned().or_else(|| config.and_then(|config| config.worker.clone())),
        None => workers(own, config),
    }
}

/// The labels a goal's lead carries for the workers choice it started under.
pub fn labels(role: &Role) -> Vec<(&'static str, String)> {
    let mut labels = vec![(HARNESS_LABEL, role.harness.clone())];
    if let Some(model) = &role.model {
        labels.push((MODEL_LABEL, model.id.clone()));
        if let Some(provider) = &model.provider {
            labels.push((PROVIDER_LABEL, provider.clone()));
        }
    }
    if let Some(effort) = &role.effort {
        labels.push((EFFORT_LABEL, effort.clone()));
    }
    labels
}

/// The workers choice a lead's labels recorded, when they hold one.
pub fn recorded(labels: &BTreeMap<String, String>) -> Option<Role> {
    let value = |key: &str| labels.get(key).map(|value| value.trim()).filter(|value| !value.is_empty()).map(str::to_owned);
    let harness = value(HARNESS_LABEL)?;
    let model = value(MODEL_LABEL).map(|id| Model { provider: value(PROVIDER_LABEL), id });
    let effort = value(EFFORT_LABEL);
    Some(Role { harness, model, effort })
}

/// Per pane, the workers choice its labels recorded.
pub fn recorded_in(fleet: &RuntimeFleet) -> BTreeMap<String, Role> {
    fleet.panes.iter().filter_map(|pane| Some((pane.id.clone(), recorded(&pane.labels)?))).collect()
}

/// A choice the person may set: a harness this host starts, a model name that
/// is safe to put on its command line, and an effort the harness offers for it.
/// The model need not be in the harness's list: a person types one when the
/// list is empty or lacks the one they want. A model with no provider, for a
/// harness that needs one, or an effort the harness does not take, is refused.
#[cfg(test)]
fn check(choice: &Role) -> Result<(), String> {
    let Some(adapter) = crate::adapters::by_agent(&choice.harness) else {
        return Err(format!("{} is not an agent this host starts", choice.harness));
    };
    let efforts = adapter.efforts();
    check_against(choice, efforts.as_ref())
}

pub fn check_against(choice: &Role, efforts: Option<&at_harness::models::Efforts>) -> Result<(), String> {
    let Some(adapter) = crate::adapters::by_agent(&choice.harness) else {
        return Err(format!("{} is not an agent this host starts", choice.harness));
    };
    if let Some(model) = &choice.model {
        for part in std::iter::once(&model.id).chain(&model.provider) {
            model_part(part)?;
        }
        if model.provider.is_none() && adapter.model_needs_provider() {
            return Err(format!("{} starts a model only with its provider, and {} names none", choice.harness, model.id));
        }
    }
    if let Some(effort) = &choice.effort {
        effort_part(effort)?;
        match efforts {
            None => return Err(format!("{} takes no effort beside its model", choice.harness)),
            Some(efforts) if !efforts.allows(choice.model.as_ref(), effort) => {
                let allowed = efforts.levels_for(choice.model.as_ref()).join(", ");
                return match &choice.model {
                    Some(model) => Err(format!("{} on {model} takes effort {allowed}, not {effort}", choice.harness)),
                    None => Err(format!("{} takes effort {allowed}, not {effort}", choice.harness)),
                };
            }
            Some(_) => {}
        }
    }
    Ok(())
}

/// A model id or provider the phone names goes to an agent's command line and a
/// terminal label, so it is one short word that cannot read as an option.
fn model_part(part: &str) -> Result<(), String> {
    let plain = !part.is_empty()
        && part.len() <= MAX_MODEL_PART
        && !part.starts_with('-')
        && part.chars().all(|character| character.is_ascii_graphic());
    if plain {
        Ok(())
    } else {
        Err(format!("{part:.40?} is not a model name this host starts an agent on"))
    }
}

/// An effort level goes to an agent's command line (including Codex's `-c
/// model_reasoning_effort="<level>"`) and a terminal label, so it is one short
/// word with no quotes, backslashes or leading `-`.
pub(crate) fn effort_part(part: &str) -> Result<(), String> {
    let plain = !part.is_empty()
        && part.len() <= MAX_MODEL_PART
        && !part.starts_with('-')
        && !part.contains(['"', '\\'])
        && part.chars().all(|character| character.is_ascii_graphic());
    if plain {
        Ok(())
    } else {
        Err(format!("{part:.40?} is not an effort level this host starts an agent on"))
    }
}

/// A board channel path: segments of `[a-z0-9][a-z0-9_-]*` joined by `/`.
fn channel_path(channel: &str) -> Result<(), String> {
    let segment = |segment: &str| {
        let mut bytes = segment.bytes();
        bytes.next().is_some_and(|first| first.is_ascii_lowercase() || first.is_ascii_digit())
            && bytes.all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_' || byte == b'-')
    };
    if channel.len() <= MAX_CHANNEL && channel.split('/').all(segment) {
        Ok(())
    } else {
        Err(format!("{channel:.40?} is not a channel path"))
    }
}

pub fn to_proto(model: &Model) -> at_proto::Model {
    at_proto::Model { provider: model.provider.clone(), id: model.id.clone() }
}

pub fn from_proto(model: at_proto::Model) -> Model {
    Model { provider: model.provider, id: model.id }
}

pub fn efforts_to_proto(efforts: &at_harness::models::Efforts) -> at_proto::Efforts {
    at_proto::Efforts {
        levels: efforts.levels.clone(),
        by_model: efforts
            .by_model
            .iter()
            .map(|entry| at_proto::ModelEfforts { model: to_proto(&entry.model), levels: entry.levels.clone() })
            .collect(),
    }
}

fn choice_of(role: &Role) -> RoleChoice {
    RoleChoice {
        harness: role.harness.clone(),
        model: role.model.as_ref().map(to_proto),
        effort: role.effort.clone(),
    }
}

fn role_of(choice: RoleChoice) -> Role {
    Role { harness: choice.harness, model: choice.model.map(from_proto), effort: choice.effort }
}

/// A channel's settings as the phone shows them. Workers with nothing chosen
/// show the next goal's lead's harness on its default model, which is what
/// they start on then.
pub fn shown(channel: ChannelId, own: &Own, config: Option<&AgentsConfig>, channel_lead: Option<&str>) -> ServerMsg {
    let (lead_role, lead_own) = lead(own, config, channel_lead);
    let workers = match (&own.workers, config.and_then(|config| config.worker.as_ref())) {
        (Some(role), _) => RoleSetting { choice: choice_of(role), own: true },
        (None, Some(role)) => RoleSetting { choice: choice_of(role), own: false },
        (None, None) => RoleSetting { choice: RoleChoice { harness: lead_role.harness.clone(), model: None, effort: None }, own: false },
    };
    ServerMsg::ChannelSettings { channel, lead: RoleSetting { choice: choice_of(&lead_role), own: lead_own }, workers }
}

/// The models and efforts `harness` offers, as `Models` carries them.
pub async fn models(harness: String, lists: &Arc<ModelLists>, home: &Path, config: Option<&AgentsConfig>) -> ServerMsg {
    let Some(adapter) = crate::adapters::by_agent(&harness) else {
        let failed = Some(format!("{harness} is not an agent this host starts"));
        return ServerMsg::Models { harness, models: Vec::new(), efforts: None, failed };
    };
    let offer = crate::agents::offer(adapter.agent(), lists.listed(adapter, home).await, config);
    ServerMsg::Models {
        harness,
        models: offer.models.iter().map(to_proto).collect(),
        efforts: offer.efforts.as_ref().map(efforts_to_proto),
        failed: offer.failed.map(|failed| failed.to_string()),
    }
}

async fn efforts_for(adapter: &'static dyn at_harness::Adapter, lists: &Arc<ModelLists>, home: &Path) -> Option<at_harness::models::Efforts> {
    let default = adapter.efforts()?;
    match lists.listed(adapter, home).await {
        Ok(catalog) => Some(catalog.efforts.unwrap_or(default)),
        Err(_) => Some(default),
    }
}

/// The answer to `ReadChannelSettings`.
pub(crate) async fn read(host: &crate::serve::Host, channel: ChannelId) -> ServerMsg {
    match host.channel_settings().own(&channel.0) {
        Ok(own) => {
            let lead = host.channel_lead_kind(&channel.0).await;
            shown(channel, &own, host.agents_config(), lead.as_deref())
        }
        Err(error) => ServerMsg::Refused { reason: format!("{error:#}") },
    }
}

/// The answers to `SetChannelSettings`: `ChannelSettingsSet` and the settings
/// as they are now, or why not.
pub(crate) async fn set(
    host: &crate::serve::Host,
    request: u32,
    channel: ChannelId,
    role: AgentRole,
    choice: Option<RoleChoice>,
) -> Vec<ServerMsg> {
    let choice = choice.map(role_of);
    if let Some(choice) = &choice {
        let efforts = match (crate::adapters::by_agent(&choice.harness), choice.effort.is_some()) {
            (Some(adapter), true) => efforts_for(adapter, host.model_lists(), &home()).await,
            (Some(adapter), false) => adapter.efforts(),
            (None, _) => None,
        };
        if let Err(reason) = check_against(choice, efforts.as_ref()) {
            return vec![ServerMsg::SetChannelSettingsFailed { request, reason }];
        }
    }
    if let Err(error) = host.channel_settings().set(&channel.0, role, choice) {
        return vec![ServerMsg::SetChannelSettingsFailed { request, reason: format!("{error:#}") }];
    }
    vec![ServerMsg::ChannelSettingsSet { request }, read(host, channel).await]
}

/// The answer to `ReadModels`.
pub(crate) async fn read_models(host: &crate::serve::Host, harness: String) -> ServerMsg {
    models(harness, host.model_lists(), &home(), host.agents_config()).await
}

fn home() -> PathBuf {
    std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use at_proto::{ClientMsg, PROTO_VERSION};
    use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
    use tokio::net::{TcpListener, TcpStream};

    use super::*;
    use crate::runtime::fake::{fleet_with, FakeRuntime};
    use crate::runtime::tui::sessions::Sessions;
    use crate::serve::Host;

    fn role(harness: &str, model: Option<(Option<&str>, &str)>) -> Role {
        Role {
            harness: harness.into(),
            model: model.map(|(provider, id)| Model { provider: provider.map(str::to_owned), id: id.into() }),
            effort: None,
        }
    }

    fn role_with_effort(harness: &str, model: Option<(Option<&str>, &str)>, effort: &str) -> Role {
        Role { effort: Some(effort.into()), ..role(harness, model) }
    }

    /// Lists every harness has already read: none, except the ones given.
    fn lists(listed: Vec<(&'static str, Result<at_harness::models::Catalog, at_harness::models::ModelsError>)>) -> Arc<ModelLists> {
        let mut all: Vec<_> = crate::adapters::ALL
            .iter()
            .map(|adapter| (adapter.agent(), Err(at_harness::models::ModelsError::Unreadable("not read in this test".into()))))
            .collect();
        all.retain(|(agent, _)| listed.iter().all(|(given, _)| given != agent));
        all.extend(listed);
        ModelLists::seeded(all)
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("at-channel-settings-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    const CONFIG: &str = r#"
[lead]
harness = "hermes"
model = { provider = "anthropic", id = "claude-opus-5-5" }

[worker]
harness = "hermes"

[harness.codex]
models = [{ id = "gpt-6.2-sol" }, { id = "gpt-6.2-terra" }]
"#;

    #[test]
    fn settings_round_trip_through_a_file_only_its_owner_reads() {
        let dir = scratch("round-trip");
        let path = dir.join("redil").join("channel-settings.json");
        let store = Store::at(path.clone());
        assert_eq!(store.own("agent-terminal").expect("no file is no settings"), Own::default());

        let codex = role_with_effort("codex", Some((None, "gpt-6.2-sol")), "high");
        let hermes = role_with_effort("hermes", Some((Some("anthropic"), "claude-opus-5-5")), "xhigh");
        store.set("agent-terminal", AgentRole::Workers, Some(codex.clone())).expect("set");
        store.set("agent-terminal", AgentRole::Lead, Some(hermes.clone())).expect("set");
        store.set("nails", AgentRole::Lead, Some(role("claude", None))).expect("set");

        let reread = Store::at(path.clone());
        assert_eq!(reread.own("agent-terminal").expect("read"), Own { lead: Some(hermes), workers: Some(codex) });
        assert_eq!(reread.own("nails").expect("read").lead, Some(role("claude", None)));
        let mode = std::fs::metadata(&path).expect("the file").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert!(!path.with_extension("json.new").exists(), "the temp file was renamed into place");

        reread.set("nails", AgentRole::Lead, None).expect("cleared");
        let text = std::fs::read_to_string(&path).expect("the file");
        assert!(!text.contains("nails"), "a channel with nothing of its own leaves the file: {text}");
        assert_eq!(Store::at(path).own("nails").expect("read"), Own::default());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_model_or_channel_the_phone_invents_is_refused_before_it_reaches_a_command_line_or_the_file() {
        let model = |provider: Option<&str>, id: &str| role("hermes", Some((provider, id)));
        for id in ["", "--yolo", "a b", "x;rm -rf ~", "line\nbreak", "ünï", &"m".repeat(201)] {
            assert!(check(&model(Some("anthropic"), id)).is_err(), "{id:?}");
        }
        assert!(check(&model(Some("--upload-pack=x"), "claude-opus-5-5")).is_err());
        assert!(check(&model(Some("anthropic"), "claude-opus-5-5")).is_ok());

        let store = Store::in_memory();
        for channel in ["", "../etc", "A", "a//b", "a b", "/a", "a\nb", &"a".repeat(2049)] {
            assert!(store.set(channel, AgentRole::Lead, Some(role("claude", None))).is_err(), "{channel:?}");
        }
        store.set("nails/web_1", AgentRole::Lead, Some(role("claude", None))).expect("a channel path");
    }

    #[test]
    fn the_file_keeps_settings_for_a_bounded_number_of_channels() {
        let store = Store::in_memory();
        for index in 0..MAX_CHANNELS {
            store.set(&format!("c{index}"), AgentRole::Lead, Some(role("claude", None))).expect("under the cap");
        }
        store.set("c0", AgentRole::Workers, Some(role("claude", None))).expect("a channel already kept still changes");
        assert!(store.set("one-more", AgentRole::Lead, Some(role("claude", None))).is_err());
        store.set("c1", AgentRole::Lead, None).expect("clearing frees its place");
        store.set("one-more", AgentRole::Lead, Some(role("claude", None))).expect("a freed place");
    }

    #[test]
    fn a_corrupt_file_is_an_error_naming_it() {
        let dir = scratch("corrupt");
        std::fs::create_dir_all(&dir).expect("the folder");
        let path = dir.join("channel-settings.json");
        std::fs::write(&path, "{ not json").expect("a bad file");
        let store = Store::at(path.clone());
        let read = format!("{:#}", store.own("agent-terminal").expect_err("refused"));
        assert!(read.contains(&path.display().to_string()), "{read}");
        let set = format!("{:#}", store.set("agent-terminal", AgentRole::Lead, None).expect_err("refused"));
        assert!(set.contains(&path.display().to_string()), "{set}");
        assert_eq!(std::fs::read_to_string(&path).expect("the file"), "{ not json", "a set never overwrites what it could not read");
        std::fs::write(&path, r#"{"agent-terminal":{"lead":{"harness":"hermes"},"colour":1}}"#).expect("an unknown key");
        assert!(format!("{:#}", store.own("agent-terminal").expect_err("refused")).contains("colour"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_lead_starts_on_the_channel_else_the_config_else_the_channels_lead_else_hermes() {
        let config = crate::agents::parse(CONFIG).expect("the config");
        let own = Own { lead: Some(role("claude", None)), workers: None };
        assert_eq!(lead(&own, Some(&config), Some("codex")), (role("claude", None), true));
        assert_eq!(lead(&Own::default(), Some(&config), Some("codex")), (role("hermes", Some((Some("anthropic"), "claude-opus-5-5"))), false));
        assert_eq!(lead(&Own::default(), None, Some("codex")), (role("codex", None), false));
        assert_eq!(lead(&Own::default(), None, None), (role("hermes", None), false));
    }

    #[test]
    fn a_goals_workers_keep_the_choice_their_lead_recorded() {
        let config = crate::agents::parse(CONFIG).expect("the config");
        let codex = role("codex", Some((None, "gpt-6.2-sol")));
        let own = Own { lead: None, workers: Some(codex.clone()) };
        assert_eq!(workers(&own, Some(&config)), Some(codex.clone()), "the channel's own");
        assert_eq!(workers(&Own::default(), Some(&config)), Some(role("hermes", None)), "the config's");
        assert_eq!(workers(&Own::default(), None), None, "the rule from before configuration");

        let recorded_labels: BTreeMap<String, String> =
            labels(&codex).into_iter().map(|(key, value)| (key.to_owned(), value)).collect();
        assert_eq!(recorded(&recorded_labels), Some(codex.clone()));
        let hermes = role_with_effort("hermes", Some((Some("anthropic"), "claude-opus-5-5")), "max");
        let hermes_labels: BTreeMap<String, String> =
            labels(&hermes).into_iter().map(|(key, value)| (key.to_owned(), value)).collect();
        assert_eq!(hermes_labels.get("worker.effort").map(String::as_str), Some("max"));
        assert_eq!(recorded(&hermes_labels), Some(hermes));
        assert_eq!(recorded(&BTreeMap::new()), None);

        let changed = Own { lead: None, workers: Some(role("claude", None)) };
        assert_eq!(worker_for(Some("40"), Some(&codex), &changed, Some(&config)), Some(codex), "a change mid-goal waits for the next goal");
        assert_eq!(worker_for(Some("40"), None, &changed, Some(&config)), Some(role("hermes", None)), "a goal that recorded nothing: the config");
        assert_eq!(worker_for(None, None, &changed, Some(&config)), Some(role("claude", None)), "goal-less: the channel now");
    }

    fn ids(ids: &[&str]) -> at_harness::models::Catalog {
        at_harness::models::Catalog::models_only(ids.iter().map(|id| Model { provider: None, id: (*id).to_owned() }).collect())
    }

    #[test]
    fn a_choice_names_a_harness_this_host_starts_and_any_model_that_is_safe_to_type() {
        assert_eq!(check(&role("vim", None)), Err("vim is not an agent this host starts".to_owned()));
        assert_eq!(check(&role("codex", None)), Ok(()), "the harness's default");
        for harness in ["claude", "codex", "agy"] {
            assert_eq!(check(&role(harness, Some((None, "gpt-5")))), Ok(()), "{harness}: a typed name outside any list");
        }
        assert!(check(&role("codex", Some((None, "-m")))).is_err(), "a typed name still cannot read as an option");
    }

    #[test]
    fn an_effort_must_be_safe_and_accepted_by_the_harness_and_model() {
        assert_eq!(check(&role_with_effort("claude", None, "high")), Ok(()));
        assert_eq!(check(&role_with_effort("hermes", Some((Some("anthropic"), "claude-opus-5-5")), "ultra")), Ok(()));
        assert_eq!(
            check(&role_with_effort("agy", None, "high")),
            Err("agy takes no effort beside its model".to_owned())
        );
        assert!(check(&role_with_effort("claude", None, "ultra")).is_err(), "claude stops at max");
        for bad in ["", "--yolo", "a\"b", "a\\b", "a b"] {
            assert!(check(&role_with_effort("claude", None, bad)).is_err(), "{bad:?}");
        }
        let luna = Model { provider: None, id: "gpt-6-luna".into() };
        let efforts = at_harness::models::Efforts {
            levels: vec!["low".into(), "high".into(), "ultra".into()],
            by_model: vec![at_harness::models::ModelEfforts { model: luna, levels: vec!["low".into(), "high".into()] }],
        };
        assert_eq!(check_against(&role_with_effort("codex", Some((None, "gpt-6-luna")), "high"), Some(&efforts)), Ok(()));
        assert_eq!(
            check_against(&role_with_effort("codex", Some((None, "gpt-6-luna")), "ultra"), Some(&efforts)),
            Err("codex on gpt-6-luna takes effort low, high, not ultra".to_owned())
        );
    }

    #[test]
    fn a_hermes_model_with_no_provider_is_refused_even_when_typed() {
        assert_eq!(
            check(&role("hermes", Some((None, "claude-opus-5-5")))),
            Err("hermes starts a model only with its provider, and claude-opus-5-5 names none".to_owned())
        );
        assert_eq!(check(&role("hermes", Some((Some("anthropic"), "typed-by-hand")))), Ok(()));
        assert_eq!(check(&role("claude", Some((None, "opus")))), Ok(()), "a claude model has no provider");
    }

    #[test]
    fn workers_with_nothing_chosen_show_the_next_leads_harness() {
        let channel = ChannelId("agent-terminal".into());
        let shown_for = |own: &Own, config: Option<&AgentsConfig>| match shown(channel.clone(), own, config, Some("codex")) {
            ServerMsg::ChannelSettings { lead, workers, .. } => (lead, workers),
            other => panic!("expected settings, got {other:?}"),
        };
        let (lead, workers) = shown_for(&Own::default(), None);
        assert_eq!(lead, RoleSetting { choice: RoleChoice { harness: "codex".into(), model: None, effort: None }, own: false });
        assert_eq!(workers, RoleSetting { choice: RoleChoice { harness: "codex".into(), model: None, effort: None }, own: false });
        let own = Own { lead: Some(role("claude", None)), workers: Some(role("codex", Some((None, "gpt-6.2-sol")))) };
        let (lead, workers) = shown_for(&own, None);
        assert!(lead.own && workers.own);
        assert_eq!(workers.choice.model, Some(at_proto::Model { provider: None, id: "gpt-6.2-sol".into() }));
    }

    /// A phone past Hello on a host with no board, the agents config `CONFIG`
    /// and `store`.
    async fn phone(store: Arc<Store>, read: Arc<ModelLists>) -> (tokio::net::tcp::OwnedWriteHalf, tokio::io::Lines<BufReader<tokio::net::tcp::OwnedReadHalf>>) {
        let config = crate::agents::parse(CONFIG).expect("the config");
        let runtime = Arc::new(FakeRuntime::new(fleet_with(Vec::new(), Vec::new(), Vec::new())));
        let host = Arc::new(
            Host::new(
                runtime,
                "at-cs".into(),
                "devbox".into(),
                crate::uploads::Uploads::new(std::env::temp_dir().join("at-cs-test-uploads")),
                Arc::default(),
                None,
            )
            .with_agents(Some(Arc::new(config)))
            .with_channel_settings(store)
            .with_model_lists(read),
        );
        host.refresh().await.expect("the fleet");
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.expect("a gateway port");
        let address = listener.local_addr().expect("its port");
        let sessions = Arc::new(Sessions::new(host, false));
        tokio::spawn(async move {
            let (stream, _) = listener.accept().await.expect("a phone");
            let _ = crate::serve::handle_client(stream, sessions).await;
        });
        let (read, mut write) = TcpStream::connect(address).await.expect("dial").into_split();
        let hello = at_proto::encode_line(&ClientMsg::Hello { proto: PROTO_VERSION, client: "test".into(), session: None }).expect("encode");
        write.write_all(hello.as_bytes()).await.expect("hello");
        (write, BufReader::new(read).lines())
    }

    async fn say(write: &mut tokio::net::tcp::OwnedWriteHalf, message: &ClientMsg) {
        write.write_all(at_proto::encode_line(message).expect("encode").as_bytes()).await.expect("write");
    }

    /// The next message that is not the fleet or another broadcast.
    async fn answer(lines: &mut tokio::io::Lines<BufReader<tokio::net::tcp::OwnedReadHalf>>) -> ServerMsg {
        loop {
            let line = tokio::time::timeout(std::time::Duration::from_secs(10), lines.next_line())
                .await
                .expect("an answer in time")
                .expect("read")
                .expect("a line");
            let message: ServerMsg = at_proto::decode_line(&line).expect("decode");
            if matches!(
                message,
                ServerMsg::ChannelSettings { .. }
                    | ServerMsg::ChannelSettingsSet { .. }
                    | ServerMsg::SetChannelSettingsFailed { .. }
                    | ServerMsg::Models { .. }
                    | ServerMsg::Refused { .. }
            ) {
                return message;
            }
        }
    }

    #[tokio::test]
    async fn the_gateway_reads_and_sets_a_channels_settings() {
        let dir = scratch("gateway");
        let store = Arc::new(Store::at(dir.join("channel-settings.json")));
        let codex_catalog = at_harness::models::Catalog {
            models: vec![Model { provider: None, id: "gpt-6.2-sol".into() }, Model { provider: None, id: "gpt-6-luna".into() }],
            efforts: Some(at_harness::models::Efforts {
                levels: vec!["low".into(), "high".into(), "ultra".into()],
                by_model: vec![at_harness::models::ModelEfforts {
                    model: Model { provider: None, id: "gpt-6-luna".into() },
                    levels: vec!["low".into(), "high".into()],
                }],
            }),
        };
        let (mut write, mut lines) = phone(store.clone(), lists(vec![("codex", Ok(codex_catalog))])).await;
        let channel = ChannelId("agent-terminal".into());

        say(&mut write, &ClientMsg::ReadChannelSettings { channel: channel.clone() }).await;
        match answer(&mut lines).await {
            ServerMsg::ChannelSettings { channel: read, lead, workers } => {
                assert_eq!(read, channel);
                let opus = at_proto::Model { provider: Some("anthropic".into()), id: "claude-opus-5-5".into() };
                assert_eq!(lead, RoleSetting { choice: RoleChoice { harness: "hermes".into(), model: Some(opus), effort: None }, own: false });
                assert_eq!(workers, RoleSetting { choice: RoleChoice { harness: "hermes".into(), model: None, effort: None }, own: false });
            }
            other => panic!("expected settings, got {other:?}"),
        }

        let terra = RoleChoice {
            harness: "codex".into(),
            model: Some(at_proto::Model { provider: None, id: "gpt-6.2-terra".into() }),
            effort: Some("high".into()),
        };
        say(&mut write, &ClientMsg::SetChannelSettings { request: 7, channel: channel.clone(), role: AgentRole::Workers, choice: Some(terra.clone()) }).await;
        assert_eq!(answer(&mut lines).await, ServerMsg::ChannelSettingsSet { request: 7 });
        match answer(&mut lines).await {
            ServerMsg::ChannelSettings { workers, .. } => assert_eq!(workers, RoleSetting { choice: terra, own: true }),
            other => panic!("expected the fresh settings, got {other:?}"),
        }
        assert_eq!(store.own("agent-terminal").expect("kept").workers, Some(role_with_effort("codex", Some((None, "gpt-6.2-terra")), "high")));

        let typed = RoleChoice { harness: "codex".into(), model: Some(at_proto::Model { provider: None, id: "gpt-5".into() }), effort: None };
        say(&mut write, &ClientMsg::SetChannelSettings { request: 8, channel: channel.clone(), role: AgentRole::Lead, choice: Some(typed.clone()) }).await;
        assert_eq!(answer(&mut lines).await, ServerMsg::ChannelSettingsSet { request: 8 }, "a model the list lacks is accepted when typed");
        match answer(&mut lines).await {
            ServerMsg::ChannelSettings { lead, .. } => assert_eq!(lead, RoleSetting { choice: typed, own: true }),
            other => panic!("expected the fresh settings, got {other:?}"),
        }
        say(&mut write, &ClientMsg::SetChannelSettings { request: 12, channel: channel.clone(), role: AgentRole::Lead, choice: Some(RoleChoice { harness: "codex".into(), model: Some(at_proto::Model { provider: None, id: "--yolo".into() }), effort: None }) }).await;
        match answer(&mut lines).await {
            ServerMsg::SetChannelSettingsFailed { request, .. } => assert_eq!(request, 12),
            other => panic!("expected a refusal of a malformed name, got {other:?}"),
        }
        say(&mut write, &ClientMsg::SetChannelSettings { request: 13, channel: channel.clone(), role: AgentRole::Lead, choice: Some(RoleChoice { harness: "agy".into(), model: None, effort: Some("high".into()) }) }).await;
        assert_eq!(answer(&mut lines).await, ServerMsg::SetChannelSettingsFailed { request: 13, reason: "agy takes no effort beside its model".into() });
        say(&mut write, &ClientMsg::SetChannelSettings { request: 14, channel: channel.clone(), role: AgentRole::Lead, choice: Some(RoleChoice { harness: "codex".into(), model: Some(at_proto::Model { provider: None, id: "gpt-6-luna".into() }), effort: Some("ultra".into()) }) }).await;
        assert_eq!(answer(&mut lines).await, ServerMsg::SetChannelSettingsFailed { request: 14, reason: "codex on gpt-6-luna takes effort low, high, not ultra".into() });
        say(&mut write, &ClientMsg::SetChannelSettings { request: 9, channel: channel.clone(), role: AgentRole::Lead, choice: Some(RoleChoice { harness: "vim".into(), model: None, effort: None }) }).await;
        assert_eq!(answer(&mut lines).await, ServerMsg::SetChannelSettingsFailed { request: 9, reason: "vim is not an agent this host starts".into() });

        say(&mut write, &ClientMsg::SetChannelSettings { request: 10, channel: channel.clone(), role: AgentRole::Workers, choice: None }).await;
        assert_eq!(answer(&mut lines).await, ServerMsg::ChannelSettingsSet { request: 10 });
        match answer(&mut lines).await {
            ServerMsg::ChannelSettings { workers, .. } => assert!(!workers.own, "back to the host default"),
            other => panic!("expected the fresh settings, got {other:?}"),
        }

        std::fs::write(dir.join("channel-settings.json"), "garbage").expect("a corrupt file");
        say(&mut write, &ClientMsg::ReadChannelSettings { channel: channel.clone() }).await;
        match answer(&mut lines).await {
            ServerMsg::Refused { reason } => assert!(reason.contains("channel-settings.json"), "{reason}"),
            other => panic!("expected a refusal, got {other:?}"),
        }
        say(&mut write, &ClientMsg::SetChannelSettings { request: 11, channel, role: AgentRole::Lead, choice: None }).await;
        match answer(&mut lines).await {
            ServerMsg::SetChannelSettingsFailed { request, reason } => {
                assert_eq!(request, 11);
                assert!(reason.contains("channel-settings.json"), "{reason}");
            }
            other => panic!("expected a failed set, got {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn the_gateway_lists_a_harnesss_models_and_efforts_or_says_why_not() {
        let read = lists(vec![("claude", Ok(ids(&["opus", "sonnet"]))), ("agy", Ok(ids(&["gemini-4-hydrogen-high"])))]);
        let (mut write, mut lines) = phone(Arc::new(Store::in_memory()), read).await;
        let mut models = async |harness: &str| {
            say(&mut write, &ClientMsg::ReadModels { harness: harness.into() }).await;
            match answer(&mut lines).await {
                ServerMsg::Models { models, efforts, failed, .. } => (models.iter().map(|model| model.id.clone()).collect::<Vec<_>>(), efforts, failed),
                other => panic!("expected models, got {other:?}"),
            }
        };
        let (claude, claude_efforts, failed) = models("claude").await;
        assert_eq!(claude, ["opus", "sonnet"], "the harness's own list");
        assert_eq!(failed, None);
        assert_eq!(claude_efforts.expect("claude efforts").levels, ["low", "medium", "high", "xhigh", "max"]);
        let (agy, agy_efforts, failed) = models("agy").await;
        assert_eq!(agy, ["gemini-4-hydrogen-high"]);
        assert_eq!(failed, None);
        assert_eq!(agy_efforts, None, "antigravity carries effort in its model ids");
        let (codex, codex_efforts, failed) = models("codex").await;
        assert_eq!(codex, ["gpt-6.2-sol", "gpt-6.2-terra"], "the config's list, as the read failed");
        assert_eq!(codex_efforts.expect("codex fallback efforts").levels, ["low", "medium", "high", "xhigh", "max", "ultra"]);
        assert_eq!(failed.as_deref(), Some("not read in this test"));
        let (hermes, hermes_efforts, failed) = models("hermes").await;
        assert!(hermes.is_empty() && hermes_efforts.is_some() && failed.is_some(), "no model list anywhere, efforts still offered");
        assert_eq!(
            models("vim").await,
            (Vec::new(), None, Some("vim is not an agent this host starts".to_owned()))
        );
    }
}
