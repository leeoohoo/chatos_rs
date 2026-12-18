use super::*;

pub(super) fn definitions(now: &str) -> Vec<ConfigDefinitionRecord> {
    vec![definition(
        CONFIGURATION_CENTER_PLUGIN_MANAGEMENT_BASE_URL_CONFIG_KEY,
        "Plugin Management Base URL",
        "Configuration Center 执行队列运维操作时调用 Plugin Management 的内部地址",
        "Configuration Center / Downstream",
        "service",
        Some("configuration-center"),
        "string",
        json!("http://127.0.0.1:9080/api/plugin"),
        None,
        None,
        &[],
        "immediate",
        &[],
        358,
        now,
    )]
}
