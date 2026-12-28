#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Offline rollout checks. Docker Compose renders a synthetic file, never starts services."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
EXAMPLE = ROOT / "docker/bootstrap.conf.example"
MANIFEST = ROOT / "crates/chatos_service_runtime/src/config_sources.tsv"
JWT = "user_service.security.jwt_secret"
LEGACY = "USER_SERVICE_WECHAT_MINI_PROGRAM_ENV_VERSION"
SHARED = "plugin_management.downstream.local_connector_internal_api_secret"
ALIAS = "PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_SERVICE_INTERNAL_API_SECRET"
SAMPLE = "private-test-$VARIABLE # 'literal' = 123"
SANDBOX = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"]}


class MigrationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        directory = Path(temp.name)
        self.conf = directory / "old.conf"
        self.conf.write_text(EXAMPLE.read_text().replace("USER_SERVICE_WECHAT_MINI_PROGRAM_APP_ID=",
                             "USER_SERVICE_WECHAT_MINI_PROGRAM_APP_ID=old-app-id") +
                             f"\n{LEGACY}=develop\nUSER_SERVICE_WECHAT_MINI_PROGRAM_REQUEST_TIMEOUT_MS=5000\n"
                             "USER_SERVICE_LOGIN_MAX_FAILED_ATTEMPTS=10\n")
        self.source = directory / "source.json"
        self.output = directory / "updated.conf"
        self.values = {
            JWT: SAMPLE,
            "user_service.security.previous_secret_keys": "legacy-1\nlegacy-2",
            "user_service.wechat_mini_program.app_id": None,
            "user_service.wechat_mini_program.env_version": "release",
            "local_connector.remote_control.trusted_relay_public_keys": {"relay": "public-key"},
            "local_connector.public.base_url": "https://example.test",
            "plugin_management.http.cors_origins": "https://allowed.test",
            "user_service.wechat_mini_program.request_timeout_ms": 5000,
            SHARED: "private-test-shared",
            "local_connector.downstream.plugin_management_internal_api_secret": "private-test-shared",
        }
        self.data = {
            "active": [{"release_id": "release-15", "values": self.values}],
            "defaults": {"user_service.wechat_mini_program.request_timeout_ms": 5000},
            "pending": ["user_service.login.lockout_seconds"],
        }

    def run_export(self, success=True, dry=False):
        self.source.write_text(json.dumps(self.data))
        command = [sys.executable, str(ROOT / "scripts/migrate-config-sources.py"),
                   "--source", str(self.source), "--bootstrap", str(self.conf)]
        if not dry:
            command.extend(["--output", str(self.output)])
        result = subprocess.run(command, capture_output=True, text=True, env=SANDBOX)
        logs = result.stdout + result.stderr
        self.assertNotIn("private-test", logs)
        self.assertNotIn("old-app-id", logs)
        self.assertEqual(result.returncode == 0, success, logs)

    def test_only_explicit_new_file_receives_values(self):
        before = self.conf.read_bytes()
        self.run_export(dry=True)
        self.assertFalse(self.output.exists())
        self.run_export()
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o600)
        result = self.output.read_text()
        self.assertIn("CONFIG_CENTER_MIGRATED_RELEASE_IDS=release-15", result)
        self.assertIn("USER_SERVICE_WECHAT_MINI_PROGRAM_APP_ID=old-app-id", result)
        self.assertIn("legacy-1,legacy-2", result)
        self.assertNotIn(LEGACY, result)
        self.assertNotIn("_REQUEST_TIMEOUT_MS=", result)
        self.assertNotIn("USER_SERVICE_LOGIN_MAX_FAILED_ATTEMPTS", result)
        self.assertEqual(result.count(ALIAS + "="), 1)
        self.values[JWT] = "different"
        self.run_export(success=False)
        self.assertEqual(self.output.read_text(), result)
        self.assertEqual(self.conf.read_bytes(), before)

    def test_ambiguous_or_unpublished_settings_block_export(self):
        self.data["pending"] = [JWT]
        self.run_export(success=False)
        self.data["pending"] = []
        self.data["active"].append(self.data["active"][0])
        self.run_export(success=False)
        self.data["active"].pop()
        for key, value in [(SHARED, "another-secret"), (JWT, "value\nINJECTED=1"),
                           ("user_service.wechat_mini_program.request_timeout_ms", 7000)]:
            previous = self.values[key]
            self.values[key] = value
            self.run_export(success=False)
            self.values[key] = previous
        self.assertFalse(self.output.exists())

    def test_postgres_environment_preserves_migrated_literals_with_or_without_docker(self):
        self.run_export()
        with tempfile.TemporaryDirectory() as tools:
            # No Docker CLI or daemon is needed for the standalone psql path.
            for name, command in [("python3", sys.executable), ("dirname", shutil.which("dirname"))]:
                (Path(tools) / name).symlink_to(command)
            for path in (SANDBOX["PATH"], tools):
                with self.subTest(offline=path == tools):
                    result = subprocess.run(
                        ["/bin/bash", "-euc",
                         'source scripts/compose-env.sh; load_env_file "$1" USER_SERVICE_JWT_SECRET; '
                         'test "$USER_SERVICE_JWT_SECRET" = "$2"; '
                         'test -z "${CONFIG_CENTER_MIGRATED_RELEASE_IDS+x}"',
                         "test", str(self.output), SAMPLE],
                        cwd=ROOT, env={**SANDBOX, "PATH": path}, text=True, capture_output=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertNotIn("private-test", result.stderr + result.stdout)

    @unittest.skipUnless(shutil.which("docker"), "requires Compose CLI")
    def test_compose_preserves_literals_and_only_supplies_deployment_settings(self):
        self.run_export()
        result = subprocess.run(
            ["docker", "compose", "-f", "docker/compose.yml", "-f", "docker/compose.platform.yml",
             "--env-file", str(self.output), "config", "--format", "json"],
            cwd=ROOT, env=SANDBOX, text=True, capture_output=True, check=True)
        services = json.loads(result.stdout)["services"]
        env = {name: service.get("environment", {}) for name, service in services.items()}
        user = env["user-service-backend"]
        plugin = env["plugin-management-backend"]
        local = env["local-connector-service-backend"]
        # "config" re-escapes $ so the rendered file can itself be read by Compose.
        interpolation = subprocess.run(
            [*result.args[:-2], "--environment"], cwd=ROOT, env=SANDBOX, text=True,
            capture_output=True, check=True)
        self.assertIn("USER_SERVICE_JWT_SECRET=" + SAMPLE, interpolation.stdout.splitlines())
        self.assertEqual(user["USER_SERVICE_JWT_SECRET"].replace("$$", "$"), SAMPLE)
        dev = subprocess.run(
            ["bash", "-ec", 'source scripts/local-dev-stack/support.sh; load_env_file "$1"; '
             'test "$USER_SERVICE_JWT_SECRET" = "$2"; test "$CONFIG_CENTER_MIGRATED_RELEASE_IDS" = release-15',
             "test-dev", str(self.output), SAMPLE],
            cwd=ROOT, env=SANDBOX, text=True, capture_output=True)
        self.assertEqual(dev.returncode, 0, dev.stderr)
        self.assertEqual(user["USER_SERVICE_WECHAT_MINI_PROGRAM_APP_ID"], "old-app-id")
        self.assertEqual(user["USER_SERVICE_PREVIOUS_SECRET_KEYS"], "legacy-1,legacy-2")
        self.assertEqual(local[ALIAS], plugin[ALIAS])
        self.assertEqual(local["LOCAL_CONNECTOR_PUBLIC_BASE_URL"], "https://example.test")
        self.assertEqual(plugin["PLUGIN_MANAGEMENT_CORS_ORIGINS"], "https://allowed.test")
        self.assertEqual(json.loads(local["LOCAL_CONNECTOR_TRUSTED_RELAY_PUBLIC_KEYS"]),
                         {"relay": "public-key"})
        center = env["configuration-center-backend"]
        self.assertEqual(center["CONFIG_CENTER_MIGRATED_RELEASE_IDS"], "release-15")
        target = {"user_service": user, "local_connector": local, "plugin_management": plugin,
                  "shared": local, "configuration_center": center}
        for line in MANIFEST.read_text().splitlines()[1:]:
            key, owner, alias = line.split("\t")
            if owner != "deployment":
                self.assertFalse(any(alias in block for block in env.values()), key)
            elif key.endswith("process_replicas") or key.startswith("platform.postgres."):
                continue  # Evaluated by deploy.sh before startup.
            else:
                self.assertIn(alias, target[key.split(".")[0]], key)

    def test_connection_budget_is_checked_before_deployment(self):
        for override, valid in [({}, True), ({"USER_SERVICE_POSTGRES_POOL_MIN_CONNECTIONS": "11"}, False),
                                ({"PLUGIN_MANAGEMENT_POSTGRES_PROCESS_REPLICAS": "13"}, False),
                                ({"LOCAL_CONNECTOR_POSTGRES_PROCESS_REPLICAS": "0"}, False),
                                ({"CONFIG_CENTER_POSTGRES_POOL_MAX_CONNECTIONS": "NaN"}, False),
                                ({"POSTGRES_SERVER_MAX_CONNECTIONS": "90"}, True),
                                ({"POSTGRES_SERVER_MAX_CONNECTIONS": "89"}, False)]:
            result = subprocess.run(["bash", "docker/deploy.sh", "validate-postgres-budget"],
                                    cwd=ROOT, capture_output=True,
                                    env={**SANDBOX, "CHATOS_DOCKER_BOOTSTRAP_FILE": str(self.conf), **override})
            self.assertEqual(result.returncode == 0, valid, override)


if __name__ == "__main__":
    unittest.main()
