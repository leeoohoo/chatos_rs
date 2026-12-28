#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Export one active Configuration Center release without printing its values."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "crates/chatos_service_runtime/src/config_sources.tsv"
ACK = "CONFIG_CENTER_MIGRATED_RELEASE_IDS"
SQL = (ROOT / "scripts/config-source-export.sql").read_text()


class MigrationError(Exception):
    """Only include trusted setting names and constant messages in diagnostics."""


def read_source(container):
    result = subprocess.run(
        ["docker", "exec", "-i", container, "sh", "-ec",
         'PGOPTIONS="-c default_transaction_read_only=on" '
         'psql -XAtq -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d configuration_center'],
        input=SQL, text=True, capture_output=True, check=True,
    )
    return json.loads(result.stdout)


def encode(value):
    if not isinstance(value, str):
        value = json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    if any(char in value for char in ("\x00", "\r", "\n")):
        raise MigrationError("Multiline values must be converted to a single line before export")
    if re.fullmatch(r"[a-zA-Z0-9_./:+-]+", value):
        return value
    # Compose treats single-quoted dotenv values as literals, including $ and #.
    if value.endswith("\\") or "\\'" in value:
        raise MigrationError("Ambiguous escape in a deployment value, manual conversion required")
    return "'" + value.replace("'", "\\'") + "'"


def migrate(source, bootstrap):
    active = source["active"] or []
    if len(active) != 1:
        raise MigrationError("Exactly one active environment is required per bootstrap file")
    release_id = active[0]["release_id"]
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", release_id):
        raise MigrationError("Invalid release identifier")
    values, defaults = active[0]["values"], source["defaults"]
    pending = set(source["pending"] or [])
    if not isinstance(values, dict) or not isinstance(defaults, dict):
        raise MigrationError("Incomplete Configuration Center data")
    remove = {"HARNESS_PROVISIONING_ENABLED", ACK}
    updates = {}
    claimed = {}
    for line in MANIFEST.read_text().splitlines():
        if line.startswith("#"):
            continue
        key, owner, alias = line.split("\t")
        if owner != "policy" and key in pending:
            raise MigrationError(f"Resolve pending draft before exporting: {key}")
        if owner in ("policy", "internal") and alias != "-":
            remove.add(alias)
        if owner == "policy":
            continue
        value = values.get(key, defaults.get(key))
        if value is None:
            continue  # Old nulls never overrode bootstrap, e.g. WeChat credentials.
        if owner == "internal":
            if value != defaults.get(key):
                raise MigrationError(f"Review non-default implementation setting before upgrade: {key}")
            continue
        if alias in claimed and value != claimed[alias]:
            raise MigrationError(f"Conflicting service values for {alias}")
        claimed[alias] = value
        if value != defaults.get(key):
            if alias == "USER_SERVICE_PREVIOUS_SECRET_KEYS" and isinstance(value, str):
                value = ",".join(part.strip() for part in re.split(r"[,;\r\n]", value) if part.strip())
            updates[alias] = encode(value)
    if not claimed:
        raise MigrationError("No legacy deployment settings found")
    # Do not silently copy example passwords or loopback URLs out of catalog defaults.
    # A missing credential must be supplied by the operator before cutover.
    updates[ACK] = release_id
    retained, removed = [], set()
    for line in bootstrap.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            retained.append(line)
            continue
        match = re.fullmatch(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)", line)
        if not match:
            raise MigrationError("Expected one dotenv assignment per line")
        name, raw = match.groups()
        if name in remove or name in updates:
            removed.add(name)
            continue
        if name.startswith("HARNESS_") and "USER_SERVICE_" + name in claimed:
            # Old unprefixed Harness client settings were shadowed by the catalog.
            removed.add(name)
            continue
        if raw.strip().startswith(("'", '"')) and not raw.strip().endswith(raw.strip()[0]):
            raise MigrationError("Quoted assignments must be complete on a single line")
        retained.append(line)
    retained.extend(f"{key}={updates[key]}" for key in sorted(updates))
    return "\n".join(retained) + "\n", sorted(updates), sorted(removed - updates.keys())


def write_new(path, contents):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            output.write(contents)
            output.flush()
            os.fsync(output.fileno())
    except BaseException:
        path.unlink()
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bootstrap", type=Path, required=True, help="existing deployment dotenv")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--source", type=Path, help="offline JSON in the same format as the SQL result")
    group.add_argument("--container", default="chatos-rs-postgres-1")
    parser.add_argument("--output", type=Path, help="new 0600 file, omit for dry run")
    args = parser.parse_args()
    try:
        data = json.loads(args.source.read_text()) if args.source else read_source(args.container)
        contents, updated, removed = migrate(data, args.bootstrap.read_text())
        print(f"Deployment assignments ({len(updated)}):", ", ".join(updated))
        print(f"Retired assignments ({len(removed)}):", ", ".join(removed))
        if args.output:
            write_new(args.output, contents)
            print("Created private bootstrap file. Verify credentials and budget before use.")
        else:
            print("Dry run. No files or database rows changed.")
    except MigrationError as error:
        sys.exit(str(error))
    except FileExistsError:
        sys.exit("Refusing to overwrite an existing file")
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
        sys.exit("Export failed. Check source, PostgreSQL access and destination permissions.")


if __name__ == "__main__":
    main()
