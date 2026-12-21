from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[2]

OLD_FRONTEND_DIRS = (
    "config_center_service/frontend",
    "user_service/frontend",
    "memory_engine/frontend",
    "plugin_management_service/frontend",
    "task_runner_service/frontend",
)

OLD_FRONTEND_SERVICES = (
    "configuration-center-frontend",
    "user-service-frontend",
    "memory-engine-frontend",
    "plugin-management-frontend",
    "task-runner-frontend",
)


def deployment_source() -> str:
    scripts = ROOT / "scripts"
    return "\n".join(
        (scripts / name).read_text()
        for name in ("deploy-production.sh", "deploy-production-operations.sh", "deploy-production-release.sh", "deploy-production-launch.sh")
    )


class UnifiedAdminTopologyTests(unittest.TestCase):
    def test_each_selected_backend_runs_its_migration_before_cutover(self) -> None:
        deploy = deployment_source()
        start = deploy.index("  selected_migration_services=()")
        end = deploy.index('  if [[ ${#selected_migration_services[@]}', start)
        selection = deploy[start:end]
        script = (
            'selected_service="$1"\n'
            'service_is_selected() { [[ "$1" == "$selected_service" ]]; }\n'
            + selection
            + '\nprintf "%s\\n" "${selected_migration_services[@]}"\n'
        )
        for service, expected in (
            ("local-connector-service-backend", "local-connector-migrate"),
            ("memory-engine-backend", "memory-engine-migrate"),
            ("configuration-center-backend", "configuration-center-migrate"),
            ("user-service-backend", "user-service-migrate"),
            ("plugin-management-backend", "plugin-management-migrate"),
            ("admin-console-frontend", ""),
            ("gateway-config", ""),
        ):
            with self.subTest(service=service):
                result = subprocess.run(
                    ["bash", "-c", script, "migration-selection", service],
                    check=True, capture_output=True, text=True,
                )
                self.assertEqual(result.stdout.strip(), expected)

        migrations = deploy.index('    for migration_service in "${selected_migration_services[@]}"')
        cutover = deploy.index('ln -sfn "$release_dir" "$deploy_root/current.next"')
        self.assertLess(migrations, cutover)

    def test_old_frontend_projects_are_removed(self) -> None:
        for relative_path in OLD_FRONTEND_DIRS:
            self.assertFalse((ROOT / relative_path).exists(), relative_path)

    def test_compose_uses_only_the_unified_admin_frontend(self) -> None:
        compose = (ROOT / "docker/compose.yml").read_text()
        build = (ROOT / "docker/compose.build.yml").read_text()
        for content in (compose, build):
            self.assertIn("admin-console-frontend:", content)
            for service in OLD_FRONTEND_SERVICES:
                self.assertNotIn(f"{service}:", content)

    def test_gateway_exposes_scoped_admin_apis(self) -> None:
        config = (ROOT / "docker/apisix/apisix.yaml").read_text()
        for service in (
            "user-service",
            "plugin-management",
            "config-center",
        ):
            self.assertIn(f"/api/admin/{service}/*", config)
        self.assertIn("uri-blocker: &block_internal_api", config)
        self.assertIn("uri-blocker: *block_internal_api", config)
        self.assertIn("hosts: &admin_hosts", config)
        self.assertIn("hosts: *admin_hosts", config)
        self.assertIn("admin/(?:user-service|plugin-management", config)
        self.assertIn("(?:user|plugin|plugins|memory|local)", config)
        self.assertNotIn("(?:chatos|user|plugin|plugins|memory|local)", config)
        self.assertNotIn("/api/admin/memory-engine/", config)
        self.assertNotIn("uri: /api/memory/*", config)
        self.assertIn("uri: /api/memory/device-sync", config)
        self.assertIn("uri: /api/memory-engine/v1/device-sync", config)
        self.assertNotIn("/api/admin/task-runner", config)
        self.assertNotIn("/api/task/*", config)
        self.assertNotIn("id: mcp-protocol-api", config)
        self.assertNotIn("project.jgoool.com", config)
        self.assertNotIn("project-management", config)
        self.assertIn("(?:api/)?internal(?:/|\\\\?|$)", config)
        self.assertIn("admin.jgoool.com", config)
        self.assertIn('"admin-console-frontend:80"', config)

    def test_admin_does_not_forward_retired_memory_operations(self) -> None:
        template = (ROOT / "docker/nginx/admin-console.conf.template").read_text()
        self.assertNotIn("memory_engine_proxy_pass", template)
        self.assertIn("location ^~ /api/admin/memory-engine/ { return 404; }", template)
        routes = (ROOT / "admin_console/src/app/routing/AppRoutes.tsx").read_text()
        self.assertNotIn("MemoryEngineModule", routes)
        self.assertIn("wait_for_http_probe retired-admin-memory not_found", deployment_source())

    def test_sandbox_manager_public_host_is_gone(self) -> None:
        for relative_path in (
            "docker/apisix/apisix.yaml",
            "docker/nginx/jgoool-http.conf",
            "docker/nginx/jgoool-https.conf",
            "scripts/local-dev-stack/services.sh",
        ):
            content = (ROOT / relative_path).read_text()
            self.assertNotIn("sandbox.jgoool.com", content)
            self.assertNotIn("sandbox-runtime-proxy", content)

        deploy = deployment_source()
        self.assertIn('retired_sandbox_mtls="$release_dir/docker/secrets/sandbox-manager-mtls"', deploy)
        self.assertIn('rm -rf -- "$retired_sandbox_mtls"', deploy)

    def test_task_runner_public_host_and_runtime_material_are_gone(self) -> None:
        for relative_path in (
            "docker/apisix/apisix.yaml",
            "docker/nginx/jgoool-http.conf",
            "docker/nginx/jgoool-https.conf",
        ):
            content = (ROOT / relative_path).read_text()
            self.assertNotIn("task.jgoool.com", content)
            self.assertNotIn("task-runner-backend", content)

        deploy = deployment_source()
        self.assertNotIn("task.jgoool.com", deploy)
        self.assertIn('retired_task_runner_mtls="$release_dir/docker/secrets/task-runner-mtls"', deploy)
        self.assertIn('rm -rf -- "$retired_task_runner_mtls"', deploy)

    def test_full_cloud_deploy_runs_in_remote_background(self) -> None:
        deploy = deployment_source()
        self.assertIn(
            'remote_deploy_services_arg="${DEPLOY_SERVICES_CSV:-__CHATOS_ALL_SERVICES__}"',
            deploy,
        )
        self.assertIn(
            'if [[ "$deploy_services_arg" == "__CHATOS_ALL_SERVICES__" ]]; then',
            deploy,
        )
        self.assertIn("nohup setsid bash -c", deploy)
        self.assertIn('trap "" HUP', deploy)
        self.assertIn('kill -TERM -- "-$active_pid"', deploy)
        self.assertIn("previous deployment stopped; starting the new deployment", deploy)
        self.assertIn('9>&9 </dev/null >> "$log_file" 2>&1 &', deploy)
        self.assertIn('printf \'%s\\n\' "$deployment_pid" > "$pid_file"', deploy)
        self.assertIn("deployment is running in the server background", deploy)

        online = (ROOT / "scripts/deploy-online.sh").read_text()
        self.assertIn('local target="${1:-deploy}"', online)
        self.assertIn('exec tail -n 200 -F "$log_file"', online)
        self.assertIn("the server deployment will continue", online)

    def test_cloud_deploy_retries_labeled_http_probes(self) -> None:
        deploy = deployment_source()
        self.assertIn("wait_for_http_probe()", deploy)
        self.assertIn("attempt <= 12", deploy)
        self.assertIn("deployment probe $label returned HTTP", deploy)
        self.assertIn("deployment probe $label remained unavailable", deploy)
        self.assertIn("wait_for_http_probe local-user-service-health success", deploy)
        self.assertIn("wait_for_http_probe local-connector-route route", deploy)
        self.assertIn('wait_for_http_probe "public-$url" success', deploy)
        self.assertIn(
            "wait_for_http_probe public-admin-session-write-route route", deploy
        )
        self.assertIn(
            "https://admin.jgoool.com/api/admin/user-service/auth/admin/session",
            deploy,
        )
        self.assertIn(
            "wait_for_http_probe public-local-runtime-context-assertion-route unauthorized",
            deploy,
        )
        self.assertIn(
            "https://gateway.jgoool.com/api/local/runtime-context-assertions",
            deploy,
        )

    def test_shared_gateway_clients_never_call_backend_local_connector_namespace(self) -> None:
        client_source_roots = [
            ROOT / "clients/local_agent_host/src",
            ROOT / "clients/macos/Sources/ChatOSAPI",
        ]
        source_extensions = {".rs", ".swift", ".ts", ".tsx", ".js", ".jsx"}
        offenders = []
        for source_root in client_source_roots:
            for path in source_root.rglob("*"):
                if (
                    path.suffix in source_extensions
                    and "/api/local-connectors" in path.read_text()
                ):
                    offenders.append(str(path.relative_to(ROOT)))

        self.assertEqual(
            offenders,
            [],
            "external clients must use the public /api/local namespace",
        )

    def test_dedicated_connector_host_keeps_its_public_protocol_paths(self) -> None:
        runtime_configuration = (
            ROOT / "clients/macos/Sources/ChatOSApp/Infrastructure/RuntimeConfiguration.swift"
        ).read_text()
        gateway = (
            ROOT / "clients/macos/Sources/ChatOSConnector/NativeConnectorGateway.swift"
        ).read_text()
        connection = (
            ROOT
            / "clients/macos/Sources/ChatOSConnector/NativeLocalConnectorService+GatewayConnection.swift"
        ).read_text()

        self.assertIn('connectorBaseURL: URL(string: "https://connector.jgoool.com")!', runtime_configuration)
        self.assertIn('"/api/local-connectors/devices"', gateway)
        self.assertIn('"/api/local-connectors/workspaces"', gateway)
        self.assertIn('"/api/local-connectors/config/runtime"', gateway)
        self.assertIn('let path = "/api/local-connectors/devices/\\(deviceID)/connect"', connection)

    def test_every_release_restores_canonical_public_ingress(self) -> None:
        deploy = deployment_source()
        backup = 'nginx_backup="$deploy_root/backups/chatos-nginx-$release_tag.conf"'
        install = (
            'install -m 0644 "$release_dir/docker/nginx/jgoool-https.conf" '
            '"$nginx_target"'
        )

        self.assertIn(backup, deploy)
        self.assertIn(install, deploy)
        self.assertNotIn(
            "if (( deploy_all == 1 || deploy_gateway_config == 1 )); then\n"
            f"  {backup}",
            deploy,
        )
        self.assertNotIn(
            "if (( deploy_all == 1 || deploy_gateway_config == 1 )); then\n"
            f"  {install}",
            deploy,
        )

    def test_full_cloud_deploy_starts_postgres_before_import_verification(self) -> None:
        deploy = deployment_source()
        start = deploy.index("start_release_with_retries()")
        helper_call = deploy.index('ensure_release_postgres_running "$target_release"', start)
        fast_start = deploy.index("./docker/deploy.sh fast", start)
        self.assertLess(helper_call, fast_start)
        self.assertIn("PostgreSQL is $health before production import verification", deploy)

    def test_memory_deploy_retires_workers_before_success(self) -> None:
        deploy = deployment_source()
        compose = (ROOT / "docker/compose.yml").read_text()
        self.assertNotIn("memory-engine-worker:", compose)
        self.assertNotIn("MEMORY_ENGINE_WORKER_ENABLED", compose)
        self.assertNotIn("docker start chatos-rs-memory-engine-worker", deploy)
        self.assertIn("label=com.docker.compose.service=memory-engine-worker", deploy)
        retirement = deploy.index("  retire_memory_workers\n")
        check = deploy.index('bash "$release_dir/scripts/check-memory-deploy.sh"')
        self.assertLess(deploy.index("wait_for_http_probe public-memory-device-sync"), retirement)
        self.assertLess(retirement, check)
        self.assertLess(check, deploy.index("write_deploy_status complete healthy"))

    def test_release_fetches_are_bounded_and_retried(self) -> None:
        deploy = deployment_source()

        self.assertEqual(deploy.count("fetch_release_branch_with_retries()"), 2)
        self.assertEqual(deploy.count("http.lowSpeedTime=20"), 2)
        self.assertEqual(deploy.count("GIT_TERMINAL_PROMPT=0 git"), 2)
        self.assertIn(
            'fetch_release_branch_with_retries "$ROOT_DIR" "$DEPLOY_BRANCH"', deploy
        )
        self.assertIn(
            'fetch_release_branch_with_retries "$source_repo" "$deploy_branch"', deploy
        )
        self.assertNotIn('git fetch --quiet origin "$DEPLOY_BRANCH"', deploy)


if __name__ == "__main__":
    unittest.main()
