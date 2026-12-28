#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Read single-line bootstrap values without interpreting them as shell code."""

import json
from pathlib import Path
import re
import shutil
import subprocess
import sys


def offline_entries(source):
    # Standalone psql and offline preflight also work without the Docker CLI.
    # Accept the literal subset emitted by migrate-config-sources.py.
    entries = {}
    for line in source.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        match = re.fullmatch(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z_0-9]*)\s*=(.*)", line)
        if not match:
            raise ValueError
        key, value = match.groups()
        value = value.strip()
        if value.startswith("'"):
            literal = re.fullmatch(r"'((?:\\'|[^'])*)'\s*(?:#.*)?", value)
            if not literal:
                raise ValueError
            value = literal[1].replace("\\'", "'")
        elif "$" in value:
            sys.exit("Compose CLI is required for interpolated bootstrap values")
        elif value.startswith('"'):
            value, end = json.JSONDecoder().raw_decode(value)
            if value is None or not re.fullmatch(r"\s*(?:#.*)?", match[2].strip()[end:]):
                raise ValueError
        else:
            value = re.split(r"\s+#", value, maxsplit=1)[0].rstrip()
        entries[key] = value
    return entries


def read_entries(source):
    if not shutil.which("docker"):
        return offline_entries(source)
    spec = {"services": {"env": {"image": "scratch", "env_file": [str(source)]}}}
    result = subprocess.run(
        ["docker", "compose", "--env-file", "/dev/null", "-p", "chatos-env", "-f", "-",
         "config", "--format", "json"],
        input=json.dumps(spec), text=True, capture_output=True, check=True,
    )
    # Compose escapes dollars for another interpolation when exporting config.
    environment = json.loads(result.stdout)["services"]["env"].get("environment", {})
    return {key: value.replace("$$", "$") for key, value in environment.items() if value is not None}


def main():
    requested = set(sys.argv[2:])
    for key, value in read_entries(Path(sys.argv[1]).resolve()).items():
        if requested and key not in requested:
            continue
        if not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", key) or not isinstance(value, str):
            raise ValueError
        if any(char in value for char in ("\n", "\r", "\0")):
            raise ValueError
        print(key + "=" + value)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError):
        sys.exit("Cannot read bootstrap file. Expected single-line Compose dotenv assignments.")
