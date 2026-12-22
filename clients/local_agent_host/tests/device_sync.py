# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Run after building the debug Host and memory_engine. Only uses disposable
loopback resources. The real API server uses a synthetic identity verifier."""
import contextlib
import http.server
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import socket
import struct
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[3]
BIN = ROOT / "target-shared/debug"
VERSION = int(re.search(r"LOCAL_AGENT_PROTOCOL_VERSION: u32 = (\d+)", (
    ROOT / "clients/local_agent_host/layers/interface/src/lib.rs").read_text()).group(1))
AUTH = "Bearer synthetic-client"


class Verify(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path != "/api/auth/verify":
            return self.send_error(404)
        owner = "alice" if self.headers.get("Authorization") == AUTH else "bob"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"principal": {
            "principal_type": "human_user", "user_id": owner,
        }}).encode())


@contextlib.contextmanager
def relay():
    # Docker only exposes this PostgreSQL instance on an ephemeral loopback port.
    password = secrets.token_hex(24)
    container = subprocess.check_output([
        "docker", "run", "--rm", "--detach", "-p", "127.0.0.1::5432",
        "-e", "POSTGRES_PASSWORD", "postgres:17-alpine"],
        env={**os.environ, "POSTGRES_PASSWORD": password}, text=True).strip()
    try:
        for _ in range(120):
            if not subprocess.call(["docker", "exec", container, "pg_isready", "-h", "127.0.0.1", "-U", "postgres"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL):
                break
            time.sleep(.25)
        pg = subprocess.check_output(["docker", "port", container, "5432/tcp"], text=True).strip()
        database = f"postgresql://postgres:{password}@{pg}/postgres"
        subprocess.run([BIN / "migrate"], check=True,
                       env={**os.environ, "MEMORY_ENGINE_MIGRATION_DATABASE_URL": database})
        subprocess.run(["cargo", "test", "--locked", "--offline", "--bin", "memory_engine",
                        "api::device_history::tests", "--", "--ignored"], check=True,
                       cwd=ROOT / "memory_engine/backend",
                       env={**os.environ, "CHATOS_ARCHIVE_TEST_DATABASE": database})
        if os.environ.get("CHATOS_REQUIRE_MEMORY_POSTGRES_TESTS") == "1":
            subprocess.run(["cargo", "test", "--locked", "--offline", "--bin", "memory_engine",
                            "--quiet", "--", "--test-threads=1"], check=True,
                           cwd=ROOT / "memory_engine/backend",
                           env={**os.environ, "MEMORY_ENGINE_DATABASE_URL": database})
        with VerifyServer() as auth, socket.socket() as sock:
            threading.Thread(target=auth.serve_forever, daemon=True).start()
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
            sock.close()
            env = {"PATH": os.environ["PATH"],
                   "MEMORY_ENGINE_HOST": "127.0.0.1", "MEMORY_ENGINE_PORT": str(port),
                   "MEMORY_ENGINE_DATABASE_URL": f"postgresql://postgres:{password}@{pg}/postgres",
                   "MEMORY_ENGINE_USER_SERVICE_BASE_URL": f"http://127.0.0.1:{auth.server_port}"}
            with subprocess.Popen([BIN / "memory_engine"], env=env, cwd=tempfile.gettempdir(),
                                  stdout=subprocess.DEVNULL) as api:
                try:
                    url = f"http://127.0.0.1:{port}"
                    for _ in range(100):
                        assert api.poll() is None, "sync-only server failed to start"
                        try:
                            with urllib.request.urlopen(url + "/health", timeout=1) as r:
                                if r.status == 200:
                                    break
                        except OSError:
                            time.sleep(.1)
                    for path in ("device-history", "context/compose", "admin/jobs"):
                        try:
                            urllib.request.urlopen(urllib.request.Request(
                                url + "/api/memory-engine/v1/" + path, data=b"{}"), timeout=3)
                        except urllib.error.HTTPError as e:
                            assert e.code == 404, (path, e.code)
                        else:
                            raise AssertionError("legacy route still exposed: " + path)
                    yield url + "/api/memory-engine/v1/device-sync"
                finally:
                    api.terminate()
                    auth.shutdown()
    finally:
        subprocess.run(["docker", "rm", "-f", container], check=True, stdout=subprocess.DEVNULL)


def VerifyServer():
    return http.server.ThreadingHTTPServer(("127.0.0.1", 0), Verify)


@contextlib.contextmanager
def device(file):
    with subprocess.Popen([BIN / "chatos_local_agent_host", "--stdio", "--database", file,
                           "--owner-user-id", "alice", "--memory-local", "--memory-source-id", "chatos"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, env={"PATH": os.environ["PATH"]}) as host:
        def command(kind, **args):
            data = json.dumps({"command_id": str(uuid.uuid4()), "protocol_version": VERSION,
                               "command": {"type": kind, "tenant_id": "alice", **args}}).encode()
            host.stdin.write(struct.pack(">I", len(data)) + data)
            host.stdin.flush()
            length, = struct.unpack(">I", host.stdout.read(4))
            assert length < 8 * 1024 * 1024
            result = json.loads(host.stdout.read(length))
            if not result["ok"]:
                raise ValueError(result["error"]["code"])
            return result["result"]
        try:
            yield command
        finally:
            host.stdin.close()
            if host.wait(timeout=10):
                raise RuntimeError("Host did not exit cleanly")


def transfer(client, kind, **kw):
    return client("device_transfer", action=dict(kind=kind, **kw))["result"]


def agent(client, kind, **kw):
    return client("device_agent_memory", source_id="chatos", thread_id="client-agent:agent:a",
                  subject_id="agent:a", project_subject_id="project:p", operation=dict(kind=kind, **kw))


def post(url, packet, expected=200, token=AUTH):
    request = urllib.request.Request(url, data=packet.encode(),
                                     headers={"Content-Type": "application/json", "Authorization": token})
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            assert response.status == expected
            return json.load(response)
    except urllib.error.HTTPError as error:
        assert error.code == expected, (error.code, expected)


def legacy_history(a):
    rows = [json.dumps(dict(id=str(i), thread="legacy", conversation="chat", project="__none__",
                            role="user", text=f"private archive {i}", created_at="2026-12-18T12:00:00Z"))
            for i in range(2)]
    digest = hashlib.sha256(b"".join(hashlib.sha256(row.encode()).digest() for row in rows)).hexdigest()
    page = dict(owner="alice", source="chatos", digest=digest, total=2, epoch=1)
    def read():
        return transfer(a, "history", query="archive", offset=0)["status"]
    for iteration in range(2):
        transfer(a, "import_history", page=dict(page, after=None, more=True, lines=rows[:1]))
        assert read()["total"] == iteration * 2
        for bad in [dict(owner="bob"), dict(after="skipped"), dict(lines=[rows[1].replace("private", "edited")])]:
            try:
                invalid = dict(page, after="0", more=False, lines=rows[1:])
                invalid.update(bad)
                transfer(a, "import_history", page=invalid)
                raise AssertionError("corrupt or mismatched archive accepted")
            except ValueError:
                pass
        transfer(a, "import_history", page=dict(page, after="0", more=False, lines=rows[1:]))
        assert len(read()["entries"]) == 2 and read()["total"] == 2
    print("PASS staged migration, atomic verification, local archive search, idempotent import")


def exercise(url, a, b):
    legacy_history(a)
    post(url.replace("device-sync", "device-history"), "{}", 404)
    code = transfer(a, "generate")["code"]

    def send(client, kind, **kw):
        packet = transfer(client, kind, **kw)["packet"]
        assert code not in packet and "test-private-text" not in packet
        return transfer(client, "apply", response=post(url, packet))

    first = send(a, "enroll", code=code)
    post(url, transfer(b, "enroll", code=transfer(b, "generate")["code"])["packet"], 409)
    second = send(b, "enroll", code=code)
    assert len(second["status"]["devices"]) == 2
    ka, kb = first["credential"], second["credential"]
    assert ka != kb and code not in ka and code not in kb
    records = [dict(run_id="demo", index=i, turn_id="t", role=role, content="test-private-text",
                    created_at=f"2026-12-18T10:00:0{i}Z") for i, role in enumerate(["user", "assistant"])]
    agent(a, "import", records=records)
    packet = transfer(a, "exchange", credential=ka)["packet"]
    assert all(secret not in packet for secret in (code, ka, kb, "test-private-text"))
    post(url, packet, 403, token="Bearer another-account")
    tampered = json.loads(packet)
    tampered["request"]["action"]["events"][0]["op"] = str(uuid.uuid4())
    post(url, json.dumps(tampered), 403)
    assert post(url, packet)["head"] == 2
    retry = post(url, packet)
    assert retry["head"] == 2
    assert transfer(a, "apply", response=retry)["status"]["uploaded"] == 2
    packet = transfer(b, "exchange", credential=kb)["packet"]
    damaged = post(url, packet)
    damaged["events"][0][1]["nonce"] = "AAAAAAAAAAAAAAAA"
    try:
        transfer(b, "apply", response=damaged)
        raise AssertionError("accepted corrupt ciphertext")
    except ValueError:
        pass
    assert send(b, "exchange", credential=kb)["status"]["downloaded"] == 2
    context = agent(b, "compose", current_turn_id="next", revision="r", budget=2048)["context"]
    assert [r["content"] for r in context["recent_records"]] == ["test-private-text"] * 2
    assert send(b, "exchange", credential=kb)["status"]["downloaded"] == 0
    send(a, "revoke", credential=ka, target=second["status"]["device"])
    post(url, transfer(b, "exchange", credential=kb)["packet"], 403)
    print("PASS two Hosts, enrollment, recovery, account isolation, retry, AEAD rollback, recall, revocation")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp, relay() as endpoint:
        with device(Path(tmp) / "a.pgstore") as left, device(Path(tmp) / "b.pgstore") as right:
            exercise(endpoint, left, right)
