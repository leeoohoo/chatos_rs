#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

# Read-only checks for the existing ChatOS production Compose stack.
set -euo pipefail

fail() {
  printf '[FAIL] %s\n' "$*" >&2
  exit 1
}

base="${1:-}"
base="${base%/}"
[[ "$base" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?$ || "$base" =~ ^http://127\.0\.0\.1:[0-9]+$ ]] ||
  fail "Provide the gateway origin, without a path, credentials or query parameters."

api=chatos-rs-memory-engine-backend-1
postgres=chatos-rs-postgres-1

health=$(docker exec "$api" curl -q -fsS --max-time 10 http://127.0.0.1:7081/health) ||
  fail "Memory API is not responding inside $api."
[[ "$health" == ok ]] || fail "Unexpected /health response."
printf '[OK] Memory API /health = ok\n'

state=$(docker ps -a --filter label=com.docker.compose.project=chatos-rs \
  --filter label=com.docker.compose.service=memory-engine-worker --format '{{.State}}') ||
  fail "Cannot inspect the Memory worker."
[[ -z "$state" ]] || fail "Found a retired worker container ($state)."
printf '[OK] No Memory worker container\n'

ready=$(docker exec -i "$postgres" sh -ec '
  exec psql -X -qAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d memory_engine
' <<'SQL'
BEGIN READ ONLY;
SELECT EXISTS (SELECT 1 FROM public._sqlx_migrations WHERE version=57 AND success)
   AND has_table_privilege('memory_engine_app','public.device_sync_vaults','SELECT')
   AND has_table_privilege('memory_engine_app','public.device_sync_vaults','INSERT')
   AND has_table_privilege('memory_engine_app','public.device_sync_vaults','UPDATE')
   AND has_table_privilege('memory_engine_app','public.device_sync_members','SELECT')
   AND has_table_privilege('memory_engine_app','public.device_sync_members','INSERT')
   AND has_table_privilege('memory_engine_app','public.device_sync_members','UPDATE')
   AND has_table_privilege('memory_engine_app','public.device_sync_events','SELECT')
   AND has_table_privilege('memory_engine_app','public.device_sync_events','INSERT');
COMMIT;
SQL
) || fail "Cannot verify migration 0057. Check the database, roles and migration log."
[[ "$ready" == t ]] || fail "Migration 0057 or runtime table permissions are missing."
printf '[OK] PostgreSQL migration 0057 and runtime privileges\n'

# The sync endpoint checks authentication before parsing the body.
probe() {
  local path="$1" expected="$2" code
  code=$(curl -q -sS --max-time 15 -o /dev/null -w '%{http_code}' \
    -H 'Content-Type: application/json' --data '{}' "$base/api/memory/$path") ||
    fail "Cannot reach the gateway for $path. Check DNS, TLS and connectivity."
  [[ "$code" == "$expected" ]] || fail "POST $path returned $code, expected $expected."
  printf '[OK] POST /api/memory/%s = %s (anonymous)\n' "$path" "$code"
}

probe device-sync 401
probe device-history 404
probe context/compose 404
printf '[PASS] Memory sync infrastructure checks\n'
