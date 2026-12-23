#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_is_bounded_and_stable() {
        let catalog = tool_catalog();
        assert!(catalog.len() < 200);
        assert!(serde_json::to_vec(&catalog).unwrap().len() < 512 * 1024);
        let names = catalog
            .iter()
            .map(|tool| tool["name"].as_str().unwrap())
            .collect::<Vec<_>>();
        let mut sorted = names.clone();
        sorted.sort_unstable();
        sorted.dedup();
        assert_eq!(names.len(), sorted.len());
    }

    #[test]
    fn following_observed_links_does_not_require_an_extra_interaction_leaf() {
        assert_eq!(browser_skill_for_tool("browser_click"), "browser-navigation");
        assert_eq!(browser_skill_for_tool("browser_fill_form"), "browser-interaction");
        assert_eq!(browser_skill_for_tool("browser_snapshot"), "browser-observation-verification");
    }

    #[test]
    fn every_tool_has_policy_metadata() {
        for tool in tool_catalog() {
            assert!(tool.pointer("/_meta/chatos~1requiredPermissions").is_some());
            assert!(tool.pointer("/_meta/chatos~1riskLevel").is_some());
            assert!(tool.pointer("/_meta/chatos~1approvalMode").is_some());
            assert!(tool.pointer("/_meta/chatos~1timeoutMs").is_some());
            assert!(tool.pointer("/_meta/chatos~1toolResultMaxChars").is_some());
            assert!(tool.pointer("/_meta/chatos~1skillGate/allOf").is_some());
            for path in [
                "/_meta/chatos~1skillGate/evidenceArgument",
                "/_meta/chatos~1skillGate/selectByArgument",
                "/inputSchema/properties/skillEvidence",
            ] {
                assert!(tool.pointer(path).is_none());
            }
            let required = tool
                .pointer("/inputSchema/required")
                .and_then(Value::as_array);
            assert!(required.is_none_or(|items| !items.contains(&json!("skillEvidence"))));
            assert!(matches!(
                tool.pointer("/_meta/chatos~1approvalMode")
                    .and_then(Value::as_str),
                Some("none" | "per_call")
            ));
        }
    }

    #[test]
    fn package_manifest_declares_every_tool_permission_for_the_browser_component() {
        let manifest: Value = serde_json::from_str(include_str!("../../../npm/chatos.plugin.json"))
            .expect("browser package manifest");
        let permissions = manifest["permissions"].as_array().unwrap();
        for tool in tool_catalog() {
            for permission in tool["_meta"]["chatos/requiredPermissions"].as_array().unwrap() {
                assert!(permissions.iter().any(|declaration| {
                    declaration["permission"] == *permission
                        && declaration["components"].as_array().unwrap()
                            .contains(&json!("browser-cdp-mcp"))
                }), "{} requires undeclared permission {permission}", tool["name"]);
            }
        }
        assert!(permissions.iter().any(|declaration| {
            declaration["permission"] == "artifact.create" && declaration["required"] == true
        }));
    }

    #[test]
    fn artifact_producing_tools_require_host_artifact_registration_permission() {
        let catalog = tool_catalog();
        for name in ["browser_screenshot", "browser_downloads", "browser_har_stop"] {
            let tool = catalog
                .iter()
                .find(|tool| tool["name"] == name)
                .unwrap_or_else(|| panic!("missing tool {name}"));
            let permissions = tool
                .pointer("/_meta/chatos~1requiredPermissions")
                .and_then(Value::as_array)
                .unwrap();
            assert!(
                permissions.contains(&json!("artifact.create")),
                "{name} must require artifact.create before returning a managed artifact"
            );
        }
    }

    #[test]
    fn browser_session_id_is_not_exposed_in_tool_schemas() {
        for tool in tool_catalog() {
            assert!(
                tool.pointer("/inputSchema/properties/browser_session_id")
                    .is_none(),
                "{} still exposes browser_session_id",
                tool["name"]
            );
            assert!(
                tool.pointer("/inputSchema/required")
                    .and_then(Value::as_array)
                    .is_none_or(|required| {
                        required
                            .iter()
                            .all(|name| name.as_str() != Some("browser_session_id"))
                    }),
                "{} still requires browser_session_id",
                tool["name"]
            );
        }
    }

    #[tokio::test]
    async fn invalid_navigation_is_rejected_before_session_or_backend_work() {
        let runtime = Arc::new(BrowserRuntime::new(vec![], std::env::temp_dir()));
        for (arguments, expected) in [
            (json!({}), "url must be a non-empty string"),
            (json!({"url": 12}), "url must be a non-empty string"),
            (json!({"url": ""}), "url must be a non-empty string"),
            (json!({"url": "  "}), "url must be a non-empty string"),
            (json!({"url": "https://example.test", "tab_id": false}), "tab_id must be a non-empty string"),
            (json!({"url": "https://example.test", "timeout_ms": "100"}), "timeout_ms must be an integer"),
            (json!({"url": "https://example.test", "timeout_ms": 0}), "timeout_ms must be an integer"),
            (json!([]), "arguments must be a JSON object"),
        ] {
            for bound in [None, Some("bound-session".to_string())] {
                let response = dispatch(runtime.clone(), Arc::new(Mutex::new(bound)), json!(1), "tools/call",
                    json!({"name": "browser_navigate", "arguments": arguments})).await;
                assert_eq!(response.pointer("/result/isError"), Some(&json!(true)));
                let text = response.pointer("/result/content/0/text").and_then(Value::as_str).unwrap();
                assert!(text.contains(expected), "{text}");
                assert!(!text.contains("session not found"), "must not reach backend");
            }
        }
        let response = dispatch(runtime, Arc::new(Mutex::new(None)), json!(1), "tools/call",
            json!({"name": "browser_navigate", "arguments": {"url": "https://example.test"}})).await;
        assert!(response.pointer("/result/content/0/text").and_then(Value::as_str).unwrap().contains("call browser_session_open first"));
    }

    #[tokio::test]
    async fn browser_session_resolution_prefers_legacy_argument_then_bound_session() {
        let active: ActiveBrowserSession = Arc::new(Mutex::new(Some("bound-session".into())));
        assert_eq!(
            resolve_browser_session_id(&json!({}), &active)
                .await
                .unwrap(),
            "bound-session"
        );
        assert_eq!(
            resolve_browser_session_id(&json!({"browser_session_id":"legacy-session"}), &active)
                .await
                .unwrap(),
            "legacy-session"
        );
    }

    #[tokio::test]
    async fn browser_session_resolution_requires_open_when_unbound() {
        let active: ActiveBrowserSession = Arc::new(Mutex::new(None));
        let error = resolve_browser_session_id(&json!({}), &active)
            .await
            .unwrap_err();
        assert!(
            error
                .to_string()
                .contains("call browser_session_open first")
        );
    }

    #[test]
    fn public_session_results_hide_internal_id() {
        let mut result = json!({
            "browser_session_id": "bs_private",
            "state": "open",
            "mode": "managed",
            "browser": {"mode": "managed"}
        });
        hide_browser_session_id_from_result(&mut result);
        assert!(result.get("browser_session_id").is_none());
        assert_eq!(result["state"], "open");
        assert_eq!(result["mode"], "managed");
    }

    #[test]
    fn isolation_always_selects_a_temporary_managed_profile() {
        for args in [
            json!({"isolated":true}),
            json!({"isolated":true, "mode":"chrome_extension", "persistent_profile":true}),
        ] {
            let request = session_open_request(args).unwrap();
            assert_eq!(request.mode, BrowserMode::Managed);
            assert!(!request.persistent_profile);
        }
        for args in [json!({}), json!({"isolated":false})] {
            assert_eq!(session_open_request(args).unwrap().mode, BrowserMode::ChromeExtension);
        }
        let resolved = session_open_request(json!({"mode":"managed","session_name":"host"})).unwrap();
        assert_eq!(resolved.mode, BrowserMode::Managed);
        assert_eq!(resolved.session_name.as_deref(), Some("host"));
        for invalid in [json!("true"), json!(null), json!(1)] {
            assert!(matches!(
                session_open_request(json!({"isolated":invalid})),
                Err(CoreError::InvalidRequest(_))
            ));
        }
    }

    #[test]
    fn session_open_hides_mode_and_keeps_internal_auto_selection_rules() {
        let tools = tool_catalog();
        let tool = tools
            .iter()
            .find(|tool| tool["name"] == "browser_session_open")
            .unwrap();
        assert_eq!(
            tool.pointer("/_meta/chatos~1approvalMode"),
            Some(&json!("per_call"))
        );
        assert_eq!(
            tool.pointer("/_meta/chatos~1requiredPermissions"),
            Some(&json!([]))
        );
        assert!(tool.pointer("/inputSchema/properties/mode").is_none());
        assert!(tool.pointer("/inputSchema/properties/headless").is_none());
        assert!(
            tool.pointer("/inputSchema/properties/persistent_profile")
                .is_none()
        );
        assert!(
            tools
                .iter()
                .all(|tool| tool["name"] != "browser_session_open_managed")
        );
        assert_eq!(
            tool.pointer("/_meta/chatos~1permissionRules/0/requiredPermissions/0"),
            Some(&json!("browser.managed.launch"))
        );
        assert_eq!(
            tool.pointer("/_meta/chatos~1permissionRules/1/requiredPermissions/0"),
            Some(&json!("browser.chrome.attach"))
        );
        assert!(
            tool.pointer("/inputSchema/properties/executable_path")
                .is_none()
        );
    }

    #[test]
    fn artifact_candidates_are_explicit_and_path_relative() {
        let candidates = artifact_registration_candidates(&json!({
            "artifacts": [{
                "artifact_id": "artifact_local",
                "relative_path": "artifact_local-report.har",
                "display_name": "report.har",
                "media_type": "application/json",
                "size_bytes": 42,
                "sha256": "a".repeat(64)
            }]
        }));
        assert_eq!(candidates.len(), 1);
        assert_eq!(candidates[0]["producer_artifact_id"], "artifact_local");
        assert!(candidates[0].get("absolute_path").is_none());
    }

    #[test]
    fn screenshot_response_keeps_artifact_registration_and_adds_model_image() {
        let result = json!({
            "artifact_id": "artifact_local",
            "relative_path": "artifact_local-screenshot.png",
            "display_name": "screenshot.png",
            "media_type": "image/png",
            "size_bytes": 8,
            "sha256": "abc123"
        });
        let image = json!({
            "type": "image",
            "data": "iVBORw0KGgo=",
            "mimeType": "image/png"
        });

        let response = tool_success_response(result, Some(image), MAX_TOOL_RESULT_CHARS);

        assert_eq!(response["content"][1]["type"], "image");
        assert_eq!(response["content"][1]["mimeType"], "image/png");
        assert_eq!(response["content"][1]["data"], "iVBORw0KGgo=");
        assert!(response["content"][1].get("image_url").is_none());
        assert_eq!(
            response["_meta"]["chatos/artifacts"][0]["producer_artifact_id"],
            "artifact_local"
        );
        assert_eq!(response["structuredContent"]["display_name"], "screenshot.png");
    }

    #[test]
    fn ordinary_artifact_response_does_not_add_model_image() {
        let response = tool_success_response(
            json!({
                "artifact_id": "artifact_download",
                "relative_path": "artifact_download-download.zip",
                "display_name": "download.zip",
                "media_type": "application/zip",
                "size_bytes": 12,
                "sha256": "def456"
            }),
            None,
            MAX_TOOL_RESULT_CHARS,
        );

        assert_eq!(response["content"].as_array().unwrap().len(), 1);
        assert_eq!(response["content"][0]["type"], "text");
        assert_eq!(
            response["_meta"]["chatos/artifacts"][0]["producer_artifact_id"],
            "artifact_download"
        );
    }
}
