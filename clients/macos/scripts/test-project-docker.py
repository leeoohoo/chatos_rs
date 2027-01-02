#!/usr/bin/env python3
"""Exercise the real macOS project terminal against disposable local Docker stacks."""

import hashlib
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile


def docker(*args, check=True):
    return subprocess.run(
        ["docker", *args], text=True, check=check, stdout=subprocess.PIPE,
    ).stdout.strip().splitlines()


def remove_fixture(root, name):
    # Never use a global prune or match an arbitrary substring.
    if root.name == "isolated":
        selector = "label=build.id=" + name
        for cid in docker("ps", "-aq", "--filter", selector):
            docker("rm", "-fv", cid)
        for network in docker("network", "ls", "-q", "--filter", selector):
            docker("network", "rm", network)
    for project in [name, name + "-nativecase"]:
        selector = "label=com.docker.compose.project=" + project
        for cid in docker("ps", "-aq", "--filter", selector):
            docker("rm", "-fv", cid)
        for network in docker("network", "ls", "-q", "--filter", selector):
            docker("network", "rm", network)
        for volume in docker("volume", "ls", "-q", "--filter", selector):
            docker("volume", "rm", volume)
    for cid in docker("ps", "-aq", "--filter", f"name=^/{name}-single$"):
        docker("rm", "-fv", cid)
    for kind, ref in [("network", name + "_scratch"), ("volume", name + "-data"),
                      ("image", name + "-sample:latest"), ("image", name + "/app:dev"),
                      ("image", name + "/app:next")]:
        if subprocess.run(["docker", kind, "inspect", ref], stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0:
            docker(kind, "rm", ref)
    homes = Path.home() / "Library/Application Support/ChatOSSwift/NativeConnector/TerminalHomes"
    key = hashlib.sha256(str(root).encode()).hexdigest()[:16]
    for path in [homes / key, homes / (key + "-read")]:
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)


def main():
    # Match ProjectDockerSession.local, even if a remote context is active.
    os.environ.pop("DOCKER_CONTEXT", None)
    socket = next(path for path in [Path.home() / ".docker/run/docker.sock", Path("/var/run/docker.sock")]
                  if path.is_socket())
    os.environ["DOCKER_HOST"] = "unix://" + str(socket)
    docker("compose", "version")
    docker("image", "inspect", "nginx:1.30-alpine", "redis:7-alpine", "--format", "{{.Id}}")
    os.chdir(Path(__file__).resolve().parents[1])
    with tempfile.TemporaryDirectory(prefix="chatos-regression-", dir="/private/tmp") as tmp:
        fixtures = {}
        try:
            kinds = ["MATRIX", "STREAM", "CLEANUP"]
            if docker("image", "ls", "-q", "postgres:17.6-alpine"):
                kinds.append("ISOLATED")
            for kind in kinds:
                root = Path(tmp) / kind.lower()
                root.mkdir()
                name = "chatos-clean-" + secrets.token_hex(8)
                fixtures[root] = name
                (root / "name").write_text(name + "\n")
                os.environ["CHATOS_DOCKER_" + kind + "_FIXTURE"] = str(root)
                if kind == "CLEANUP":
                    (root / "seed").write_text("fixture\n")
                    model = root / "native.yaml"
                    model.write_text("""services:
  native:
    image: redis:7-alpine
    volumes: ["native:/data", "./seed:/seed:ro"]
    networks: [native]
volumes:
  native: {}
networks:
  native:
    ipam:
      config: [{subnet: 10.248.189.48/28}]
""")
                    docker("compose", "-p", name + "-nativecase", "-f", str(model),
                           "up", "-d", "--pull", "never", "--no-build")
            subprocess.run(["swift", "test", "--no-parallel", "--filter",
                            "ProjectDocker(Matrix|Stream|CleanupIntegration|IsolatedBuild)Tests"], check=True)
        finally:
            errors = []
            for root, name in fixtures.items():
                try:
                    remove_fixture(root, name)
                except (OSError, subprocess.CalledProcessError) as exc:
                    errors.append(f"{name} {exc}")
            if errors:
                raise RuntimeError("Review temporary resources for " + ", ".join(errors))


if __name__ == "__main__":
    main()
