#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE_DIR="${CHATOS_LOCAL_DEV_STATE_DIR:-$ROOT_DIR/.chatos-local-dev}"
LOG_DIR="$STATE_DIR/logs"
PID_DIR="$STATE_DIR/pids"
ENV_FILE="${CHATOS_LOCAL_DEV_BOOTSTRAP_FILE:-$ROOT_DIR/docker/bootstrap.conf}"
ACTION="${1:-up}"
PLATFORM_COMPOSE_FILE="$ROOT_DIR/docker/compose.platform.yml"
LOCAL_DEV_COMPOSE_FILE="$ROOT_DIR/docker/compose.local-dev.yml"
COMPOSE_FILES=("$ROOT_DIR/docker/compose.yml")
if [[ -n "${CHATOS_LOCAL_DEV_EXTRA_COMPOSE_FILES:-}" ]]; then
  IFS=':' read -r -a extra_compose_files <<< "${CHATOS_LOCAL_DEV_EXTRA_COMPOSE_FILES}"
  COMPOSE_FILES+=("${extra_compose_files[@]}")
elif [[ -n "${CHATOS_DOCKER_EXTRA_COMPOSE_FILES:-}" ]]; then
  IFS=':' read -r -a extra_compose_files <<< "${CHATOS_DOCKER_EXTRA_COMPOSE_FILES}"
  COMPOSE_FILES+=("${extra_compose_files[@]}")
elif [[ -f "$PLATFORM_COMPOSE_FILE" ]]; then
  COMPOSE_FILES+=("$PLATFORM_COMPOSE_FILE")
fi
if [[ -f "$LOCAL_DEV_COMPOSE_FILE" ]]; then
  COMPOSE_FILES+=("$LOCAL_DEV_COMPOSE_FILE")
fi
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-chatos-rs}"
export CHATOS_LOCAL_DEV_APISIX_CONFIG_PATH="${CHATOS_LOCAL_DEV_APISIX_CONFIG_PATH:-$STATE_DIR/apisix.yaml}"

INFRA_SERVICES=(consul postgres minio valkey harness apisix-gateway)
# Explicit Compose service targets bypass profile filtering.
case ",${COMPOSE_PROFILES:-}," in
  *,monitoring,*|*,\*,*) INFRA_SERVICES+=(cadvisor prometheus alertmanager tempo grafana) ;;
esac
DOCKER_APP_SERVICES=(
  configuration-center-backend
  user-service-backend
  memory-engine-backend
  plugin-management-backend
  local-connector-service-backend
  official-website-backend
  admin-console-frontend
  official-website-frontend
)

# shellcheck source=local-dev-stack/support.sh
source "$SCRIPT_DIR/local-dev-stack/support.sh"
# shellcheck source=local-dev-stack/environment.sh
source "$SCRIPT_DIR/local-dev-stack/environment.sh"
# shellcheck source=local-dev-stack/services.sh
source "$SCRIPT_DIR/local-dev-stack/services.sh"

case "$ACTION" in
  up|start)
    start_all
    ;;
  restart)
    stop_all
    start_all
    ;;
  down|stop)
    stop_all
    ;;
  status|ps)
    load_local_environment
    status_all
    ;;
  logs)
    shift || true
    logs_for "${1:-}"
    ;;
  render-routes)
    load_local_environment
    prepare_local_dev_apisix_config
    ;;
  postgres-migrate)
    load_local_environment
    "$ROOT_DIR/scripts/postgres-migrate-all.sh"
    ;;
  *)
    echo "Usage: $0 [up|restart|down|status|logs <service-name>|render-routes|postgres-migrate]" >&2
    exit 2
    ;;
esac
