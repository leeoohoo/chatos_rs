#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Render only backend/frontend endpoints in the checked-in APISIX and Prometheus YAML."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
GATEWAY = ROOT / "docker/apisix/apisix.yaml"
METRICS = ROOT / "docker/prometheus/prometheus.yml"
ENDPOINT = re.compile(r'"([a-z0-9-]+-(?:backend|frontend)):(\d+)"')


def checked_port(port):
    if not re.fullmatch("[0-9]{1,5}", port) or not 1 <= int(port) <= 65535:
        sys.exit("Expected a service port between 1 and 65535")
    return str(int(port))


def render(source, ports, host=None):
    def replace(match):
        name, default = match.groups()
        if name not in ports and (host or name.endswith("-backend")):
            sys.exit(f"Missing service port for {name}")
        return f'"{host or name}:{ports.get(name, default)}"'

    return ENDPOINT.sub(replace, source.read_text(encoding="utf-8"))


def write_config(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_file() and path.read_text(encoding="utf-8") == content:
        return
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as out:
        out.write(content)
    temp = Path(out.name)
    try:
        temp.chmod(0o644)
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--local-host")
    parser.add_argument("--gateway", type=Path)
    parser.add_argument("--metrics", type=Path)
    parser.add_argument("--output-dir", type=Path, default=ROOT / ".chatos/routes")
    parser.add_argument("targets", nargs="*")
    args = parser.parse_args()
    if args.local_host is not None:
        if not re.fullmatch(r"[a-zA-Z0-9._-]+", args.local_host) or not args.gateway or not args.metrics:
            parser.error("Expected a local host address and two output paths")
        ports = {name: checked_port(port) for name, port in (item.split("=", 1) for item in args.targets)}
        gateway = render(GATEWAY, ports, args.local_host)
        metrics = render(METRICS, ports, "host.docker.internal")
        write_config(args.gateway, gateway)
        write_config(args.metrics, metrics)
        # An atomic replacement changes the inode behind a single-file bind mount.
        print(hashlib.sha256((gateway + metrics).encode()).hexdigest()[:16])
        return

    # The effective Compose model respects shell, dotenv and extra Compose overrides.
    services = json.load(sys.stdin)["services"]
    ports = {name: checked_port(spec["environment"]["CHATOS_SERVICE_PORT"])
             for name, spec in services.items() if name.endswith("-backend")
             and "CHATOS_SERVICE_PORT" in spec.get("environment", {})}
    for key, source in [("APISIX", GATEWAY), ("PROMETHEUS", METRICS)]:
        content = render(source, ports)
        path = source
        if content != source.read_text(encoding="utf-8"):
            # New bind source forces recreation when ports change. Keep prior files for rollback.
            revision = hashlib.sha256(content.encode()).hexdigest()[:16]
            path = args.output_dir.resolve() / revision / source.name
            write_config(path, content)
        print(f"CHATOS_{key}_CONFIG_PATH={path}")


if __name__ == "__main__":
    try:
        main()
    except (json.JSONDecodeError, KeyError, OSError):
        sys.exit("Unable to render service routes. Check Compose settings and output paths.")
