#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

resolve_local_dev_host_address() {
  local bridge_address
  if [[ -n "${CHATOS_LOCAL_DEV_HOST_ADDRESS:-}" ]]; then
    printf '%s\n' "$CHATOS_LOCAL_DEV_HOST_ADDRESS"
    return 0
  fi
  if [[ "$(uname -s)" == "Darwin" ]] && command -v ifconfig >/dev/null 2>&1; then
    bridge_address="$(ifconfig bridge100 2>/dev/null | awk '/inet / { print $2; exit }')"
    if [[ -n "$bridge_address" ]]; then
      printf '%s\n' "$bridge_address"
      return 0
    fi
  fi
  printf '%s\n' "host.docker.internal"
}

load_local_environment() {
  load_env_file "$ENV_FILE"
  load_env_file "${CHATOS_LOCAL_DEV_OBJECT_STORAGE_ENV_FILE:-$STATE_DIR/object-storage.env}"
  export_local_env
  local port
  for port in "$CONFIG_CENTER_PORT" "$USER_SERVICE_PORT" "$PLUGIN_MANAGEMENT_SERVICE_PORT" \
    "$LOCAL_CONNECTOR_SERVICE_PORT" "$OFFICIAL_WEBSITE_PORT" "$MEMORY_ENGINE_PORT" \
    "$USER_SERVICE_INTERNAL_MTLS_PORT" "$PLUGIN_MANAGEMENT_INTERNAL_MTLS_PORT" \
    "$CONFIG_CENTER_INTERNAL_MTLS_PORT" "$MEMORY_ENGINE_INTERNAL_MTLS_PORT"; do
    if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
      echo "[ERROR] invalid local service port" >&2
      return 1
    fi
  done
  # Use the same ports for registration, health checks, routing, status and cleanup.
  BACKEND_SERVICES=(
    "configuration-center-backend|configuration-center|config_center_service/backend/Cargo.toml|/health|${CONFIG_CENTER_PORT}|config_center_service_backend|-"
    "user-service-backend|user-service|user_service/backend/Cargo.toml|/api/health|${USER_SERVICE_PORT}|user_service_backend|-"
    "memory-engine-backend|memory-engine|memory_engine/backend/Cargo.toml|/health|${MEMORY_ENGINE_PORT}|memory_engine|-"
    "plugin-management-backend|plugin-management-service|plugin_management_service/backend/Cargo.toml|/api/health|${PLUGIN_MANAGEMENT_SERVICE_PORT}|plugin_management_service_backend|-"
    "local-connector-service-backend|local-connector-service|local_connector_service/backend/Cargo.toml|/api/health|${LOCAL_CONNECTOR_SERVICE_PORT}|local_connector_service_backend|-"
    "official-website-backend|official-website|official_website_service/backend/Cargo.toml|/health|${OFFICIAL_WEBSITE_PORT}|official_website_service_backend|-"
  )

  FRONTEND_SERVICES=(
    "admin-console-frontend|admin_console|39200"
    "official-website-frontend|official_website_service/frontend|39251"
  )
}

export_local_env() {
  local postgres_host postgres_port postgres_app_password postgres_migration_password host_address
  postgres_host="$(env_value POSTGRES_HOST 127.0.0.1)"
  postgres_port="$(env_value POSTGRES_PORT 5433)"
  postgres_app_password="$(env_value POSTGRES_APP_PASSWORD chatos_local_app_password)"
  postgres_migration_password="$(env_value POSTGRES_MIGRATION_PASSWORD chatos_local_migration_password)"
  host_address="$(resolve_local_dev_host_address)"
  export CHATOS_LOCAL_DEV_HOST_ADDRESS="$host_address"
  if [[ "$host_address" == "host.docker.internal" ]]; then
    export CHATOS_LOCAL_DEV_HOST_GATEWAY=host-gateway
  else
    export CHATOS_LOCAL_DEV_HOST_GATEWAY="$host_address"
  fi
  export CHATOS_ENV="${CHATOS_LOCAL_DEV_ENV:-local}"
  export CHATOS_SERVICE_RUNTIME_ENABLED="${CHATOS_LOCAL_DEV_SERVICE_RUNTIME_ENABLED:-true}"
  export CHATOS_SERVICE_DISCOVERY_MODE="${CHATOS_LOCAL_DEV_DISCOVERY_MODE:-consul,static}"
  export CHATOS_CONSUL_HTTP_ADDR="${CHATOS_LOCAL_DEV_CONSUL_HTTP_ADDR:-http://127.0.0.1:8500}"
  export CHATOS_SERVICE_ADDRESS="${CHATOS_LOCAL_DEV_SERVICE_ADDRESS:-127.0.0.1}"
  export CHATOS_SERVICE_CHECK_ADDRESS="${CHATOS_LOCAL_DEV_SERVICE_CHECK_ADDRESS:-$host_address}"
  export CONFIG_CENTER_HOST="${CONFIG_CENTER_HOST:-0.0.0.0}"
  export CONFIG_CENTER_PORT="${CONFIG_CENTER_PORT:-${CONFIG_CENTER_BACKEND_PORT:-39270}}"
  # Bind the website only to the Docker-facing host interface when one is known.
  local website_host="$host_address"
  if [[ "$host_address" == "host.docker.internal" ]]; then
    website_host=127.0.0.1
    if [[ "$(uname -s)" == Linux ]]; then
      website_host="$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true)"
    fi
  fi
  export OFFICIAL_WEBSITE_HOST="${OFFICIAL_WEBSITE_HOST:-${website_host:-127.0.0.1}}"
  local website_target="$OFFICIAL_WEBSITE_HOST"
  if [[ "$website_target" == "0.0.0.0" ]]; then website_target=127.0.0.1; fi
  export OFFICIAL_WEBSITE_PORT="${OFFICIAL_WEBSITE_PORT:-39250}"
  export CHATOS_WEBSITE_DEV_BACKEND="http://${website_target}:${OFFICIAL_WEBSITE_PORT}"
  export CHATOS_ADMIN_DEV_GATEWAY="${CHATOS_ADMIN_DEV_GATEWAY:-http://127.0.0.1:${APISIX_GATEWAY_PORT:-9080}}"
  export CONFIG_CENTER_INTERNAL_MTLS_PORT="${CONFIG_CENTER_INTERNAL_MTLS_PORT:-39272}"
  export CONFIG_CENTER_BASE_URL="${CONFIG_CENTER_BASE_URL:-https://127.0.0.1:${CONFIG_CENTER_INTERNAL_MTLS_PORT}}"
  export CONFIG_CENTER_MTLS_DIR="${CONFIG_CENTER_MTLS_DIR:-$STATE_DIR/config-center-mtls}"
  export CONFIG_CENTER_MTLS_SERVER_CERT_PATH="${CONFIG_CENTER_MTLS_SERVER_CERT_PATH:-$CONFIG_CENTER_MTLS_DIR/server.crt}"
  export CONFIG_CENTER_MTLS_SERVER_KEY_PATH="${CONFIG_CENTER_MTLS_SERVER_KEY_PATH:-$CONFIG_CENTER_MTLS_DIR/server.key}"
  export CONFIG_CENTER_MTLS_CLIENT_CA_CERT_PATH="${CONFIG_CENTER_MTLS_CLIENT_CA_CERT_PATH:-$CONFIG_CENTER_MTLS_DIR/ca.crt}"
  export CONFIG_CENTER_MTLS_CA_CERT_PATH="${CONFIG_CENTER_MTLS_CA_CERT_PATH:-$CONFIG_CENTER_MTLS_DIR/ca.crt}"
  export PLUGIN_MANAGEMENT_MTLS_DIR="${PLUGIN_MANAGEMENT_MTLS_DIR:-$STATE_DIR/plugin-management-mtls}"
  export PLUGIN_MANAGEMENT_MTLS_SERVER_CERT_PATH="${PLUGIN_MANAGEMENT_MTLS_SERVER_CERT_PATH:-$PLUGIN_MANAGEMENT_MTLS_DIR/server.crt}"
  export PLUGIN_MANAGEMENT_MTLS_SERVER_KEY_PATH="${PLUGIN_MANAGEMENT_MTLS_SERVER_KEY_PATH:-$PLUGIN_MANAGEMENT_MTLS_DIR/server.key}"
  export PLUGIN_MANAGEMENT_MTLS_CLIENT_CA_CERT_PATH="${PLUGIN_MANAGEMENT_MTLS_CLIENT_CA_CERT_PATH:-$PLUGIN_MANAGEMENT_MTLS_DIR/ca.crt}"
  export PLUGIN_MANAGEMENT_MTLS_CA_CERT_PATH="${PLUGIN_MANAGEMENT_MTLS_CA_CERT_PATH:-$PLUGIN_MANAGEMENT_MTLS_DIR/ca.crt}"
  export USER_SERVICE_MTLS_DIR="${USER_SERVICE_MTLS_DIR:-$STATE_DIR/user-service-mtls}"
  export USER_SERVICE_MTLS_SERVER_CERT_PATH="${USER_SERVICE_MTLS_SERVER_CERT_PATH:-$USER_SERVICE_MTLS_DIR/server.crt}"
  export USER_SERVICE_MTLS_SERVER_KEY_PATH="${USER_SERVICE_MTLS_SERVER_KEY_PATH:-$USER_SERVICE_MTLS_DIR/server.key}"
  export USER_SERVICE_MTLS_CLIENT_CA_CERT_PATH="${USER_SERVICE_MTLS_CLIENT_CA_CERT_PATH:-$USER_SERVICE_MTLS_DIR/ca.crt}"
  export USER_SERVICE_MTLS_CA_CERT_PATH="${USER_SERVICE_MTLS_CA_CERT_PATH:-$USER_SERVICE_MTLS_DIR/ca.crt}"
  export MEMORY_ENGINE_MTLS_DIR="${MEMORY_ENGINE_MTLS_DIR:-$STATE_DIR/memory-engine-mtls}"
  export MEMORY_ENGINE_MTLS_CA_CERT_PATH="${MEMORY_ENGINE_MTLS_CA_CERT_PATH:-$MEMORY_ENGINE_MTLS_DIR/ca.crt}"
  export CONFIG_CENTER_LOCAL_CONNECTOR_SERVICE_CALLER_SIGNING_SECRET="${CONFIG_CENTER_LOCAL_CONNECTOR_SERVICE_CALLER_SIGNING_SECRET:-change_me_config_center_local_connector_signing_secret}"
  export CONFIG_CENTER_MEMORY_ENGINE_CALLER_SIGNING_SECRET="${CONFIG_CENTER_MEMORY_ENGINE_CALLER_SIGNING_SECRET:-change_me_config_center_memory_engine_signing_secret}"
  export CONFIG_CENTER_OFFICIAL_WEBSITE_CALLER_SIGNING_SECRET="${CONFIG_CENTER_OFFICIAL_WEBSITE_CALLER_SIGNING_SECRET:-change_me_config_center_official_website_signing_secret}"
  export CONFIG_CENTER_PLUGIN_MANAGEMENT_SERVICE_CALLER_SIGNING_SECRET="${CONFIG_CENTER_PLUGIN_MANAGEMENT_SERVICE_CALLER_SIGNING_SECRET:-change_me_config_center_plugin_management_signing_secret}"
  export CONFIG_CENTER_USER_SERVICE_CALLER_SIGNING_SECRET="${CONFIG_CENTER_USER_SERVICE_CALLER_SIGNING_SECRET:-change_me_config_center_user_service_signing_secret}"
  export CHATOS_AI_CONNECT_TIMEOUT_SECS="${CHATOS_AI_CONNECT_TIMEOUT_SECS:-15}"
  export CHATOS_AI_READ_TIMEOUT_SECS="${CHATOS_AI_READ_TIMEOUT_SECS:-300}"
  export CONFIG_CENTER_CONSUL_REQUIRED="${CONFIG_CENTER_CONSUL_REQUIRED:-false}"
  export VITE_CONFIG_CENTER_URL="${VITE_CONFIG_CENTER_URL:-http://localhost:39271}"

  export OPENAI_API_KEY="${OPENAI_API_KEY:-}"
  export OPENAI_BASE_URL="${OPENAI_BASE_URL:-https://api.openai.com/v1}"
  export MINIO_API_PORT="${MINIO_API_PORT:-39000}"
  export MINIO_CONSOLE_PORT="${MINIO_CONSOLE_PORT:-39001}"
  export MINIO_ROOT_USER="${MINIO_ROOT_USER:-chatos_local}"
  export MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-chatos_local_secret_change_me}"
  export CHATOS_OBJECT_STORAGE_ENDPOINT="${CHATOS_OBJECT_STORAGE_ENDPOINT:-http://127.0.0.1:${MINIO_API_PORT}}"
  export CHATOS_OBJECT_STORAGE_REGION="${CHATOS_OBJECT_STORAGE_REGION:-us-east-1}"
  export CHATOS_OBJECT_STORAGE_BUCKET="${CHATOS_OBJECT_STORAGE_BUCKET:-chatos-attachments}"
  export CHATOS_OBJECT_STORAGE_ACCESS_KEY="${CHATOS_OBJECT_STORAGE_ACCESS_KEY:-${MINIO_ACCESS_KEY:-${MINIO_ROOT_USER:-}}}"
  export CHATOS_OBJECT_STORAGE_SECRET_KEY="${CHATOS_OBJECT_STORAGE_SECRET_KEY:-${MINIO_SECRET_KEY:-${MINIO_ROOT_PASSWORD:-}}}"
  export CHATOS_OBJECT_STORAGE_FORCE_PATH_STYLE="${CHATOS_OBJECT_STORAGE_FORCE_PATH_STYLE:-true}"
  if [[ -z "${CADVISOR_DOCKER_SOCKET:-}" && -S "$HOME/.docker/run/docker.sock" ]]; then
    export CADVISOR_DOCKER_SOCKET="$HOME/.docker/run/docker.sock"
  else
    export CADVISOR_DOCKER_SOCKET="${CADVISOR_DOCKER_SOCKET:-/var/run/docker.sock}"
  fi
  export POSTGRES_HOST="$postgres_host"
  export POSTGRES_PORT="$postgres_port"
  export POSTGRES_ADMIN_USER="${POSTGRES_ADMIN_USER:-chatos_admin}"
  export POSTGRES_ADMIN_PASSWORD="${POSTGRES_ADMIN_PASSWORD:-chatos_local_admin_password}"
  export POSTGRES_APP_PASSWORD="$postgres_app_password"
  export POSTGRES_MIGRATION_PASSWORD="$postgres_migration_password"

  export CHATOS_ADMIN_USERNAME="${CHATOS_ADMIN_USERNAME:-admin}"
  export CHATOS_ADMIN_PASSWORD="${CHATOS_ADMIN_PASSWORD:-ChatOS-Local-Admin-2026!}"
  export CHATOS_ADMIN_DISPLAY_NAME="${CHATOS_ADMIN_DISPLAY_NAME:-System Admin}"
  export USER_SERVICE_ALLOW_EMPTY_DATABASE_ADMIN_CREATION="${CHATOS_LOCAL_DEV_ALLOW_EMPTY_DATABASE_ADMIN_CREATION:-${USER_SERVICE_ALLOW_EMPTY_DATABASE_ADMIN_CREATION:-true}}"
  export AUTH_JWT_SECRET="${AUTH_JWT_SECRET:-dev-only-change-me-please}"
  export USER_SERVICE_JWT_SECRET="${USER_SERVICE_JWT_SECRET:-change_me_user_service_secret}"
  export PLUGIN_MANAGEMENT_MEMORY_ENGINE_INTERNAL_API_SECRET="${PLUGIN_MANAGEMENT_MEMORY_ENGINE_INTERNAL_API_SECRET:-change_me_plugin_management_memory_engine_secret}"
  export USER_SERVICE_MEMORY_ENGINE_INTERNAL_API_SECRET="${USER_SERVICE_MEMORY_ENGINE_INTERNAL_API_SECRET:-change_me_user_service_memory_engine_secret}"

  export USER_SERVICE_HOST="${USER_SERVICE_HOST:-0.0.0.0}"
  export USER_SERVICE_PORT="${USER_SERVICE_PORT:-39190}"
  export USER_SERVICE_INTERNAL_MTLS_PORT="${USER_SERVICE_INTERNAL_MTLS_PORT:-39192}"
  export MEMORY_ENGINE_HOST="${MEMORY_ENGINE_HOST:-0.0.0.0}"
  export MEMORY_ENGINE_PORT="${MEMORY_ENGINE_PORT:-7081}"
  export MEMORY_ENGINE_INTERNAL_MTLS_PORT="${MEMORY_ENGINE_INTERNAL_MTLS_PORT:-7083}"
  export PLUGIN_MANAGEMENT_SERVICE_HOST="${PLUGIN_MANAGEMENT_SERVICE_HOST:-0.0.0.0}"
  export PLUGIN_MANAGEMENT_SERVICE_PORT="${PLUGIN_MANAGEMENT_SERVICE_PORT:-39260}"
  export PLUGIN_MANAGEMENT_INTERNAL_MTLS_PORT="${PLUGIN_MANAGEMENT_INTERNAL_MTLS_PORT:-39262}"
  export PLUGIN_MANAGEMENT_SERVICE_URL="${PLUGIN_MANAGEMENT_SERVICE_URL:-http://127.0.0.1:${PLUGIN_MANAGEMENT_SERVICE_PORT}}"
  export PLUGIN_MANAGEMENT_SERVICE_INTERNAL_URL="${PLUGIN_MANAGEMENT_SERVICE_INTERNAL_URL:-https://127.0.0.1:${PLUGIN_MANAGEMENT_INTERNAL_MTLS_PORT}}"
  export PLUGIN_MANAGEMENT_ARTIFACT_STORAGE_DIR="${PLUGIN_MANAGEMENT_ARTIFACT_STORAGE_DIR:-$STATE_DIR/plugin-artifacts}"
  export PLUGIN_MANAGEMENT_ARTIFACT_PUBLIC_BASE_URL="${PLUGIN_MANAGEMENT_ARTIFACT_PUBLIC_BASE_URL:-http://127.0.0.1:${PLUGIN_MANAGEMENT_SERVICE_PORT}}"
  export LOCAL_CONNECTOR_SERVICE_HOST="${LOCAL_CONNECTOR_SERVICE_HOST:-0.0.0.0}"
  export LOCAL_CONNECTOR_SERVICE_PORT="${LOCAL_CONNECTOR_SERVICE_PORT:-39230}"
  export HOST="${HOST:-0.0.0.0}"
  export CONFIG_CENTER_DATABASE_URL="postgresql://config_center_app:${CONFIG_CENTER_APP_PASSWORD:-$postgres_app_password}@${postgres_host}:${postgres_port}/configuration_center"
  export USER_SERVICE_DATABASE_URL="postgresql://user_service_app:${USER_SERVICE_APP_PASSWORD:-$postgres_app_password}@${postgres_host}:${postgres_port}/user_service"
  export PLUGIN_MANAGEMENT_SERVICE_DATABASE_URL="postgresql://plugin_management_app:${PLUGIN_MANAGEMENT_APP_PASSWORD:-$postgres_app_password}@${postgres_host}:${postgres_port}/plugin_management_service"
  export LOCAL_CONNECTOR_DATABASE_URL="postgresql://local_connector_app:${LOCAL_CONNECTOR_APP_PASSWORD:-$postgres_app_password}@${postgres_host}:${postgres_port}/local_connector_service"
  export MEMORY_ENGINE_DATABASE_URL="postgresql://memory_engine_app:${MEMORY_ENGINE_APP_PASSWORD:-$postgres_app_password}@${postgres_host}:${postgres_port}/memory_engine"
  export CONFIG_CENTER_MIGRATION_DATABASE_URL="postgresql://config_center_migrator:${CONFIG_CENTER_MIGRATOR_PASSWORD:-$postgres_migration_password}@${postgres_host}:${postgres_port}/configuration_center"
  export USER_SERVICE_MIGRATION_DATABASE_URL="postgresql://user_service_migrator:${USER_SERVICE_MIGRATOR_PASSWORD:-$postgres_migration_password}@${postgres_host}:${postgres_port}/user_service"
  export PLUGIN_MANAGEMENT_MIGRATION_DATABASE_URL="postgresql://plugin_management_migrator:${PLUGIN_MANAGEMENT_MIGRATOR_PASSWORD:-$postgres_migration_password}@${postgres_host}:${postgres_port}/plugin_management_service"
  export LOCAL_CONNECTOR_MIGRATION_DATABASE_URL="postgresql://local_connector_migrator:${LOCAL_CONNECTOR_MIGRATOR_PASSWORD:-$postgres_migration_password}@${postgres_host}:${postgres_port}/local_connector_service"
  export MEMORY_ENGINE_MIGRATION_DATABASE_URL="postgresql://memory_engine_migrator:${MEMORY_ENGINE_MIGRATOR_PASSWORD:-$postgres_migration_password}@${postgres_host}:${postgres_port}/memory_engine"

  export MEMORY_ENGINE_USER_SERVICE_BASE_URL="${MEMORY_ENGINE_USER_SERVICE_BASE_URL:-http://127.0.0.1:${USER_SERVICE_PORT}}"
  export MEMORY_ENGINE_USER_SERVICE_INTERNAL_BASE_URL="${MEMORY_ENGINE_USER_SERVICE_INTERNAL_BASE_URL:-https://127.0.0.1:${USER_SERVICE_INTERNAL_MTLS_PORT}}"
  export OFFICIAL_WEBSITE_USER_SERVICE_BASE_URL="${OFFICIAL_WEBSITE_USER_SERVICE_BASE_URL:-http://127.0.0.1:${USER_SERVICE_PORT}}"
  export CONFIG_CENTER_USER_SERVICE_BASE_URL="${CONFIG_CENTER_USER_SERVICE_BASE_URL:-http://127.0.0.1:${USER_SERVICE_PORT}}"
  export MEMORY_ENGINE_BASE_URL="http://127.0.0.1:${MEMORY_ENGINE_PORT}/api/memory-engine/v1"
  export MEMORY_ENGINE_INTERNAL_BASE_URL="https://127.0.0.1:${MEMORY_ENGINE_INTERNAL_MTLS_PORT}/api/memory-engine/v1"
  export CONFIGURATION_CENTER_MEMORY_ENGINE_BASE_URL="$MEMORY_ENGINE_INTERNAL_BASE_URL"
  export PLUGIN_MANAGEMENT_SERVICE_USER_SERVICE_BASE_URL="${PLUGIN_MANAGEMENT_SERVICE_USER_SERVICE_BASE_URL:-http://127.0.0.1:${USER_SERVICE_PORT}}"
  export PLUGIN_MANAGEMENT_SERVICE_SUPER_ADMIN_USERNAME="$CHATOS_ADMIN_USERNAME"
  export PLUGIN_MANAGEMENT_SERVICE_SUPER_ADMIN_PASSWORD="$CHATOS_ADMIN_PASSWORD"
  export PLUGIN_MANAGEMENT_SERVICE_SEED_SYSTEM_RESOURCES="${PLUGIN_MANAGEMENT_SERVICE_SEED_SYSTEM_RESOURCES:-true}"
  export LOCAL_CONNECTOR_USER_SERVICE_BASE_URL="${LOCAL_CONNECTOR_USER_SERVICE_BASE_URL:-http://127.0.0.1:${USER_SERVICE_PORT}}"
  export LOCAL_CONNECTOR_PUBLIC_BASE_URL="${LOCAL_CONNECTOR_PUBLIC_BASE_URL:-http://127.0.0.1:${LOCAL_CONNECTOR_SERVICE_PORT}}"
  export USER_SERVICE_HARNESS_BASE_URL="${CHATOS_LOCAL_DEV_HARNESS_BASE_URL:-http://127.0.0.1:3000}"
  export CONFIG_CENTER_PLUGIN_MANAGEMENT_BASE_URL="${CONFIG_CENTER_PLUGIN_MANAGEMENT_BASE_URL:-$PLUGIN_MANAGEMENT_SERVICE_URL/api}"
  export LOCAL_CONNECTOR_VALKEY_KEY_PREFIX="${LOCAL_CONNECTOR_VALKEY_KEY_PREFIX:-chatos:local-connector}"
  export LOCAL_CONNECTOR_VALKEY_URL="${LOCAL_CONNECTOR_VALKEY_URL:-redis://:${VALKEY_PASSWORD:-change_me_valkey_password}@127.0.0.1:${VALKEY_PORT:-6379}/0}"
  export PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_SERVICE_INTERNAL_API_SECRET="${PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_SERVICE_INTERNAL_API_SECRET:-change_me_plugin_management_local_connector_secret}"
  export LOCAL_CONNECTOR_MEMORY_ASSERTION_ISSUER="${LOCAL_CONNECTOR_MEMORY_ASSERTION_ISSUER:-local-connector-service}"
  export LOCAL_CONNECTOR_MEMORY_ASSERTION_KEY_ID="${LOCAL_CONNECTOR_MEMORY_ASSERTION_KEY_ID:-local-connector-2026-11}"
  export LOCAL_CONNECTOR_MEMORY_ASSERTION_SECRET="${LOCAL_CONNECTOR_MEMORY_ASSERTION_SECRET:-change_me_local_connector_memory_assertion_secret}"
  export LOCAL_CONNECTOR_MEMORY_IDENTITY_REVISION="${LOCAL_CONNECTOR_MEMORY_IDENTITY_REVISION:-runtime-identity-v1}"
  export PLUGIN_MANAGEMENT_CORS_ORIGINS="${PLUGIN_MANAGEMENT_CORS_ORIGINS:-http://127.0.0.1:39261,http://localhost:39261}"
  export USER_SERVICE_JWT_ISSUER="${USER_SERVICE_JWT_ISSUER:-user_service}"
  export USER_SERVICE_USER_AUDIENCE="${USER_SERVICE_USER_AUDIENCE:-user_service}"
  export USER_SERVICE_SUPER_ADMIN_DISPLAY_NAME="${USER_SERVICE_SUPER_ADMIN_DISPLAY_NAME:-$CHATOS_ADMIN_DISPLAY_NAME}"
  export USER_SERVICE_SUPER_ADMIN_PASSWORD="${USER_SERVICE_SUPER_ADMIN_PASSWORD:-$CHATOS_ADMIN_PASSWORD}"
  export USER_SERVICE_SUPER_ADMIN_USERNAME="${USER_SERVICE_SUPER_ADMIN_USERNAME:-$CHATOS_ADMIN_USERNAME}"
  export USER_SERVICE_HARNESS_PROJECT_PAT_PREFIX="${USER_SERVICE_HARNESS_PROJECT_PAT_PREFIX:-chatos-project-import}"
  export USER_SERVICE_HARNESS_SPACE_PREFIX="${USER_SERVICE_HARNESS_SPACE_PREFIX:-u-}"
  export USER_SERVICE_HARNESS_SYNTHETIC_EMAIL_DOMAIN="${USER_SERVICE_HARNESS_SYNTHETIC_EMAIL_DOMAIN:-chatos.local}"
  export USER_SERVICE_PREVIOUS_SECRET_KEYS="${USER_SERVICE_PREVIOUS_SECRET_KEYS:-$USER_SERVICE_JWT_SECRET}"
  export USER_SERVICE_SECRET_KEY="${USER_SERVICE_SECRET_KEY:-chatos_local_dev_user_service_encryption_key}"
  export USER_SERVICE_EMAIL_FROM_NAME="${USER_SERVICE_EMAIL_FROM_NAME:-Chat OS}"
  export USER_SERVICE_SMTP_PORT="${USER_SERVICE_SMTP_PORT:-587}"
  export USER_SERVICE_WECHAT_MINI_PROGRAM_API_BASE_URL="${USER_SERVICE_WECHAT_MINI_PROGRAM_API_BASE_URL:-https://api.weixin.qq.com}"
  # Debug builds expose a password-authenticated Companion simulator route.
  # Release binaries do not register that route, even if this value is copied.
  export USER_SERVICE_WECHAT_MINI_PROGRAM_DEVELOPMENT_LOGIN_ENABLED="${CHATOS_LOCAL_DEV_WECHAT_MINI_PROGRAM_DEVELOPMENT_LOGIN_ENABLED:-true}"
}

config_center_caller_signing_secret() {
  case "$1" in
    local-connector-service) printf '%s' "$CONFIG_CENTER_LOCAL_CONNECTOR_SERVICE_CALLER_SIGNING_SECRET" ;;
    memory-engine) printf '%s' "$CONFIG_CENTER_MEMORY_ENGINE_CALLER_SIGNING_SECRET" ;;
    official-website) printf '%s' "$CONFIG_CENTER_OFFICIAL_WEBSITE_CALLER_SIGNING_SECRET" ;;
    plugin-management-service) printf '%s' "$CONFIG_CENTER_PLUGIN_MANAGEMENT_SERVICE_CALLER_SIGNING_SECRET" ;;
    user-service) printf '%s' "$CONFIG_CENTER_USER_SERVICE_CALLER_SIGNING_SECRET" ;;
    *) return 1 ;;
  esac
}

config_center_client_identity_path() {
  local caller="$1"
  case "$caller" in
    local-connector-service|memory-engine|official-website|plugin-management-service|user-service)
      printf '%s/%s.identity.pem' "$CONFIG_CENTER_MTLS_DIR" "$caller"
      ;;
    *) return 1 ;;
  esac
}

memory_engine_client_identity_path() {
  local caller="$1"
  case "$caller" in
    configuration-center|user-service)
      printf '%s/%s.identity.pem' "$MEMORY_ENGINE_MTLS_DIR" "$caller"
      ;;
    *) return 1 ;;
  esac
}

user_service_client_identity_path() {
  local caller="$1"
  case "$caller" in
    memory-engine)
      printf '%s/%s.identity.pem' "$USER_SERVICE_MTLS_DIR" "$caller"
      ;;
    *) return 1 ;;
  esac
}

plugin_management_client_identity_path() {
  local caller="$1"
  case "$caller" in
    local-connector-service|memory-engine)
      printf '%s/%s.identity.pem' "$PLUGIN_MANAGEMENT_MTLS_DIR" "$caller"
      ;;
    *) return 1 ;;
  esac
}

ensure_dirs() {
  mkdir -p \
    "$LOG_DIR" \
    "$PID_DIR" \
    "$STATE_DIR/local-connector"
}

prepare_local_dev_apisix_config() {
  local item name unused port
  local -a targets=()
  for item in "${BACKEND_SERVICES[@]}"; do
    IFS='|' read -r name unused unused unused port unused <<< "$item"
    targets+=("$name=$port")
  done
  for item in "${FRONTEND_SERVICES[@]}"; do
    IFS='|' read -r name unused port <<< "$item"
    targets+=("$name=$port")
  done
  export CHATOS_LOCAL_DEV_PROMETHEUS_CONFIG_PATH="${CHATOS_LOCAL_DEV_PROMETHEUS_CONFIG_PATH:-$STATE_DIR/prometheus.yml}"
  local revision
  revision="$(python3 "$ROOT_DIR/scripts/render-service-routes.py" \
    --local-host "$CHATOS_LOCAL_DEV_HOST_ADDRESS" \
    --gateway "$CHATOS_LOCAL_DEV_APISIX_CONFIG_PATH" \
    --metrics "$CHATOS_LOCAL_DEV_PROMETHEUS_CONFIG_PATH" "${targets[@]}")" || return 1
  export CHATOS_LOCAL_DEV_ROUTES_REVISION="$revision"
}

infra_service_host_port() {
  case "$1" in
    consul)
      printf '%s\n' "${CONSUL_HTTP_PORT:-8500}"
      ;;
    postgres)
      printf '%s\n' "${POSTGRES_PORT:-5433}"
      ;;
    minio)
      printf '%s\n' "${MINIO_API_PORT:-39000}"
      ;;
    valkey)
      printf '%s\n' "${VALKEY_PORT:-6379}"
      ;;
    harness)
      printf '%s\n' "${HARNESS_PORT:-3000}"
      ;;
    apisix-gateway)
      printf '%s\n' "${APISIX_GATEWAY_PORT:-9080}"
      ;;
    prometheus)
      printf '%s\n' "${PROMETHEUS_PORT:-9090}"
      ;;
    alertmanager)
      printf '%s\n' "${ALERTMANAGER_PORT:-9093}"
      ;;
    grafana)
      printf '%s\n' "${GRAFANA_PORT:-3001}"
      ;;
    *)
      return 1
      ;;
  esac
}

start_infra() {
  need_cmd docker
  local network_name="${CHATOS_DOCKER_NETWORK:-chatos-cloud}"
  if ! docker network inspect "$network_name" >/dev/null 2>&1; then
    echo "[INFO] creating shared Docker network: $network_name"
    docker network create "$network_name" >/dev/null
  fi
  echo "[INFO] reconciling local-dev infrastructure containers: ${INFRA_SERVICES[*]}"
  # Harness depends on the completed postgres-provision service.
  compose up -d "${INFRA_SERVICES[@]}"
}

stop_docker_app_services() {
  need_cmd docker
  echo "[INFO] stopping Docker app containers that conflict with local ports"
  compose stop "${DOCKER_APP_SERVICES[@]}" >/dev/null 2>&1 || true
  docker rm -f \
    "${COMPOSE_PROJECT_NAME}-db-connection-hub-backend-1" \
    "${COMPOSE_PROJECT_NAME}-db-connection-hub-frontend-1" \
    >/dev/null 2>&1 || true
}

deregister_local_dev_services() {
  local consul_addr="${CHATOS_CONSUL_HTTP_ADDR:-http://127.0.0.1:8500}"
  local services_file ids_file id attempt
  if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    return 0
  fi
  services_file="$(mktemp)"
  ids_file="$(mktemp)"
  for attempt in 1 2 3 4 5; do
    if ! curl -fsS "${consul_addr%/}/v1/agent/services" >"$services_file" 2>/dev/null; then
      rm -f "$services_file" "$ids_file"
      return 0
    fi
    python3 - "$services_file" >"$ids_file" <<'PY'
import json
import sys

managed = {
    "configuration-center",
    "user-service",
    "memory-engine",
    "plugin-management-service",
    "local-connector-service",
    "harness",
}

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    services = json.load(fh)

for service_id, item in services.items():
    if item.get("Service") in managed:
        print(service_id)
PY
    if [[ ! -s "$ids_file" ]]; then
      break
    fi
    while IFS= read -r id; do
      if [[ -n "$id" ]]; then
        curl -fsS -X PUT "${consul_addr%/}/v1/agent/service/deregister/$id" >/dev/null 2>&1 || true
      fi
    done <"$ids_file"
    sleep 0.2
  done
  rm -f "$services_file" "$ids_file"
}

register_local_dev_harness_service() {
  local consul_addr="${CHATOS_CONSUL_HTTP_ADDR:-http://127.0.0.1:8500}"
  local harness_port="${HARNESS_PORT:-3000}"
  local body_file
  if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    return 0
  fi
  body_file="$(mktemp)"
  python3 - "$body_file" "$harness_port" <<'PY'
import json
import sys

harness_port = int(sys.argv[2])

body = {
    "ID": "harness-docker",
    "Name": "harness",
    "Address": "127.0.0.1",
    "Port": harness_port,
    "Tags": ["local"],
    "Check": {
        "HTTP": "http://harness:3000/api/v1/system/health",
        "Interval": "10s",
        "Timeout": "3s",
        "DeregisterCriticalServiceAfter": "1m",
    },
}

with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(body, fh)
PY
  curl -fsS -X PUT \
    -H "Content-Type: application/json" \
    --data-binary "@$body_file" \
    "${consul_addr%/}/v1/agent/service/register" >/dev/null 2>&1 || true
  rm -f "$body_file"
}
