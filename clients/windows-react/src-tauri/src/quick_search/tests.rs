use super::*;

#[test]
fn scopes_and_prefixes_match_the_macos_contract() {
    assert_eq!(scope_for("> open"), SearchScope::Actions);
    assert_eq!(scope_for("@ jiguli"), SearchScope::ChatOs);
    assert_eq!(scope_for("/ report"), SearchScope::Files);
    assert_eq!(scope_for("report"), SearchScope::All);
    assert_eq!(stripped_prefix("/ report"), "report");
}

#[test]
fn ranking_prefers_exact_prefix_and_usage_boosts() {
    let exact = ranking_score("notes", "Notes", None, 10.0, 0.0, 0.0).unwrap();
    let prefix = ranking_score("note", "Notebook", None, 10.0, 0.0, 0.0).unwrap();
    let fuzzy = ranking_score("ntb", "Notebook", None, 10.0, 0.0, 0.0).unwrap();
    assert!(exact > prefix);
    assert!(prefix > fuzzy);
    assert!(ranking_score("missing", "Notebook", None, 10.0, 0.0, 0.0).is_none());
    assert!(ranking_score("", "Notebook", None, 10.0, 70.0, 45.0).unwrap() > 100.0);
}

#[test]
fn usage_is_pruned_to_the_newest_512_records() {
    let mut records = (0..520)
        .map(|index| {
            (
                format!("result-{index:03}"),
                UsageRecord {
                    last_used_at_unix_seconds: index as f64,
                    count: 1,
                },
            )
        })
        .collect::<BTreeMap<_, _>>();
    prune_usage(&mut records);
    assert_eq!(records.len(), MAXIMUM_USAGE_RECORDS);
    assert!(!records.contains_key("result-000"));
    assert!(records.contains_key("result-519"));
}
