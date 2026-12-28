# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Render production and local routes with synthetic settings, without starting services."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
EXAMPLE = ROOT / "docker/bootstrap.conf.example"
PORTS = {"USER_SERVICE_PORT": "40190", "PLUGIN_MANAGEMENT_SERVICE_PORT": "40260",
         "PLUGIN_MANAGEMENT_INTERNAL_MTLS_PORT": "40262", "LOCAL_CONNECTOR_SERVICE_PORT": "40230"}


class RouteTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.config = self.directory / "bootstrap.conf"
        self.config.write_text(EXAMPLE.read_text() + "\n" +
                               "".join(f"{key}={value}\n" for key, value in PORTS.items()))
        self.env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"],
                    "CHATOS_ROUTES_DIR": str(self.directory / "routes"),
                    "CHATOS_DOCKER_BOOTSTRAP_FILE": str(self.config),
                    "CHATOS_LOCAL_DEV_BOOTSTRAP_FILE": str(self.config),
                    "CHATOS_LOCAL_DEV_STATE_DIR": str(self.directory),
                    "CHATOS_LOCAL_DEV_HOST_ADDRESS": "192.0.2.10"}

    def run_command(self, *args, **settings):
        return subprocess.run(args, cwd=ROOT, env={**self.env, **settings}, check=True,
                              text=True, capture_output=True).stdout

    def test_host_specific_routes_also_reject_internal_paths(self):
        # The host router is consulted first, even with a higher-priority hostless rule.
        gateway = (ROOT / "docker/apisix/apisix.yaml").read_text()
        routes = gateway.split("\n  - id: ")
        guard = next(route for route in routes if route.startswith("block-host-internal-paths\n"))
        self.assertIn("    uris:\n      - /internal\n      - /internal/*", guard)
        self.assertIn("fault-injection: *reject_not_found", guard)
        host = re.compile(r"^      - ([a-z0-9.*-]+\.[a-z]+)$", re.MULTILINE)
        public_hosts = set(host.findall("\n".join(route for route in routes if route != guard)))
        self.assertIn("admin.jgoool.com", public_hosts)
        self.assertEqual(set(host.findall(guard)), public_hosts)

    def test_invalid_local_port_does_not_overwrite_previous_routes(self):
        target = self.directory / "apisix.yaml"
        target.write_text("previous")
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_command("bash", "scripts/local-dev-stack.sh", "render-routes", USER_SERVICE_PORT="65536")
        self.assertEqual(target.read_text(), "previous")

    def test_local_gateway_covers_every_host_service(self):
        self.run_command("bash", "scripts/local-dev-stack.sh", "render-routes", USER_SERVICE_PORT="41234")
        gateway = (self.directory / "apisix.yaml").read_text()
        metrics = (self.directory / "prometheus.yml").read_text()
        for port in ["39270", "39250", "41234", "40260", "40230", "7081", "39200", "39251"]:
            self.assertIn(f'"192.0.2.10:{port}"', gateway)
        self.assertNotRegex(gateway, r'-(backend|frontend):[0-9]')
        self.assertEqual(gateway.count('"192.0.2.10:39250"'), 2)
        self.assertTrue(gateway.rstrip().endswith("#END"))
        for port in ["39270", "41234", "40260", "40230", "7081"]:
            self.assertIn(f'"host.docker.internal:{port}"', metrics)
        self.assertIn('"cadvisor:8080"', metrics)

    @unittest.skipUnless(shutil.which("docker"), "requires Compose CLI")
    def test_defaults_do_not_change_the_mounted_files(self):
        self.config.write_text(EXAMPLE.read_text())
        output = self.run_command("bash", "docker/deploy.sh", "render-routes")
        paths = dict(line.split("=", 1) for line in output.splitlines())
        self.assertEqual(Path(paths["CHATOS_APISIX_CONFIG_PATH"]), ROOT / "docker/apisix/apisix.yaml")
        self.assertEqual(Path(paths["CHATOS_PROMETHEUS_CONFIG_PATH"]), ROOT / "docker/prometheus/prometheus.yml")

    @unittest.skipUnless(shutil.which("docker"), "requires Compose CLI")
    def test_custom_ports_and_explicit_urls_are_consistent(self):
        rendered = self.run_command("bash", "docker/deploy.sh", "render-routes")
        paths = dict(line.split("=", 1) for line in rendered.splitlines())
        self.assertEqual(set(paths), {"CHATOS_APISIX_CONFIG_PATH", "CHATOS_PROMETHEUS_CONFIG_PATH"})
        route_env = self.directory / "routes.env"
        route_env.write_text(rendered)
        gateway = Path(paths["CHATOS_APISIX_CONFIG_PATH"]).read_text()
        metrics = Path(paths["CHATOS_PROMETHEUS_CONFIG_PATH"]).read_text()
        for address in ["user-service-backend:40190", "plugin-management-backend:40260",
                        "local-connector-service-backend:40230"]:
            self.assertIn(address, gateway)
            self.assertIn(address, metrics)
        self.assertNotRegex(gateway + metrics, r'-backend:(39190|39260|39230)')
        self.assertIn("uri-blocker: *block_internal_api", gateway)
        self.assertTrue(gateway.rstrip().endswith("#END"))
        override = "https://example.test:41234"
        output = self.run_command(
            "docker", "compose", "-f", "docker/compose.yml", "-f", "docker/compose.platform.yml",
            "--profile", "monitoring", "--env-file", str(self.config), "--env-file", str(route_env),
            "config", "--format", "json", LOCAL_CONNECTOR_USER_SERVICE_BASE_URL=override)
        services = json.loads(output)["services"]
        for name, variable in [("apisix-gateway", "CHATOS_APISIX_CONFIG_PATH"),
                               ("prometheus", "CHATOS_PROMETHEUS_CONFIG_PATH")]:
            self.assertIn(paths[variable], [v["source"] for v in services[name]["volumes"]])
        for name, service in services.items():
            env = service.get("environment", {})
            for key, value in env.items():
                if key.endswith("_USER_SERVICE_BASE_URL"):
                    expected = override if name == "local-connector-service-backend" else "http://user-service-backend:40190"
                    self.assertEqual(value, expected)
            if name in {"user-service-backend", "plugin-management-backend", "local-connector-service-backend"}:
                self.assertIn(":" + env["CHATOS_SERVICE_PORT"] + "/", service["healthcheck"]["test"][-1])
        connector = services["local-connector-service-backend"]["environment"]
        self.assertEqual(connector["PLUGIN_MANAGEMENT_SERVICE_URL"], "http://plugin-management-backend:40260")
        self.assertEqual(connector["PLUGIN_MANAGEMENT_SERVICE_INTERNAL_URL"], "https://plugin-management-backend:40262")
        self.assertEqual(connector["LOCAL_CONNECTOR_PUBLIC_BASE_URL"], "http://localhost:40230")
        center = services["configuration-center-backend"]["environment"]
        self.assertEqual(center["CONFIG_CENTER_PLUGIN_MANAGEMENT_BASE_URL"], "http://plugin-management-backend:40260/api")
