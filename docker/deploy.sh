#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
COMPOSE_FILE="$SCRIPT_DIR/compose.yml"
COMPOSE_PLATFORM_FILE="$SCRIPT_DIR/compose.platform.yml"
COMPOSE_BUILD_FILE="$SCRIPT_DIR/compose.build.yml"
BOOTSTRAP_FILE="$SCRIPT_DIR/bootstrap.conf"
ENV_FILE="${CHATOS_DOCKER_BOOTSTRAP_FILE:-$BOOTSTRAP_FILE}"
EXTRA_COMPOSE_FILES="${CHATOS_DOCKER_EXTRA_COMPOSE_FILES:-${CHATOS_DOCKER_EXTRA_COMPOSE_FILE:-}}"
ACTION="${1:-up}"

LOCAL_BUILD_SERVICES=(
  configuration-center-backend
  user-service-backend
  memory-engine-backend
  plugin-management-backend
  local-connector-service-backend
  official-website-backend
  admin-console-frontend
  official-website-frontend
)

compose_with_files() {
  local args=()
  local extra_file
  local -a extra_files=()
  local configured_extra_files="$EXTRA_COMPOSE_FILES"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --)
        shift
        break
        ;;
      *)
        args+=(-f "$1")
        shift
        ;;
    esac
  done
  if [[ -z "$configured_extra_files" ]]; then
    configured_extra_files="$(env_value CHATOS_DOCKER_EXTRA_COMPOSE_FILES "")"
  fi
  if [[ -z "$configured_extra_files" ]]; then
    configured_extra_files="$(env_value CHATOS_DOCKER_EXTRA_COMPOSE_FILE "")"
  fi
  if [[ -n "$configured_extra_files" ]]; then
    IFS=':' read -r -a extra_files <<< "$configured_extra_files"
    for extra_file in "${extra_files[@]}"; do
      if [[ -n "$extra_file" ]]; then
        args+=(-f "$extra_file")
      fi
    done
  fi
  if [[ -f "$ENV_FILE" ]]; then
    args+=(--env-file "$ENV_FILE")
  fi
  docker compose "${args[@]}" "$@"
}

compose() {
  compose_with_files "$COMPOSE_FILE" "$COMPOSE_PLATFORM_FILE" -- "$@"
}

prepare_service_routes() {
  local paths entry
  paths="$(compose config --format json | python3 "$ROOT_DIR/scripts/render-service-routes.py" \
    --output-dir "${CHATOS_ROUTES_DIR:-$ROOT_DIR/.chatos/routes}")" || return 1
  while IFS= read -r entry; do
    case "$entry" in
      CHATOS_APISIX_CONFIG_PATH=*|CHATOS_PROMETHEUS_CONFIG_PATH=*) export "$entry" ;;
      *) return 1 ;;
    esac
  done <<< "$paths"
}

compose_build() {
  compose_with_files "$COMPOSE_FILE" "$COMPOSE_PLATFORM_FILE" "$COMPOSE_BUILD_FILE" -- "$@"
}

compose_build_limited() {
  local build_parallel_limit="${CHATOS_DOCKER_BUILD_PARALLEL_LIMIT:-1}"
  (
    export COMPOSE_PARALLEL_LIMIT="$build_parallel_limit"
    compose_build "$@"
  )
}

print_build_services() {
  printf '%s\n' "${LOCAL_BUILD_SERVICES[@]}"
}

need_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "[ERROR] missing command: $cmd" >&2
    exit 1
  fi
}

ensure_docker_ready() {
  need_cmd docker
  if ! docker info >/dev/null 2>&1; then
    echo "[ERROR] Docker is not running or this user cannot access it." >&2
    exit 1
  fi
}

ensure_cloud_network() {
  local network_name
  network_name="$(env_value CHATOS_DOCKER_NETWORK chatos-cloud)"
  if docker network inspect "$network_name" >/dev/null 2>&1; then
    return 0
  fi
  echo "[INFO] creating shared Docker network: $network_name"
  docker network create "$network_name" >/dev/null
}

env_value() {
  local key="$1" default_value="$2" entry
  if [[ -n "${!key+x}" ]]; then
    printf '%s' "${!key:-$default_value}"
    return
  fi
  while IFS= read -r entry; do
    if [[ "${entry%%=*}" == "$key" && -n "${entry#*=}" ]]; then
      printf '%s' "${entry#*=}"
      return
    fi
  done <<< "$bootstrap_entries"
  printf '%s' "$default_value"
}

env_flag_enabled() {
  local key="$1"
  local default_value="$2"
  case "$(env_value "$key" "$default_value")" in
    1|true|TRUE|True|yes|YES|Yes|on|ON|On)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

is_production_environment() {
  local environment
  environment="$(env_value CHATOS_ENV "$(env_value NODE_ENV local)")"
  case "$environment" in
    production|prod|PRODUCTION|PROD|Production|Prod)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

budget_number() {
  local value
  value="$(env_value "$1" "$2")"
  if [[ ! "$value" =~ ^(0|[1-9][0-9]{0,6})$ ]]; then
    echo "[ERROR] invalid PostgreSQL budget parameter: $1" >&2
    return 2
  fi
  printf '%s' "$value"
}

validate_postgres_budget() {
  # The independent Memory sync process uses one default pool.
  local required=10 server reserved prefix minimum maximum replicas
  server="$(budget_number POSTGRES_SERVER_MAX_CONNECTIONS 200)"
  reserved="$(budget_number POSTGRES_RESERVED_CONNECTIONS 40)"
  for prefix in CONFIG_CENTER USER_SERVICE PLUGIN_MANAGEMENT LOCAL_CONNECTOR; do
    minimum="$(budget_number "${prefix}_POSTGRES_POOL_MIN_CONNECTIONS" 1)"
    maximum="$(budget_number "${prefix}_POSTGRES_POOL_MAX_CONNECTIONS" 10)"
    replicas="$(budget_number "${prefix}_POSTGRES_PROCESS_REPLICAS" 1)"
    if (( minimum > maximum || maximum == 0 || replicas == 0 )); then
      echo "[ERROR] invalid PostgreSQL pool or replica count for $prefix" >&2
      return 2
    fi
    required=$((required + maximum * replicas))
  done
  required=$((required + reserved))
  if (( required > server )); then
    echo "[ERROR] PostgreSQL needs $required connections including reserved capacity, limit is $server" >&2
    return 2
  fi
}

validate_production_secrets() {
  local failures=0
  if ! is_production_environment; then
    if (( failures > 0 )); then
      exit 2
    fi
    return 0
  fi

  local postgres_image postgres_server_max_connections
  postgres_image="$(env_value POSTGRES_IMAGE "")"
  if [[ ! "$postgres_image" =~ ^postgres:18\.6-bookworm@sha256:[0-9a-f]{64}$ ]]; then
    echo "[ERROR] production POSTGRES_IMAGE must pin postgres:18.6-bookworm by sha256 digest" >&2
    failures=1
  fi
  postgres_server_max_connections="$(env_value POSTGRES_SERVER_MAX_CONNECTIONS "")"
  if [[ ! "$postgres_server_max_connections" =~ ^[0-9]+$ ]] \
    || (( postgres_server_max_connections < 150 )); then
    echo "[ERROR] production POSTGRES_SERVER_MAX_CONNECTIONS must be an integer >= 150 for the current cloud-service pool budget" >&2
    failures=1
  fi
  local key value default_value
  while IFS='|' read -r key default_value; do
    value="$(env_value "$key" "$default_value")"
    if [[ -z "$value" || "$value" == "$default_value" || ${#value} -lt 16 ]]; then
      echo "[ERROR] production secret $key is missing, uses the development default, or is shorter than 16 characters" >&2
      failures=1
    fi
  done <<'EOF'
USER_SERVICE_SECRET_KEY|change_me_user_service_encryption_key
USER_SERVICE_JWT_SECRET|change_me_user_service_secret
LOCAL_CONNECTOR_MEMORY_ASSERTION_SECRET|change_me_local_connector_memory_assertion_secret
PLUGIN_MANAGEMENT_LOCAL_CONNECTOR_SERVICE_INTERNAL_API_SECRET|change_me_plugin_management_local_connector_secret
PLUGIN_MANAGEMENT_MEMORY_ENGINE_INTERNAL_API_SECRET|change_me_plugin_management_memory_engine_secret
USER_SERVICE_MEMORY_ENGINE_INTERNAL_API_SECRET|change_me_user_service_memory_engine_secret
POSTGRES_ADMIN_PASSWORD|change_me_postgres_admin_password
POSTGRES_APP_PASSWORD|change_me_postgres_app_password
POSTGRES_MIGRATION_PASSWORD|change_me_postgres_migration_password
HARNESS_ADMIN_PASSWORD|admin123456
VALKEY_PASSWORD|change_me_valkey_password
CONFIG_CENTER_LOCAL_CONNECTOR_SERVICE_CALLER_SIGNING_SECRET|change_me_config_center_local_connector_signing_secret
CONFIG_CENTER_MEMORY_ENGINE_CALLER_SIGNING_SECRET|change_me_config_center_memory_engine_signing_secret
CONFIG_CENTER_OFFICIAL_WEBSITE_CALLER_SIGNING_SECRET|change_me_config_center_official_website_signing_secret
CONFIG_CENTER_PLUGIN_MANAGEMENT_SERVICE_CALLER_SIGNING_SECRET|change_me_config_center_plugin_management_signing_secret
CONFIG_CENTER_USER_SERVICE_CALLER_SIGNING_SECRET|change_me_config_center_user_service_signing_secret
EOF

  if (( failures > 0 )); then
    echo "[ERROR] refusing to start the production stack with insecure credentials" >&2
    exit 2
  fi
}

source "$SCRIPT_DIR/deploy-mtls.sh"
print_urls() {
  local gateway_port consul_port
  consul_port="$(env_value CONSUL_HTTP_PORT 8500)"
  gateway_port="$(env_value APISIX_GATEWAY_PORT 9080)"
  cat <<EOF

[OK] Chat OS Docker stack is running.

Gateway:                  http://localhost:${gateway_port}
Official website:         https://jgoool.com
Unified admin console:    https://admin.jgoool.com
Consul:                   http://localhost:${consul_port}

Logs:    $0 logs
Status:  $0 ps
Stop:    $0 down
EOF
}

build_local_images() {
  local services=("$@")
  if [[ ${#services[@]} -eq 0 ]]; then
    echo "[INFO] building Chat OS cloud service images"
    services=("${LOCAL_BUILD_SERVICES[@]}")
  else
    echo "[INFO] building selected Chat OS service images"
  fi

  local service
  for service in "${services[@]}"; do
    echo "[INFO] building image: $service"
    compose_build_limited build "$service"
  done
}

pull_prebuilt_images() {
  if [[ $# -gt 0 ]]; then
    echo "[INFO] pulling selected prebuilt Chat OS images"
    compose --profile image pull "$@"
  else
    echo "[INFO] pulling prebuilt Chat OS cloud images"
    compose --profile image pull
  fi
}

clean_dangling_images() {
  echo "[INFO] removing dangling Docker images (<none>:<none>)"
  docker image prune -f
}

clean_dangling_images_if_enabled() {
  if ! env_flag_enabled CHATOS_DOCKER_PRUNE_DANGLING_IMAGES true; then
    return 0
  fi
  if [[ -z "$(docker image ls -q --filter dangling=true)" ]]; then
    return 0
  fi
  clean_dangling_images
}

clean_build_cache() {
  local max_used_space
  local reserved_space
  local timeout
  local prune_help
  max_used_space="$(env_value CHATOS_DOCKER_BUILD_CACHE_MAX_USED_SPACE 32gb)"
  reserved_space="$(env_value CHATOS_DOCKER_BUILD_CACHE_RESERVED_SPACE 8gb)"
  timeout="$(env_value CHATOS_DOCKER_BUILD_CACHE_TIMEOUT 180s)"
  prune_help="$(docker builder prune --help 2>&1 || true)"
  if grep -q -- '--max-used-space' <<<"$prune_help"; then
    echo "[INFO] enforcing Docker BuildKit cache limit: max=$max_used_space reserved=$reserved_space"
    docker builder prune --force --all \
      --max-used-space "$max_used_space" \
      --reserved-space "$reserved_space" \
      --timeout "$timeout"
  elif grep -q -- '--keep-storage' <<<"$prune_help"; then
    echo "[INFO] enforcing legacy Docker build cache reserve: $reserved_space"
    docker builder prune --force --all --keep-storage "$reserved_space"
  else
    echo "[WARN] Docker builder cache pruning is unsupported by this Docker CLI; skipping"
  fi
}

clean_build_cache_if_enabled() {
  if ! env_flag_enabled CHATOS_DOCKER_PRUNE_BUILD_CACHE false; then
    return 0
  fi
  clean_build_cache
}

clean_docker_artifacts_if_enabled() {
  clean_dangling_images_if_enabled
  clean_build_cache_if_enabled
}

start_from_prebuilt_images() {
  pull_prebuilt_images "$@"
  echo "[INFO] starting Chat OS cloud services from prebuilt images"
  compose up -d --no-build --remove-orphans "$@"
  clean_docker_artifacts_if_enabled
  print_urls
}

start_from_local_build() {
  build_local_images "$@"
  echo "[INFO] starting Chat OS cloud services from local build"
  compose_build up -d --no-build --remove-orphans "$@"
  clean_docker_artifacts_if_enabled
  print_urls
}

start_without_refresh() {
  echo "[INFO] starting Chat OS cloud services without pulling or building images"
  compose up -d --no-build --pull never --remove-orphans "$@"
  print_urls
}

restart_without_refresh() {
  if [[ $# -gt 0 ]]; then
    echo "[INFO] recreating selected Chat OS services without pulling or building images"
    compose up -d --no-build --pull never --no-deps --force-recreate "$@"
    print_urls
  else
    compose down --remove-orphans
    start_without_refresh
  fi
}

rebuild_services() {
  local services=("$@")
  build_local_images "${services[@]}"
  if [[ ${#services[@]} -eq 0 ]]; then
    echo "[INFO] starting Chat OS cloud services from rebuilt local images"
    compose_build up -d --no-build --remove-orphans
  else
    echo "[INFO] recreating selected Chat OS services from rebuilt local images"
    compose_build up -d --no-build --pull never --no-deps --force-recreate "${services[@]}"
  fi
  clean_docker_artifacts_if_enabled
  print_urls
}

start_default() {
  case "${CHATOS_DOCKER_MODE:-prebuilt}" in
    build|local|dev)
      start_from_local_build "$@"
      ;;
    prebuilt|pull|image|images)
      start_from_prebuilt_images "$@"
      ;;
    *)
      echo "[ERROR] unsupported CHATOS_DOCKER_MODE=${CHATOS_DOCKER_MODE}" >&2
      echo "        expected: prebuilt or build" >&2
      exit 2
      ;;
  esac
}

verify_production_user_import() {
  if ! is_production_environment; then
    return 0
  fi
  CHATOS_BOOTSTRAP_FILE="$ENV_FILE" "$ROOT_DIR/scripts/postgres-verify-user-import.sh"
}

prepare_postgres() {
  case "${CHATOS_DOCKER_MODE:-prebuilt}" in
    build|local|dev)
      build_local_images \
        configuration-center-backend \
        user-service-backend \
        memory-engine-backend \
        plugin-management-backend \
        local-connector-service-backend
      ;;
    prebuilt|pull|image|images)
      pull_prebuilt_images
      ;;
    *)
      echo "[ERROR] unsupported CHATOS_DOCKER_MODE=${CHATOS_DOCKER_MODE}" >&2
      exit 2
      ;;
  esac
  compose up -d postgres
  compose run --rm postgres-provision
  local migration_service
  for migration_service in \
    configuration-center-migrate \
    user-service-migrate \
    plugin-management-migrate \
    local-connector-migrate \
    memory-engine-migrate
  do
    compose run --rm --no-deps "$migration_service"
  done
  compose run --rm --no-deps postgres-finalize
  echo "[OK] PostgreSQL is provisioned, migrated, and runtime privileges are finalized."
}
if [[ "$ACTION" == "build-services" ]]; then
  print_build_services
  exit 0
fi

source "$ROOT_DIR/scripts/compose-env.sh"
bootstrap_entries="$(compose_env_entries "$ENV_FILE")"

if [[ "$ACTION" == "render-routes" ]]; then
  prepare_service_routes
  printf 'CHATOS_APISIX_CONFIG_PATH=%s\nCHATOS_PROMETHEUS_CONFIG_PATH=%s\n' \
    "$CHATOS_APISIX_CONFIG_PATH" "$CHATOS_PROMETHEUS_CONFIG_PATH"
  exit 0
fi

if [[ "$ACTION" == "validate-postgres-budget" ]]; then
  validate_postgres_budget
  exit 0
fi

if [[ "$ACTION" == "validate-runtime-material" ]]; then
  validate_runtime_material
  echo "[OK] Runtime secrets and mTLS material are valid."
  exit 0
fi

ensure_docker_ready
cd "$ROOT_DIR"

case "$ACTION" in
  up|start|restart|fast|quick|up-fast|up-quick|restart-fast|restart-quick|dev|local|build-up|restart-dev|restart-local|rebuild|postgres-prepare|verify-user-import)
    validate_runtime_material
    if [[ "$ACTION" != postgres-prepare && "$ACTION" != verify-user-import ]]; then
      prepare_service_routes
    fi
    ensure_cloud_network
    ;;
esac

case "$ACTION" in
  up|start)
    shift || true
    verify_production_user_import
    start_default "$@"
    ;;
  restart)
    shift || true
    verify_production_user_import
    compose down --remove-orphans
    start_default "$@"
    ;;
  fast|quick|up-fast|up-quick)
    shift || true
    verify_production_user_import
    start_without_refresh "$@"
    ;;
  restart-fast|restart-quick)
    shift || true
    verify_production_user_import
    restart_without_refresh "$@"
    ;;
  dev|local|build-up)
    shift || true
    verify_production_user_import
    start_from_local_build "$@"
    ;;
  restart-dev|restart-local)
    shift || true
    verify_production_user_import
    compose down --remove-orphans
    start_from_local_build "$@"
    ;;
  rebuild)
    shift || true
    verify_production_user_import
    rebuild_services "$@"
    ;;
  postgres-prepare)
    prepare_postgres
    ;;
  verify-user-import)
    verify_production_user_import
    ;;
  build)
    shift || true
    build_local_images "$@"
    clean_docker_artifacts_if_enabled
    ;;
  down|stop)
    compose down --remove-orphans
    ;;
  reset)
    compose down --remove-orphans --volumes
    ;;
  logs)
    shift || true
    compose logs -f "$@"
    ;;
  ps|status)
    compose ps
    ;;
  pull)
    shift || true
    pull_prebuilt_images "$@"
    ;;
  clean-images|prune-images)
    clean_dangling_images
    ;;
  clean-build-cache|prune-build-cache)
    clean_build_cache
    ;;
  services)
    compose_build config --services
    ;;
  build-services)
    print_build_services
    ;;
  *)
    echo "Usage: $0 [up|fast|restart|restart-fast|dev|restart-dev|rebuild|build|postgres-prepare|verify-user-import|down|reset|logs|ps|pull|clean-images|clean-build-cache|services|build-services|render-routes|validate-runtime-material] [service...]" >&2
    echo "  up/restart pull prebuilt images by default." >&2
    echo "  fast/restart-fast reuse existing images and skip pull/build." >&2
    echo "  dev/restart-dev build local images; rebuild builds only the given build-service names." >&2
    echo "  clean-images removes dangling <none>:<none> images." >&2
    echo "  clean-build-cache enforces the configured BuildKit cache size limit." >&2
    echo "  service names can be listed with: $0 services" >&2
    echo "  buildable service names can be listed with: $0 build-services" >&2
    echo "  Runtime secrets and mTLS material can be checked without Docker using: $0 validate-runtime-material" >&2
    echo "  Production cutover: postgres-prepare, migrate users, verify-user-import, then up." >&2
    exit 2
    ;;
esac
