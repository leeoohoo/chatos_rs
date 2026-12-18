#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Check default-feature production targets using the repository's pinned Clippy.

The baseline contains one entry per existing call, scoped to its file and exact
expression. Remove entries as the calls are fixed. --strict lists all calls.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "scripts/non-test-unwrap-expect.json"
WINDOWS = Path("clients/windows-react/src-tauri")
LINTS = ("clippy::unwrap_used", "clippy::expect_used")
TOOLCHAIN = os.getenv("CHATOS_RUST_TOOLCHAIN")
CARGO = ["cargo", f"+{TOOLCHAIN}"] if TOOLCHAIN else ["cargo"]


def workspaces(root: Path, scope: str) -> list[Path]:
    # Include untracked new workspaces locally, and fail on missing tracked files.
    paths = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*Cargo.lock"],
        cwd=root,
    )
    dirs = {Path(os.fsdecode(p)).parent for p in paths.split(b"\0") if p}
    if Path(".") not in dirs or WINDOWS not in dirs:
        raise ValueError("Missing root or Windows Cargo.lock in workspace inventory")
    if scope == "windows":
        dirs = {WINDOWS}
    elif scope == "portable":
        dirs.remove(WINDOWS)
    return [root / directory for directory in sorted(dirs)]


def production_targets(root: Path, workspace: Path) -> set[tuple]:
    for name in ("Cargo.toml", "Cargo.lock"):
        if not (workspace / name).is_file():
            raise ValueError(f"Missing {workspace / name}")
    # Run Cargo from the repository root so nested toolchain overrides (in
    # particular Browser's standalone toolchain) cannot change CI diagnostics.
    command = [
        *CARGO, "metadata", "--locked", "--no-deps", "--format-version=1",
        "--manifest-path", workspace / "Cargo.toml",
    ]
    metadata = json.loads(subprocess.check_output(command, cwd=root))
    if Path(metadata["workspace_root"]).resolve() != workspace:
        raise ValueError(f"Unexpected workspace root for {workspace}")
    targets = {
        (package["id"], target["name"], tuple(target["kind"]))
        for package in metadata["packages"]
        if package["id"] in metadata["workspace_members"]
        for target in package["targets"]
        if not {"test", "bench", "example", "custom-build"}.intersection(target["kind"])
    }
    if not targets:
        raise ValueError(f"No production Rust targets in {workspace}")
    return targets


def compiled_sources(workspace: Path, artifact: dict) -> set[Path]:
    # rustc's dep-info lists the source files actually included by this target,
    # even for cached builds, #[path] modules and include! fragments.
    entry = Path(artifact["target"]["src_path"]).resolve()
    files = set()
    for filename in artifact["filenames"]:
        path = Path(filename)
        if path.suffix != ".rmeta":
            continue
        dep_info = path.with_name(path.stem.removeprefix("lib") + ".d")
        for line in dep_info.read_text(encoding="utf-8").splitlines():
            if line.endswith(".rs:"):
                files.add((workspace / line[:-1].replace("\\ ", " ")).resolve())
    if entry not in files:
        raise ValueError(f"Missing Rust source coverage for {entry}")
    return files


def signature(lint: str, span: dict) -> str:
    # Clippy highlights the receiver and arguments. Do not exempt whole lines,
    # directories or even other calls in the same function.
    expression = " ".join(
        line["text"][line["highlight_start"] - 1:line["highlight_end"] - 1].strip()
        for line in span["text"]
    )
    if not expression:
        raise ValueError(f"Empty diagnostic for {span['file_name']}")
    if len(expression) > 160:
        digest = hashlib.sha256(expression.encode()).hexdigest()[:24]
        expression = f"{expression[:52]} ... {expression[-68:]} [{digest}]"
    return f"{lint} {expression}"


def read_results(root: Path, workspace: Path, targets: set[tuple], output: str) -> tuple[set, dict]:
    members = {target[0] for target in targets}
    covered, files, calls = set(), set(), {}
    finished = False
    for line in output.splitlines():
        event = json.loads(line)
        if event["reason"] == "build-finished":
            finished = event["success"]
            continue
        if event.get("package_id") not in members:
            continue
        if event["reason"] == "compiler-artifact":
            target = event["target"]
            key = (event["package_id"], target["name"], tuple(target["kind"]))
            if key in targets and not event["profile"]["test"]:
                files.update(compiled_sources(workspace, event))
                covered.add(key)
        elif event["reason"] == "compiler-message":
            message = event["message"]
            lint = (message.get("code") or {}).get("code")
            if lint not in LINTS:
                continue
            spans = [span for span in message["spans"] if span["is_primary"]]
            if not spans:
                raise ValueError(f"Missing primary span for {lint}")
            for span in spans:
                path = (workspace / span["file_name"]).resolve().relative_to(root).as_posix()
                # A source included in multiple binaries is still one call site.
                key = (path, span["line_start"], span["column_start"], span["byte_end"], lint)
                calls[key] = signature(lint, span)
    if not finished or not files or targets != covered:
        missing = sorted(target[1] for target in targets - covered)
        raise ValueError(f"Incomplete Clippy coverage in {workspace}, missing targets: {missing}")
    return files, calls


def scan(root: Path, workspace: Path) -> tuple[set, dict]:
    targets = production_targets(root, workspace)
    command = [
        *CARGO, "clippy", "--quiet", "--locked", "--workspace", "--no-deps",
        "--manifest-path", workspace / "Cargo.toml", "--message-format=json",
        "--", *[f"-W{lint}" for lint in LINTS],
    ]
    result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, encoding="utf-8")
    if result.returncode:
        for line in result.stdout.splitlines():
            message = json.loads(line).get("message", {})
            if message.get("level") == "error":
                print(message["rendered"], file=sys.stderr)
        raise ValueError(f"Clippy failed in {workspace} (exit {result.returncode})")
    files, calls = read_results(root, workspace, targets, result.stdout)
    print(
        f"{workspace.relative_to(root)}: production targets={len(targets)}, "
        f"Rust files={len(files)}, calls={len(calls)}",
        flush=True,
    )
    return files, calls


def compare(calls: dict, baseline: dict, files: set[Path]) -> tuple[list, Counter]:
    # A platform-specific file can be absent from this invocation. Retire
    # unused entries in the sources we actually built, including duplicate calls.
    active = {path for path in baseline if ROOT / path in files or not (ROOT / path).is_file()}
    active.update(location[0] for location in calls)
    remaining = Counter(
        (path, expr) for path, entries in baseline.items() if path in active for expr in entries
    )
    rejected = []
    for location, expr in sorted(calls.items()):
        key = (location[0], expr)
        if remaining[key]:
            remaining[key] -= 1
        else:
            rejected.append((location, expr))
    return rejected, +remaining


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scope", choices=("all", "portable", "windows"), default="all",
                        help="portable excludes Tauri, which CI checks on Windows")
    parser.add_argument("--strict", action="store_true", help="also fail on existing calls")
    args = parser.parse_args()
    try:
        baseline = {} if args.strict else json.loads(BASELINE.read_text(encoding="utf-8"))
        files, calls = set(), {}
        for workspace in workspaces(ROOT, args.scope):
            sources, findings = scan(ROOT, workspace)
            files.update(sources)
            calls.update(findings)
        if not files:
            raise ValueError("No Rust files checked")
        rejected, unused = compare(calls, baseline, files)
        for (path, expr), count in sorted(unused.items()):
            print(f"Unused baseline count={count}: {path}: {expr}", file=sys.stderr)
        for (path, line, column, _, _), expr in rejected:
            print(f"{path}:{line}:{column}: {expr}", file=sys.stderr)
        print(
            f"Rust files checked={len(files)}, existing unwrap/expect calls={len(calls) - len(rejected)}, "
            f"rejected={len(rejected)}, unused baseline entries={sum(unused.values())}"
        )
        return int(bool(rejected or unused))
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError) as error:
        print(f"Rust unwrap/expect check failed: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
