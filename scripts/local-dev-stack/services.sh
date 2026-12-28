#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

start_backend() {
  local name="$1"
  local service_name="$2"
  local manifest="$3"
  local health_path="$4"
  local port="$5"
  local bin="${6:-}"
  local env_overrides="${7:-}"
  local log_file pid_file
  local binary
  local -a cargo_args=(build --manifest-path "$manifest")
  if [[ -z "$bin" ]]; then
    echo "[ERROR] missing binary name for $name" >&2
    exit 1
  fi
  cargo_args+=(--bin "$bin")
  binary="$(target_binary_for "$bin")"
  log_file="$(log_file_for "$name")"
  pid_file="$(pid_file_for "$name")"
  stop_service_pid "$name"
  if [[ -n "$port" && "$port" != "-" ]]; then
    stop_port_if_needed "$port" "$name"
    if [[ "$name" == "memory-engine-backend" ]]; then
      stop_port_if_needed "$MEMORY_ENGINE_INTERNAL_MTLS_PORT" "$name internal mTLS"
    fi
    if [[ "$name" == "user-service-backend" ]]; then
      stop_port_if_needed "$USER_SERVICE_INTERNAL_MTLS_PORT" "$name internal mTLS"
    fi
    if [[ "$name" == "plugin-management-backend" ]]; then
      stop_port_if_needed "$PLUGIN_MANAGEMENT_INTERNAL_MTLS_PORT" "$name internal mTLS"
    fi
    echo "[INFO] starting $name on 127.0.0.1:$port"
  else
    echo "[INFO] starting $name without HTTP listener"
  fi
  rotate_service_log "$log_file"
  (
    cd "$ROOT_DIR"
    cargo "${cargo_args[@]}"
  ) >>"$log_file" 2>&1
  local spawned_pid
  spawned_pid="$(
    export CHATOS_SERVICE_NAME="$service_name"
    export CHATOS_SERVICE_ID="${service_name}-local"
    export CHATOS_SERVICE_PORT="${port:-0}"
    export CHATOS_SERVICE_HEALTH_PATH="${health_path:-/health}"
    if config_center_secret="$(config_center_caller_signing_secret "$service_name")"; then
      export CONFIG_CENTER_CALLER_SIGNING_SECRET="$config_center_secret"
      export CONFIG_CENTER_MTLS_CLIENT_IDENTITY_PATH="$(config_center_client_identity_path "$service_name")"
    fi
    if memory_engine_identity="$(memory_engine_client_identity_path "$service_name")"; then
      export MEMORY_ENGINE_MTLS_CLIENT_IDENTITY_PATH="$memory_engine_identity"
    fi
    if user_service_identity="$(user_service_client_identity_path "$service_name")"; then
      export USER_SERVICE_MTLS_CLIENT_IDENTITY_PATH="$user_service_identity"
    fi
    if plugin_management_identity="$(plugin_management_client_identity_path "$service_name")"; then
      export PLUGIN_MANAGEMENT_MTLS_CLIENT_IDENTITY_PATH="$plugin_management_identity"
    fi
    if [[ "$name" == "memory-engine-backend" ]]; then
      export MEMORY_ENGINE_MTLS_SERVER_CERT_PATH="$MEMORY_ENGINE_MTLS_DIR/server.crt"
      export MEMORY_ENGINE_MTLS_SERVER_KEY_PATH="$MEMORY_ENGINE_MTLS_DIR/server.key"
      export MEMORY_ENGINE_MTLS_CLIENT_CA_CERT_PATH="$MEMORY_ENGINE_MTLS_DIR/ca.crt"
    fi
    if [[ "$name" == "user-service-backend" ]]; then
      export USER_SERVICE_MTLS_SERVER_CERT_PATH="$USER_SERVICE_MTLS_DIR/server.crt"
      export USER_SERVICE_MTLS_SERVER_KEY_PATH="$USER_SERVICE_MTLS_DIR/server.key"
      export USER_SERVICE_MTLS_CLIENT_CA_CERT_PATH="$USER_SERVICE_MTLS_DIR/ca.crt"
    fi
    if [[ "$name" == "plugin-management-backend" ]]; then
      export PLUGIN_MANAGEMENT_MTLS_SERVER_CERT_PATH="$PLUGIN_MANAGEMENT_MTLS_DIR/server.crt"
      export PLUGIN_MANAGEMENT_MTLS_SERVER_KEY_PATH="$PLUGIN_MANAGEMENT_MTLS_DIR/server.key"
      export PLUGIN_MANAGEMENT_MTLS_CLIENT_CA_CERT_PATH="$PLUGIN_MANAGEMENT_MTLS_DIR/ca.crt"
    fi
    if [[ -n "$env_overrides" && "$env_overrides" != "-" ]]; then
      # shellcheck disable=SC2086
      export $env_overrides
    fi
    spawn_detached "$ROOT_DIR" "$log_file" "$binary"
  )"
  echo "$spawned_pid" >"$pid_file"
  if [[ -n "$port" && "$port" != "-" && -n "$health_path" && "$health_path" != "-" ]]; then
    local origin="http://127.0.0.1:${port}"
    if [[ "$name" == "official-website-backend" ]]; then origin="$CHATOS_WEBSITE_DEV_BACKEND"; fi
    wait_for_http "$name" "${origin}${health_path}" "${CHATOS_LOCAL_DEV_HEALTH_TIMEOUT_SECONDS:-120}"
  fi
}

ensure_config_center_mtls_material() {
  "$ROOT_DIR/scripts/generate-config-center-mtls.sh" "$CONFIG_CENTER_MTLS_DIR"
}

ensure_user_service_mtls_material() {
  "$ROOT_DIR/scripts/generate-user-service-mtls.sh" "$USER_SERVICE_MTLS_DIR"
}

ensure_memory_engine_mtls_material() {
  "$ROOT_DIR/scripts/generate-memory-engine-mtls.sh" "$MEMORY_ENGINE_MTLS_DIR"
}

ensure_plugin_management_mtls_material() {
  "$ROOT_DIR/scripts/generate-plugin-management-mtls.sh" "$PLUGIN_MANAGEMENT_MTLS_DIR"
}

issue_config_center_token() {
  local caller="$1"
  local scope="$2"
  local secret
  secret="$(config_center_caller_signing_secret "$caller")"
  CONFIG_CENTER_TOKEN_CALLER="$caller" \
    CONFIG_CENTER_TOKEN_SCOPE="$scope" \
    CONFIG_CENTER_TOKEN_SECRET="$secret" \
    python3 <<'PY'
import base64
import hashlib
import hmac
import json
import os
import time
import uuid

def encode(value):
    payload = json.dumps(value, separators=(",", ":")).encode()
    return base64.urlsafe_b64encode(payload).rstrip(b"=").decode()

caller = os.environ["CONFIG_CENTER_TOKEN_CALLER"]
now = int(time.time())
header = encode({"alg": "HS256", "typ": "JWT"})
payload = encode({
    "iss": caller,
    "sub": caller,
    "caller": caller,
    "aud": "configuration-center",
    "scope": os.environ["CONFIG_CENTER_TOKEN_SCOPE"],
    "trace_id": str(uuid.uuid4()),
    "iat": now,
    "exp": now + 60,
})
signature = hmac.new(
    os.environ["CONFIG_CENTER_TOKEN_SECRET"].encode(),
    f"{header}.{payload}".encode(),
    hashlib.sha256,
).digest()
print(f"{header}.{payload}.{base64.urlsafe_b64encode(signature).rstrip(b'=').decode()}")
PY
}

wait_for_config_center_mtls() {
  local token deadline
  deadline=$((SECONDS + ${CHATOS_LOCAL_DEV_HEALTH_TIMEOUT_SECONDS:-120}))
  while (( SECONDS < deadline )); do
    token="$(issue_config_center_token user-service config.snapshot.read)"
    if curl -fsS \
      --max-time 3 \
      --cacert "$CONFIG_CENTER_MTLS_CA_CERT_PATH" \
      --cert "$(config_center_client_identity_path user-service)" \
      -H "x-config-center-caller: user-service" \
      -H "x-config-center-internal-token: $token" \
      "${CONFIG_CENTER_BASE_URL%/}/internal/config/v1/snapshots/user-service?environment=${CHATOS_ENV}" \
      >/dev/null
    then
      echo "[INFO] Configuration Center internal mTLS endpoint is ready"
      return 0
    fi
    sleep 1
  done
  echo "[ERROR] Configuration Center internal mTLS endpoint did not become ready" >&2
  return 1
}

ensure_local_connector_relay_keys() {
  local key_dir="$STATE_DIR/local-connector"
  local key_path="$key_dir/relay-signing-key.pk8"
  local key_id="${CHATOS_LOCAL_DEV_RELAY_SIGNING_KEY_ID:-relay-key-local-dev}"
  local public_key
  mkdir -p "$key_dir"
  if [[ ! -f "$key_path" ]]; then
    echo "[INFO] generating local connector relay signing key"
  fi
  if ! public_key="$(
    cargo run --quiet \
      --manifest-path "$ROOT_DIR/local_connector_service/backend/Cargo.toml" \
      --bin local_connector_dev_relay_keygen \
      -- "$key_path"
  )"; then
    echo "[ERROR] generate local connector relay signing key failed" >&2
    return 1
  fi

  export LOCAL_CONNECTOR_RELAY_SIGNING_KEY_PATH="$key_path"
  export LOCAL_CONNECTOR_RELAY_SIGNING_KEY_ID="$key_id"
  LOCAL_CONNECTOR_TRUSTED_RELAY_PUBLIC_KEYS="$(
    python3 -c 'import json, sys; print(json.dumps({sys.argv[1]: sys.argv[2]}))' "$key_id" "$public_key"
  )"
  export LOCAL_CONNECTOR_TRUSTED_RELAY_PUBLIC_KEYS
}

ensure_frontend_dependencies() {
  local app_dir="$1"
  local app_path="$ROOT_DIR/$app_dir"
  local installed_lock="$app_path/node_modules/.package-lock.json"

  if [[ ! -d "$app_path/node_modules" ]] \
    || [[ ! -f "$installed_lock" ]] \
    || [[ "$app_path/package.json" -nt "$installed_lock" ]] \
    || [[ -f "$app_path/package-lock.json" && "$app_path/package-lock.json" -nt "$installed_lock" ]]; then
    echo "[INFO] refreshing frontend dependencies: $app_dir"
    (
      cd "$app_path"
      if [[ -f package-lock.json ]]; then
        npm ci --legacy-peer-deps
      else
        npm install --legacy-peer-deps
      fi
    )
  fi
}

start_frontend() {
  local name="$1"
  local app_dir="$2"
  local port="$3"
  local log_file pid_file
  ensure_frontend_dependencies "$app_dir"
  log_file="$(log_file_for "$name")"
  pid_file="$(pid_file_for "$name")"
  stop_service_pid "$name"
  stop_port_if_needed "$port" "$name"
  echo "[INFO] starting $name on 0.0.0.0:$port"
  rotate_service_log "$log_file"
  local spawned_pid
  spawned_pid="$(
    spawn_detached "$ROOT_DIR/$app_dir" "$log_file" npm run dev -- --host 0.0.0.0 --port "$port" --strictPort
  )"
  echo "$spawned_pid" >"$pid_file"
  wait_for_port "$name" "$port" "${CHATOS_LOCAL_DEV_HEALTH_TIMEOUT_SECONDS:-120}"
}

start_all() {
  need_cmd cargo
  need_cmd npm
  need_cmd curl
  need_cmd python3
  load_local_environment
  ensure_dirs
  ensure_config_center_mtls_material
  ensure_user_service_mtls_material
  ensure_memory_engine_mtls_material
  ensure_plugin_management_mtls_material
  prepare_local_dev_apisix_config
  start_infra
  echo "[INFO] applying PostgreSQL migrations"
  "$ROOT_DIR/scripts/postgres-migrate-all.sh"
  wait_for_consul
  deregister_local_dev_services
  stop_docker_app_services
  cleanup_local_dev_processes
  deregister_local_dev_services
  register_local_dev_harness_service

  local item name service_name package health_path port bin env_overrides app_dir
  for item in "${BACKEND_SERVICES[@]}"; do
    IFS='|' read -r name service_name package health_path port bin env_overrides <<<"$item"
    if [[ "$name" == "local-connector-service-backend" ]]; then
      ensure_local_connector_relay_keys
    fi
    start_backend "$name" "$service_name" "$package" "$health_path" "$port" "$bin" "$env_overrides"
    if [[ "$name" == "configuration-center-backend" ]]; then
      wait_for_config_center_mtls
    fi
  done
  for item in "${FRONTEND_SERVICES[@]}"; do
    IFS='|' read -r name app_dir port <<<"$item"
    start_frontend "$name" "$app_dir" "$port"
  done
  print_urls
}

stop_all() {
  load_local_environment
  ensure_dirs
  deregister_local_dev_services
  local item name unused port
  for item in "${FRONTEND_SERVICES[@]}"; do
    IFS='|' read -r name unused port <<<"$item"
    stop_service_pid "$name"
    stop_port_if_needed "$port" "$name"
  done
  for item in "${BACKEND_SERVICES[@]}"; do
    IFS='|' read -r name unused unused unused port unused unused <<<"$item"
    stop_service_pid "$name"
    if [[ -n "$port" && "$port" != "-" ]]; then
      stop_port_if_needed "$port" "$name"
      if [[ "$name" == "memory-engine-backend" ]]; then
        stop_port_if_needed "$MEMORY_ENGINE_INTERNAL_MTLS_PORT" "$name internal mTLS"
      fi
      if [[ "$name" == "plugin-management-backend" ]]; then
        stop_port_if_needed "$PLUGIN_MANAGEMENT_INTERNAL_MTLS_PORT" "$name internal mTLS"
      fi
      if [[ "$name" == "user-service-backend" ]]; then
        stop_port_if_needed "$USER_SERVICE_INTERNAL_MTLS_PORT" "$name internal mTLS"
      fi
    fi
  done
  cleanup_local_dev_processes
  deregister_local_dev_services
}

status_all() {
  ensure_dirs
  local item name port pid unused container_status
  echo "[INFO] local dev stack status"
  echo
  echo "Docker infrastructure (compose project: $COMPOSE_PROJECT_NAME)"
  for name in "${INFRA_SERVICES[@]}"; do
    container_status="$(
      docker ps -a \
        --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" \
        --filter "label=com.docker.compose.service=$name" \
        --format '{{.Status}}' \
        | head -n 1
    )"
    port="$(infra_service_host_port "$name" 2>/dev/null || printf '%s' '-')"
    if [[ -n "$container_status" ]]; then
      printf '  %-36s port=%-5s %s\n' "$name" "$port" "$container_status"
    else
      printf '  %-36s port=%-5s not created\n' "$name" "$port"
    fi
  done
  echo
  echo "Host-side services"
  for item in "${BACKEND_SERVICES[@]}"; do
    IFS='|' read -r name unused unused unused port unused unused <<<"$item"
    if [[ -n "$port" && "$port" != "-" ]]; then
      pid="$(pid_for_port "$port")"
    else
      pid=""
      if [[ -f "$(pid_file_for "$name")" ]]; then
        pid="$(cat "$(pid_file_for "$name")")"
        if ! kill -0 "$pid" 2>/dev/null; then
          pid=""
        fi
      fi
    fi
    if [[ -n "$pid" ]]; then
      printf '  %-36s port=%-5s running pid=%s\n' "$name" "$port" "$pid"
    else
      printf '  %-36s port=%-5s not listening\n' "$name" "$port"
    fi
  done
  for item in "${FRONTEND_SERVICES[@]}"; do
    IFS='|' read -r name _ port <<<"$item"
    pid="$(pid_for_port "$port")"
    if [[ -n "$pid" ]]; then
      printf '  %-36s port=%-5s running pid=%s\n' "$name" "$port" "$pid"
    else
      printf '  %-36s port=%-5s not listening\n' "$name" "$port"
    fi
  done
  echo
  echo "Logs: $LOG_DIR"
}

logs_for() {
  local name="${1:-}"
  if [[ -z "$name" ]]; then
    ls -1 "$LOG_DIR" 2>/dev/null || true
    echo
    echo "Usage: $0 logs <service-name>"
    return 0
  fi
  tail -f "$(log_file_for "$name")"
}

print_urls() {
  cat <<EOF

[OK] Local dev stack startup requested.

Official website:         http://localhost:39251
Unified admin console:    http://localhost:39200
Unified gateway:          http://localhost:${APISIX_GATEWAY_PORT:-9080}
Prometheus:               http://127.0.0.1:${PROMETHEUS_PORT:-9090}
Alertmanager:             http://127.0.0.1:${ALERTMANAGER_PORT:-9093}
Grafana:                  http://127.0.0.1:${GRAFANA_PORT:-3001}
Harness:                  http://localhost:3000
Local Connector Service:  http://localhost:${LOCAL_CONNECTOR_SERVICE_PORT}

Status:  $0 status
Logs:    $0 logs <service-name>
Stop:    $0 down
EOF
}
