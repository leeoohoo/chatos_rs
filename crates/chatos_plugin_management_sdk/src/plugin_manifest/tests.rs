// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde_json::json;

use super::*;
use crate::{normalized_plugin_manifest_sha256, plugin_component_descriptors, PluginComponentKind};

fn manifest_with_mcp(server: serde_json::Value) -> String {
    json!({
        "schemaVersion": 3,
        "name": "open-computer-use",
        "version": "0.2.3",
        "description": "Local computer use MCP",
        "author": {"name": "Open Computer Use"},
        "mcpServers": {"computer-use": server},
        "interface": {
            "displayName": "Open Computer Use",
            "shortDescription": "Computer use",
            "longDescription": "Runs the computer-use MCP from an installed npm package.",
            "developerName": "Open Computer Use",
            "category": "Developer Tools"
        },
        "permissions": [{
            "permission": "computer.control",
            "required": true,
            "components": ["computer-use"]
        }, {
            "permission": "process.spawn",
            "required": true,
            "components": ["computer-use"]
        }]
    })
    .to_string()
}
#[test]
fn parses_schema_v3_npm_stdio_mcp() {
    let raw = manifest_with_mcp(json!({
        "type": "stdio",
        "bin": "open-computer-use",
        "args": ["mcp"],
        "requiresExclusiveExecution": true
    }));
    let manifest = parse_plugin_manifest(raw.as_str()).expect("schema-v3 manifest");

    assert_eq!(manifest.schema_version, PLUGIN_MANIFEST_SCHEMA_VERSION);
    assert!(matches!(
        manifest.mcp_servers.as_slice(),
        [PluginMcpServer::Stdio { bin, args, .. }]
            if bin == "open-computer-use" && args == &["mcp"]
    ));
    let descriptors = plugin_component_descriptors(&manifest);
    assert!(matches!(
        descriptors.as_slice(),
        [component]
            if component.kind == PluginComponentKind::McpServer
                && component.runtime_kind == "npm_stdio"
                && component.component_key == "computer-use"
                && component.metadata.get("requires_exclusive_execution") == Some(&json!(true))
    ));
    assert_eq!(
        normalized_plugin_manifest_sha256(&manifest).unwrap().len(),
        64
    );
}

#[test]
fn omits_absent_runtime_context_from_canonical_manifest() {
    let raw = manifest_with_mcp(json!({
        "type": "stdio",
        "bin": "open-computer-use",
        "args": ["mcp"]
    }));
    let manifest = parse_plugin_manifest(raw.as_str()).expect("schema-v3 manifest");

    assert!(manifest.runtime_context.is_none());
    let canonical = serde_json::to_value(&manifest).expect("canonical manifest");
    assert!(canonical.get("runtimeContext").is_none());
}

#[test]
fn preserves_published_manifest_hashes() {
    // Released files from 009f6232cd. Plugin development must not move this baseline.
    let fixtures = [
        (
            include_str!("fixtures/computer-use-0.9.0.json"),
            "cfec40e2a57005a2cb6f6edb25aba7e6335deaa68d5251304757e4557c17f9fa",
            false,
        ),
        (
            include_str!("fixtures/computer-use-windows-0.9.0.json"),
            "3c8f460cc530080dbe7c700b2507a3f73cd8b22543ef958ef11c6e63a93ebf59",
            false,
        ),
        (
            include_str!("fixtures/document-0.1.14.json"),
            "1bd2ea703843d41c57197dd0cfb24badb11e5d25cf3154ff04990489ee1eba0a",
            true,
        ),
    ];

    for (raw, expected_hash, expects_runtime_context) in fixtures {
        let manifest = parse_plugin_manifest(raw).expect("published manifest");
        assert_eq!(manifest.runtime_context.is_some(), expects_runtime_context);
        assert_eq!(
            normalized_plugin_manifest_sha256(&manifest).expect("manifest hash"),
            expected_hash
        );
    }
}

#[test]
fn current_bundled_manifests_are_valid() {
    for (raw, name) in [
        (
            include_str!("../../../../plugins/computer-use/chatos.plugin.json"),
            "open-computer-use",
        ),
        (
            include_str!("../../../../plugins/computer-use/windows/chatos.plugin.json"),
            "open-computer-use-windows",
        ),
        (
            include_str!("../../../../plugins/document/chatos.plugin.json"),
            "chatos-document-mcp",
        ),
    ] {
        let manifest = parse_plugin_manifest(raw).expect("current plugin manifest");
        assert_eq!(manifest.name, name);
        assert!(!manifest.mcp_servers.is_empty());
        normalized_plugin_manifest_sha256(&manifest).expect("normalize current plugin manifest");
    }
}

#[test]
fn infers_stdio_transport_from_bin() {
    let raw = manifest_with_mcp(json!({"bin": "open-computer-use", "args": ["mcp"]}));
    let manifest = parse_plugin_manifest(raw.as_str()).expect("inferred stdio manifest");
    assert!(matches!(
        manifest.mcp_servers[0],
        PluginMcpServer::Stdio { .. }
    ));
    let normalized = serde_json::to_value(&manifest.mcp_servers[0]).expect("normalized MCP");
    assert!(normalized.get("requires_exclusive_execution").is_none());
    assert!(normalized.get("allows_parallel_task_execution").is_none());
}

#[test]
fn parses_browser_parallel_task_execution_capability() {
    let manifest = parse_plugin_manifest(include_str!(
        "../../../../plugins/browser/npm/chatos.plugin.json"
    ))
    .expect("browser manifest");
    let server = manifest.mcp_servers.first().expect("browser MCP server");

    assert!(!server.requires_exclusive_execution());
    assert!(server.allows_parallel_task_execution());
    let descriptors = plugin_component_descriptors(&manifest);
    let descriptor = descriptors
        .iter()
        .find(|component| component.component_key == "browser-cdp-mcp")
        .expect("browser component descriptor");
    assert_eq!(
        descriptor.metadata.get("allows_parallel_task_execution"),
        Some(&json!(true))
    );
}

#[test]
fn rejects_conflicting_exclusive_and_parallel_task_capabilities() {
    let raw = manifest_with_mcp(json!({
        "type": "stdio",
        "bin": "unsafe-mcp",
        "requiresExclusiveExecution": true,
        "allowsParallelTaskExecution": true
    }));

    assert!(parse_plugin_manifest(&raw).is_err());
}

#[test]
fn accepts_https_http_mcp_for_local_client_invocation() {
    let raw = manifest_with_mcp(json!({
        "type": "http",
        "url": "https://mcp.example.com/v1",
        "headers": {"authorization": "Bearer ${TOKEN}"}
    }));
    let manifest = parse_plugin_manifest(raw.as_str()).expect("HTTP MCP manifest");
    assert!(matches!(
        manifest.mcp_servers[0],
        PluginMcpServer::Http { .. }
    ));
}

#[test]
fn rejects_config_file_and_arbitrary_command_stdio_models() {
    let mut config = serde_json::from_str::<serde_json::Value>(
        manifest_with_mcp(json!({"bin": "open-computer-use"})).as_str(),
    )
    .unwrap();
    config["mcpServers"] = json!("./.mcp.json");
    assert!(parse_plugin_manifest(config.to_string().as_str()).is_err());

    let command = manifest_with_mcp(json!({
        "type": "stdio",
        "command": "npx",
        "args": ["open-computer-use@latest"]
    }));
    assert!(parse_plugin_manifest(command.as_str()).is_err());
}

#[test]
fn rejects_old_schema_versions() {
    let mut raw = serde_json::from_str::<serde_json::Value>(
        manifest_with_mcp(json!({"bin": "open-computer-use"})).as_str(),
    )
    .unwrap();
    raw["schemaVersion"] = json!(2);
    assert!(parse_plugin_manifest(raw.to_string().as_str()).is_err());
}

#[test]
fn accepts_and_normalizes_declarative_task_policy() {
    let manifest = parse_plugin_manifest(
        r#"{
          "schemaVersion":3,
          "name":"workflow-fixture",
          "version":"1.0.0",
          "description":"Workflow fixture",
          "author":{"name":"Fixture"},
          "skills":"./skills",
          "workflow":{"taskPolicy":{
            "policyId":" plan-first ",
            "requireMainChatTaskRoute":true,
            "requireConfirmedPlanBeforeExecution":true,
            "planningTask":{
              "requiresExecution":true,
              "requiredBuiltinKinds":["RequirementSurveyWrite","AskUser","AskUser"]
            }
          }},
          "interface":{"displayName":"Workflow","shortDescription":"Workflow","longDescription":"Workflow fixture","developerName":"Fixture","category":"Developer Tools"}
        }"#,
    )
    .expect("task policy manifest");
    let policy = manifest
        .workflow
        .and_then(|workflow| workflow.task_policy)
        .expect("task policy");
    assert_eq!(policy.policy_id, "plan-first");
    assert!(policy.require_main_chat_task_route);
    assert_eq!(
        policy.planning_task.required_builtin_kinds,
        ["AskUser", "RequirementSurveyWrite"]
    );
    assert!(policy.require_confirmed_plan_before_execution);
    assert!(policy.planning_task.requires_execution);
}

#[test]
fn normalized_manifest_transport_ignores_future_contributions() {
    let manifest = parse_plugin_manifest(
        r#"{
          "schemaVersion":3,
          "name":"forward-compatible-fixture",
          "version":"1.0.0",
          "description":"Forward-compatible normalized manifest fixture",
          "author":{"name":"Fixture"},
          "skills":"./skills",
          "interface":{"displayName":"Fixture","shortDescription":"Fixture","longDescription":"Fixture","developerName":"Fixture","category":"Developer Tools"}
        }"#,
    )
    .expect("strict raw manifest");
    let mut transport = serde_json::to_value(&manifest).expect("normalized manifest");
    transport["futureContribution"] = json!({"enabled": true});

    let decoded: PluginManifest =
        serde_json::from_value(transport).expect("forward-compatible normalized transport");
    assert_eq!(decoded, manifest);
}

#[test]
fn raw_manifest_parser_remains_strict_for_unknown_contributions() {
    let raw = r#"{
      "schemaVersion":3,
      "name":"strict-fixture",
      "version":"1.0.0",
      "description":"Strict manifest fixture",
      "author":{"name":"Fixture"},
      "skills":"./skills",
      "futureContribution":{"enabled":true},
      "interface":{"displayName":"Fixture","shortDescription":"Fixture","longDescription":"Fixture","developerName":"Fixture","category":"Developer Tools"}
    }"#;

    assert!(parse_plugin_manifest(raw).is_err());
}

#[test]
fn parses_workbench_ui_with_local_http_runtime() {
    let raw = json!({
        "schemaVersion": 3,
        "name": "diagram-studio",
        "version": "1.0.0",
        "description": "Diagram workbench",
        "author": {"name": "ChatOS"},
        "ui": [{
            "componentKey": "diagram-workbench",
            "source": "./ui/index.html",
            "surface": "workbench",
            "runtime": {
                "type": "local_http",
                "bin": "diagram-studio",
                "args": ["studio"],
                "healthPath": "/api/health",
                "launchTimeoutMs": 20000
            }
        }],
        "interface": {
            "displayName": "Diagram Studio",
            "shortDescription": "Diagrams",
            "longDescription": "Create editable technical diagrams.",
            "developerName": "ChatOS",
            "category": "Productivity"
        },
        "permissions": [{
            "permission": "process.spawn",
            "required": true,
            "components": ["diagram-workbench"]
        }]
    });
    let manifest = parse_plugin_manifest(raw.to_string().as_str()).expect("local UI runtime");
    let runtime = manifest.ui[0].runtime.as_ref().expect("runtime");
    assert_eq!(runtime.bin(), "diagram-studio");
    assert_eq!(runtime.args(), &["studio"]);
    assert_eq!(runtime.health_path(), "/api/health");
    assert_eq!(runtime.launch_timeout_ms(), 20_000);

    let descriptor = plugin_component_descriptors(&manifest)
        .into_iter()
        .find(|component| component.component_key == "diagram-workbench")
        .expect("UI descriptor");
    assert_eq!(descriptor.runtime_kind, "local_http_ui");
    assert_eq!(
        descriptor.metadata.get("runtime"),
        Some(&json!({
            "type": "local_http",
            "bin": "diagram-studio",
            "args": ["studio"],
            "healthPath": "/api/health",
            "launchTimeoutMs": 20000
        }))
    );
}

#[test]
fn rejects_unsafe_or_unpermissioned_local_ui_runtime() {
    let base = json!({
        "schemaVersion": 3,
        "name": "diagram-studio",
        "version": "1.0.0",
        "description": "Diagram workbench",
        "author": {"name": "ChatOS"},
        "ui": [{
            "componentKey": "diagram-workbench",
            "source": "./ui/index.html",
            "surface": "detail_panel",
            "runtime": {
                "type": "local_http",
                "bin": "../diagram-studio",
                "healthPath": "/../health"
            }
        }],
        "interface": {
            "displayName": "Diagram Studio",
            "shortDescription": "Diagrams",
            "longDescription": "Create editable technical diagrams.",
            "developerName": "ChatOS",
            "category": "Productivity"
        }
    });
    let error = parse_plugin_manifest(base.to_string().as_str()).expect_err("must reject");
    let message = error.to_string();
    assert!(message.contains("package.json executable name"));
    assert!(message.contains("workbench surface"));
    assert!(message.contains("safe absolute HTTP path"));
    assert!(message.contains("process.spawn"));
}

#[test]
fn parses_and_validates_project_runtime_context() {
    let mut raw = serde_json::from_str::<serde_json::Value>(
        manifest_with_mcp(json!({"bin": "open-computer-use"})).as_str(),
    )
    .unwrap();
    raw["runtimeContext"] = json!({
        "scope": "project",
        "components": ["computer-use"],
        "required": [],
        "optional": ["project.id", "workspace.id", "workspace.root"],
        "storageIsolation": "project",
        "missingContext": "device"
    });
    let manifest = parse_plugin_manifest(raw.to_string().as_str()).expect("runtime context");
    let context = manifest.runtime_context.expect("runtime context");
    assert_eq!(context.scope, PluginRuntimeContextScope::Project);
    assert_eq!(
        context.storage_isolation,
        PluginRuntimeContextStorageIsolation::Project
    );
    assert_eq!(
        context.missing_context,
        PluginRuntimeContextMissingContext::Device
    );
}

#[test]
fn rejects_unknown_runtime_context_components_and_fields() {
    let mut raw = serde_json::from_str::<serde_json::Value>(
        manifest_with_mcp(json!({"bin": "open-computer-use"})).as_str(),
    )
    .unwrap();
    raw["runtimeContext"] = json!({
        "scope": "project",
        "components": ["missing"],
        "required": ["secret.token"],
        "storageIsolation": "project",
        "missingContext": "device"
    });
    let error = parse_plugin_manifest(raw.to_string().as_str()).expect_err("invalid context");
    let message = error.to_string();
    assert!(message.contains("component is not declared"));
    assert!(message.contains("unsupported runtime context field"));
}
