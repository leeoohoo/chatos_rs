#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

# Only the loader is shell code. The bootstrap file is Compose dotenv data.
compose_env_entries() {
  [[ -f "$1" ]] || return 0
  python3 "$(dirname "${BASH_SOURCE[0]}")/read-compose-env.py" "$@"
}

load_env_file() {
  local assignments entry key
  assignments="$(compose_env_entries "$@")" || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    key="${entry%%=*}"
    if [[ -z "${!key+x}" ]]; then
      export "$entry"
    fi
  done <<< "$assignments"
}

load_postgres_env() {
  load_env_file "$1" POSTGRES_ADMIN_USER POSTGRES_USER POSTGRES_ADMIN_PASSWORD POSTGRES_PASSWORD \
    POSTGRES_HOST POSTGRES_PORT POSTGRES_ADMIN_DATABASE POSTGRES_CONTAINER_NAME COMPOSE_PROJECT_NAME \
    USER_SERVICE_DATABASE_NAME EXPECTED_MIGRATED_USER_COUNT EXPECTED_MIGRATED_WECHAT_IDENTITY_COUNT
}
