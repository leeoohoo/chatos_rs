// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Shared by the service startup path, the catalog migration and the deployment exporter.
use std::collections::{BTreeMap, BTreeSet};
use std::sync::LazyLock;

type Entry = (&'static str, &'static str, &'static str);

fn sources() -> impl Iterator<Item = Entry> {
    include_str!("config_sources.tsv")
        .lines()
        .filter(|line| !line.starts_with('#'))
        .filter_map(|line| {
            let (key, rest) = line.split_once('\t')?;
            let (owner, alias) = rest.split_once('\t')?;
            Some((key, owner, alias))
        })
}

pub static MOVED_KEYS: LazyLock<BTreeSet<&'static str>> = LazyLock::new(|| {
    sources()
        .filter(|(_, owner, _)| *owner != "policy")
        .map(|(key, _, _)| key)
        .collect()
});

pub static POLICIES: LazyLock<BTreeMap<&'static str, Option<&'static str>>> = LazyLock::new(|| {
    sources()
        .filter(|(_, owner, _)| *owner == "policy")
        .map(|(key, _, alias)| (key, (alias != "-").then_some(alias)))
        .collect()
});

/// Never import arbitrary environment variables from legacy or custom snapshots.
pub fn policy_env(name: &str) -> bool {
    POLICIES.values().any(|alias| *alias == Some(name))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_setting_has_one_owner_and_only_policy_aliases_can_be_imported() {
        assert_eq!(
            sources().count() + 1,
            include_str!("config_sources.tsv").lines().count()
        );
        assert_eq!(MOVED_KEYS.len() + POLICIES.len(), sources().count());
        let mut aliases = BTreeSet::new();
        for (key, owner, alias) in sources() {
            assert!(matches!(owner, "deployment" | "internal" | "policy"));
            assert_eq!(MOVED_KEYS.contains(key), owner != "policy");
            assert_eq!(policy_env(alias), owner == "policy" && alias != "-");
            if owner == "policy" && alias != "-" {
                assert!(aliases.insert(alias));
            }
        }
        assert!(!policy_env("USER_SERVICE_WECHAT_MINI_PROGRAM_APP_ID"));
        assert!(!policy_env("USER_SERVICE_JWT_SECRET"));
        assert!(!policy_env(
            "USER_SERVICE_WECHAT_MINI_PROGRAM_REQUEST_TIMEOUT_MS"
        ));
        assert!(!policy_env("UNREGISTERED_ENV"));
        assert!(policy_env("USER_SERVICE_WECHAT_MINI_PROGRAM_ENV_VERSION"));
        assert!(policy_env("USER_SERVICE_LOGIN_LOCKOUT_SECONDS"));
    }
}
