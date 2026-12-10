//! Bundled Redil agent skills (`redil-lead`, `redil-worker`): installation,
//! removal, status checks, and runtime availability lookup across every
//! supported harness.

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use at_harness::Adapter;

/// The skill that replaces repeated goal-lead instructions.
pub const LEAD: &str = "redil-lead";
/// The skill that replaces repeated board-worker instructions.
pub const WORKER: &str = "redil-worker";

/// One skill shipped inside the `redil` binary.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BundledSkill {
    pub name: &'static str,
    pub content: &'static str,
}

/// Every skill bundled with `redil`.
pub const ALL: &[BundledSkill] = &[
    BundledSkill { name: LEAD, content: include_str!("../skills/redil-lead/SKILL.md") },
    BundledSkill { name: WORKER, content: include_str!("../skills/redil-worker/SKILL.md") },
];

/// Where user-level harness skills live on disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SkillRoots {
    pub user_home: PathBuf,
    /// When set, Hermes skills live under `<hermes_home>/skills` instead of
    /// `<user_home>/.hermes/skills` (matching `redil serve --hermes-home`).
    pub hermes_home: Option<PathBuf>,
}

impl SkillRoots {
    /// Discover roots from `HOME` and an explicit `hermes_home` (falling back
    /// to `HERMES_HOME` when non-empty).
    pub fn discover(hermes_home: Option<&Path>) -> Option<Self> {
        let user_home = std::env::var_os("HOME").filter(|value| !value.is_empty()).map(PathBuf::from)?;
        let hermes_home = hermes_home
            .map(Path::to_path_buf)
            .or_else(|| std::env::var_os("HERMES_HOME").filter(|value| !value.is_empty()).map(PathBuf::from));
        Some(Self { user_home, hermes_home })
    }

    /// The skills folder for `adapter`.
    pub fn dir_for(&self, adapter: &dyn Adapter) -> PathBuf {
        if adapter.agent() == "hermes" {
            if let Some(hermes_home) = &self.hermes_home {
                return hermes_home.join("skills");
            }
        }
        self.user_home.join(adapter.skills_dir())
    }

    /// Whether `skill_name` is installed (`<skills_dir>/<skill_name>/SKILL.md`
    /// is a readable file) for `agent`.
    pub fn is_installed(&self, agent: &str, skill_name: &str) -> bool {
        let Some(adapter) = crate::adapters::by_agent(agent) else { return false };
        self.dir_for(adapter).join(skill_name).join("SKILL.md").is_file()
    }

    /// The harness-native reference to `skill_name` when installed for `agent`,
    /// or `None` when absent so callers fall back to inline instructions.
    pub fn skill_ref(&self, agent: &str, skill_name: &str) -> Option<String> {
        let adapter = crate::adapters::by_agent(agent)?;
        if self.dir_for(adapter).join(skill_name).join("SKILL.md").is_file() {
            Some(adapter.skill_ref(skill_name))
        } else {
            None
        }
    }
}

/// What `install` wrote for one harness.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InstallOutcome {
    pub agent: &'static str,
    pub dir: PathBuf,
    pub installed: Vec<&'static str>,
}

/// What `remove` deleted for one harness.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoveOutcome {
    pub agent: &'static str,
    pub dir: PathBuf,
    pub removed: Vec<&'static str>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkillState {
    Installed,
    Outdated,
    Missing,
}

impl SkillState {
    pub fn label(self) -> &'static str {
        match self {
            Self::Installed => "installed",
            Self::Outdated => "outdated",
            Self::Missing => "missing",
        }
    }
}

/// The state of each bundled skill for one harness.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StatusOutcome {
    pub agent: &'static str,
    pub dir: PathBuf,
    pub skills: Vec<(&'static str, SkillState)>,
}

/// Select the adapters to act on: all supported harnesses when `only` is empty.
pub fn select(only: &[&str]) -> Vec<&'static dyn Adapter> {
    if only.is_empty() {
        return crate::adapters::ALL.to_vec();
    }
    crate::adapters::ALL.iter().copied().filter(|adapter| only.contains(&adapter.agent())).collect()
}

/// Install every bundled skill into each selected harness's skills directory.
pub fn install(roots: &SkillRoots, harnesses: &[&'static dyn Adapter]) -> Result<Vec<InstallOutcome>> {
    let mut outcomes = Vec::with_capacity(harnesses.len());
    for adapter in harnesses {
        let dir = roots.dir_for(*adapter);
        let mut installed = Vec::with_capacity(ALL.len());
        for skill in ALL {
            let skill_dir = dir.join(skill.name);
            // Replace a pre-existing symlink cleanly rather than writing through it.
            if let Ok(meta) = std::fs::symlink_metadata(&skill_dir) {
                if meta.file_type().is_symlink() || meta.is_file() {
                    std::fs::remove_file(&skill_dir)
                        .with_context(|| format!("removing existing entry {}", skill_dir.display()))?;
                }
            }
            std::fs::create_dir_all(&skill_dir)
                .with_context(|| format!("creating skill folder {}", skill_dir.display()))?;
            let path = skill_dir.join("SKILL.md");
            std::fs::write(&path, skill.content)
                .with_context(|| format!("writing skill {}", path.display()))?;
            installed.push(skill.name);
        }
        outcomes.push(InstallOutcome { agent: adapter.agent(), dir, installed });
    }
    Ok(outcomes)
}

/// Remove every bundled skill from each selected harness's skills directory.
/// Leaves every unrelated skill untouched and succeeds when already absent.
pub fn remove(roots: &SkillRoots, harnesses: &[&'static dyn Adapter]) -> Result<Vec<RemoveOutcome>> {
    let mut outcomes = Vec::with_capacity(harnesses.len());
    for adapter in harnesses {
        let dir = roots.dir_for(*adapter);
        let mut removed = Vec::new();
        for skill in ALL {
            let skill_dir = dir.join(skill.name);
            match std::fs::symlink_metadata(&skill_dir) {
                Ok(meta) if meta.file_type().is_symlink() || meta.is_file() => {
                    std::fs::remove_file(&skill_dir)
                        .with_context(|| format!("removing skill {}", skill_dir.display()))?;
                    removed.push(skill.name);
                }
                Ok(_) => {
                    std::fs::remove_dir_all(&skill_dir)
                        .with_context(|| format!("removing skill folder {}", skill_dir.display()))?;
                    removed.push(skill.name);
                }
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => {
                    return Err(error).with_context(|| format!("inspecting skill {}", skill_dir.display()));
                }
            }
        }
        outcomes.push(RemoveOutcome { agent: adapter.agent(), dir, removed });
    }
    Ok(outcomes)
}

/// Check whether each bundled skill is installed, outdated, or missing per harness.
pub fn status(roots: &SkillRoots, harnesses: &[&'static dyn Adapter]) -> Vec<StatusOutcome> {
    harnesses
        .iter()
        .map(|adapter| {
            let dir = roots.dir_for(*adapter);
            let skills = ALL
                .iter()
                .map(|skill| {
                    let path = dir.join(skill.name).join("SKILL.md");
                    let state = match std::fs::read_to_string(&path) {
                        Ok(existing) if existing == skill.content => SkillState::Installed,
                        Ok(_) => SkillState::Outdated,
                        Err(_) => SkillState::Missing,
                    };
                    (skill.name, state)
                })
                .collect();
            StatusOutcome { agent: adapter.agent(), dir, skills }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("redil-skills-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    #[test]
    fn install_status_and_remove_cover_every_supported_harness() {
        let home = scratch("all");
        let roots = SkillRoots { user_home: home.clone(), hermes_home: None };
        let all = select(&[]);
        assert_eq!(all.len(), 4);

        let installed = install(&roots, &all).expect("install");
        assert_eq!(installed.len(), 4);
        for adapter in &all {
            assert!(roots.is_installed(adapter.agent(), LEAD));
            assert!(roots.is_installed(adapter.agent(), WORKER));
        }
        assert_eq!(roots.skill_ref("hermes", LEAD).as_deref(), Some("redil-lead"));
        assert_eq!(roots.skill_ref("claude", LEAD).as_deref(), Some("redil-lead"));
        assert_eq!(roots.skill_ref("codex", LEAD).as_deref(), Some("$redil-lead"));
        assert_eq!(roots.skill_ref("agy", LEAD).as_deref(), Some("redil-lead"));
        assert_eq!(roots.skill_ref("unknown", LEAD), None);

        // Unrelated skill in the same directory must survive remove.
        let keep = home.join(".claude/skills/other-skill/SKILL.md");
        std::fs::create_dir_all(keep.parent().expect("parent")).expect("mkdir");
        std::fs::write(&keep, "keep me").expect("write");

        let states = status(&roots, &all);
        for outcome in &states {
            assert_eq!(outcome.skills, vec![(LEAD, SkillState::Installed), (WORKER, SkillState::Installed)]);
        }

        // Modifying a skill marks it outdated; re-installing restores it.
        let claude_lead = home.join(".claude/skills/redil-lead/SKILL.md");
        std::fs::write(&claude_lead, "old").expect("tamper");
        let outdated = status(&roots, &select(&["claude"]));
        assert_eq!(outdated[0].skills, vec![(LEAD, SkillState::Outdated), (WORKER, SkillState::Installed)]);
        install(&roots, &select(&["claude"])).expect("reinstall");
        let fresh = status(&roots, &select(&["claude"]));
        assert_eq!(fresh[0].skills, vec![(LEAD, SkillState::Installed), (WORKER, SkillState::Installed)]);

        // Removing deletes only Redil's skills and is idempotent.
        let removed = remove(&roots, &all).expect("remove");
        for outcome in &removed {
            assert_eq!(outcome.removed, vec![LEAD, WORKER]);
        }
        for adapter in &all {
            assert!(!roots.is_installed(adapter.agent(), LEAD));
            assert!(!roots.is_installed(adapter.agent(), WORKER));
            assert_eq!(roots.skill_ref(adapter.agent(), LEAD), None);
        }
        assert!(keep.is_file(), "unrelated skills stay untouched");

        let second = remove(&roots, &all).expect("idempotent remove");
        assert!(second.iter().all(|outcome| outcome.removed.is_empty()));

        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn hermes_home_override_targets_that_home_alone() {
        let dir = scratch("hermes-home");
        let home = dir.join("home");
        let custom = dir.join("hermes-board");
        let roots = SkillRoots { user_home: home.clone(), hermes_home: Some(custom.clone()) };
        let hermes = select(&["hermes"]);

        install(&roots, &hermes).expect("install");
        assert!(custom.join("skills/redil-lead/SKILL.md").is_file());
        assert!(!home.join(".hermes/skills/redil-lead/SKILL.md").exists());
        assert!(roots.is_installed("hermes", LEAD));

        remove(&roots, &hermes).expect("remove");
        assert!(!custom.join("skills/redil-lead").exists());
        assert!(!roots.is_installed("hermes", LEAD));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn bundled_skills_have_valid_frontmatter() {
        for skill in ALL {
            assert!(skill.content.starts_with("---\n"), "{} starts with frontmatter", skill.name);
            assert!(skill.content.contains(&format!("name: {}\n", skill.name)), "{} names itself", skill.name);
            assert!(skill.content.contains("description: "), "{} has a description", skill.name);
        }
    }
}
