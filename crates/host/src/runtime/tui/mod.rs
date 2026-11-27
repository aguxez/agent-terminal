//! The Herdr TUI server runtime: its socket client, its mapping into the host's
//! types, named sessions, the fake socket its tests drive, and the TUI half of
//! the mirror.

pub mod herdr;
pub mod mapping;
pub mod mirror;
pub mod sessions;
#[cfg(test)]
pub(crate) mod fake_herdr;

use anyhow::{bail, Result};

use crate::board::Binding;
use crate::runtime::{BoxFuture, Events, Runtime, RuntimeAgent, RuntimeFleet, RuntimePane};

#[cfg(test)]
pub(crate) use mapping::captured;
pub use mapping::fleet_of;

use mapping::{agent_of, pane_of};

/// The Herdr TUI server, the runtime the host was first written against.
#[derive(Debug, Clone)]
pub struct TuiRuntime {
    client: herdr::Client,
    /// Whether this client was reached through its session name, which is what
    /// lets the host serve other sessions of the same server.
    named: bool,
}

impl TuiRuntime {
    pub fn at(socket: std::path::PathBuf) -> Self {
        Self { client: herdr::Client::new(socket), named: false }
    }

    pub fn for_session(session: &str) -> Result<Self> {
        Ok(Self { client: herdr::Client::for_session(session)?, named: true })
    }

    pub fn client(&self) -> &herdr::Client {
        &self.client
    }
}

impl Runtime for TuiRuntime {
    fn scope(&self, session: &str) -> String {
        session.to_owned()
    }

    fn derives(&self) -> bool {
        false
    }

    fn named_sessions(&self) -> bool {
        self.named
    }

    fn phone_sizing(&self, session: &str) -> bool {
        herdr::socket_path(session).is_ok_and(|path| path == self.client.socket())
    }

    fn mirror_args(&self, _session: &str) -> Vec<String> {
        Vec::new()
    }

    fn snapshot<'a>(&'a self) -> BoxFuture<'a, Result<RuntimeFleet>> {
        Box::pin(async move { herdr::Client::snapshot(&self.client).await.map(|snapshot| fleet_of(&snapshot)) })
    }

    fn pane<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<RuntimePane>> {
        Box::pin(async move { herdr::Client::pane(&self.client, pane).await.map(|pane| pane_of(&pane)) })
    }

    fn agent<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<Option<RuntimeAgent>>> {
        Box::pin(async move { herdr::Client::agent(&self.client, pane).await.map(|agent| agent.as_ref().map(agent_of)) })
    }

    fn screen<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move { herdr::Client::pane_text(&self.client, pane).await })
    }

    fn type_raw<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { herdr::Client::send_text(&self.client, pane, text).await })
    }

    /// herdr pastes it when the program asked for paste mode.
    fn type_input<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { herdr::Client::send_input(&self.client, pane, text).await })
    }

    fn press<'a>(&'a self, pane: &'a str, keys: &'a [String]) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { herdr::Client::send_keys(&self.client, pane, keys).await })
    }

    fn prompt<'a>(&'a self, pane: &'a str, text: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { herdr::Client::prompt_agent(&self.client, pane, text).await })
    }

    /// The TUI server has no labels; a board on this runtime is refused at
    /// startup, so nothing that binds a profile ever reaches here.
    fn label<'a>(&'a self, _pane: &'a str, _labels: &'a [(&'a str, &'a str)]) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { bail!("the Herdr TUI server has no terminal labels") })
    }

    fn create_tab<'a>(
        &'a self,
        workspace: &'a str,
        cwd: Option<&'a str>,
        label: &'a str,
        _parent: Option<&'a str>,
    ) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move { herdr::Client::create_tab(&self.client, workspace, cwd, label).await })
    }

    /// A driver is found again by its label, and the Herdr TUI server has none.
    fn open_driver<'a>(
        &'a self,
        _workspace: &'a str,
        _cwd: &'a str,
        _argv: &'a [String],
        _parent: Option<&'a str>,
        _labels: &'a [(&'a str, &'a str)],
    ) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move { bail!("drivers need herdr-core") })
    }

    /// herdr has no environment for an agent it starts, and a board is refused
    /// on the TUI runtime, so a binding here is never one the host made.
    fn start_agent<'a>(
        &'a self,
        name: &'a str,
        kind: &'a str,
        pane: &'a str,
        args: &'a [String],
        _binding: Option<&'a Binding>,
        env: &'a [(String, String)],
    ) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            if !env.is_empty() {
                bail!("herdr's own runtime starts an agent with no environment, so a goal's access preset cannot hold there");
            }
            herdr::Client::start_agent(&self.client, name, kind, pane, args).await
        })
    }

    fn create_workspace<'a>(&'a self, cwd: &'a str, label: Option<&'a str>) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move { herdr::Client::create_workspace(&self.client, cwd, label).await })
    }

    fn create_worktree<'a>(&'a self, workspace: &'a str, branch: &'a str, base: Option<&'a str>) -> BoxFuture<'a, Result<(String, String)>> {
        Box::pin(async move { herdr::Client::create_worktree(&self.client, workspace, branch, base).await })
    }

    fn close_workspace<'a>(&'a self, workspace: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { herdr::Client::close_workspace(&self.client, workspace).await })
    }

    fn close_tab<'a>(&'a self, tab: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { herdr::Client::close_tab(&self.client, tab).await })
    }

    fn close_pane<'a>(&'a self, pane: &'a str) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { herdr::Client::close_pane(&self.client, pane).await })
    }

    fn subscribe<'a>(&'a self, panes: &'a [String]) -> BoxFuture<'a, Result<Box<dyn Events + Send>>> {
        Box::pin(async move {
            let stream = herdr::Client::subscribe(&self.client, herdr::subscription_set(panes)).await?;
            Ok(Box::new(stream) as Box<dyn Events + Send>)
        })
    }
}

impl Events for herdr::EventStream {
    fn next<'a>(&'a mut self) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move { herdr::EventStream::next(self).await.map(drop) })
    }
}

