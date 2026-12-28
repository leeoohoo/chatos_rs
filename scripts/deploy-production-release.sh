#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

set -euo pipefail

run_deployment() {
set -euo pipefail
release_commit="$1"
release_tag="$2"
deploy_branch="$3"
source_repo="$4"
deploy_root="$5"
deploy_services_arg="$6"
# OpenSSH reconstructs the remote command through a shell, which drops an empty
# trailing argument. Keep the optional deployment override empty when the caller
# did not provide a seventh positional argument instead of failing under `set -u`.
deploy_wechat_development_login_enabled="${7:-}"
if [[ "$deploy_services_arg" == "__CHATOS_ALL_SERVICES__" ]]; then
  deploy_services_csv=""
else
  deploy_services_csv="$deploy_services_arg"
fi
release_dir="$deploy_root/releases/$release_tag"
current_link="$deploy_root/current"
previous_release=""
nginx_target="/etc/nginx/sites-available/chatos.conf"
nginx_backup=""
switched=0
status_file="$deploy_root/deploy-status"
pid_file="$deploy_root/deploy.pid"
job_pid="${CHATOS_DEPLOY_JOB_PID:-}"
log_file="$deploy_root/deploy-logs/$release_tag.log"

fetch_release_branch_with_retries() {
  local repository="$1"
  local branch="$2"
  local attempt
  for attempt in 1 2 3; do
    if GIT_TERMINAL_PROMPT=0 git \
      -c http.lowSpeedLimit=1024 \
      -c http.lowSpeedTime=20 \
      -C "$repository" fetch --quiet origin "$branch"; then
      return 0
    fi
    echo "[WARN] Git fetch failed or stalled for origin/$branch ($attempt/3)" >&2
    if (( attempt < 3 )); then
      sleep 3
    fi
  done
  echo "[ERROR] unable to fetch origin/$branch after 3 bounded attempts" >&2
  return 1
}

clear_deploy_pid() {
  local recorded_pid=""
  if [[ -f "$pid_file" ]]; then
    read -r recorded_pid < "$pid_file" || true
  fi
  if [[ -n "$job_pid" && "$recorded_pid" == "$job_pid" ]]; then
    rm -f -- "$pid_file"
  fi
}

write_deploy_status() {
  local status="$1"
  local stage="$2"
  local message="$3"
  local temporary_status="$deploy_root/.deploy-status.tmp"
  mkdir -p "$deploy_root"
  {
    printf 'status=%s\n' "$status"
    printf 'stage=%s\n' "$stage"
    printf 'message=%s\n' "$message"
    printf 'release=%s\n' "$release_tag"
    printf 'commit=%s\n' "$release_commit"
    printf 'services=%s\n' "${deploy_services_csv:-all}"
    printf 'pid=%s\n' "${job_pid:-unknown}"
    printf 'log=%s\n' "$log_file"
    printf 'updated_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$temporary_status"
  mv -f "$temporary_status" "$status_file"
}

service_is_selected() {
  local requested="$1"
  local selected
  for selected in "${deploy_services[@]}"; do
    if [[ "$selected" == "$requested" ]]; then
      return 0
    fi
  done
  return 1
}

resolve_service_image() {
  local target_release="$1"
  local service="$2"
  (
    cd "$target_release"
    docker compose \
      -f docker/compose.yml \
      -f docker/compose.platform.yml \
      --env-file docker/bootstrap.conf \
      config --format json
  ) | python3 -c '
import json, sys
service = sys.argv[1]
document = json.load(sys.stdin)
try:
    print(document["services"][service]["image"])
except KeyError as exc:
    raise SystemExit(f"missing image for service {service}: {exc}")
' "$service"
}

resolve_runtime_services_for_images() {
  local target_release="$1"
  shift
  (
    cd "$target_release"
    docker compose \
      -f docker/compose.yml \
      -f docker/compose.platform.yml \
      --env-file docker/bootstrap.conf \
      config --format json
  ) | python3 -c '
import json, sys
selected = set(sys.argv[1:])
document = json.load(sys.stdin)
services = document.get("services", {})
missing = sorted(name for name in selected if name not in services)
if missing:
    raise SystemExit(f"missing selected Compose services: {missing}")
images = {services[name].get("image") for name in selected}
for name, service in services.items():
    if service.get("image") in images and service.get("restart") != "no":
        print(name)
' "$@"
}

deploy_all=0
deploy_gateway_config=0
deploy_services=()
selected_runtime_services=()
if [[ -z "$deploy_services_csv" ]]; then
  deploy_all=1
else
  IFS=',' read -r -a requested_components <<< "$deploy_services_csv"
  for component in "${requested_components[@]}"; do
    if [[ "$component" == "gateway-config" ]]; then
      deploy_gateway_config=1
    else
      deploy_services+=("$component")
    fi
  done
fi

define_release_operations
trap cancel_deployment TERM INT
trap rollback EXIT

write_deploy_status running prepare "Validating server and preparing the release"

for command_name in git docker curl nginx systemctl python3 certbot openssl; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "[ERROR] server is missing command: $command_name" >&2
    exit 1
  fi
done

if [[ ! -d "$source_repo/.git" ]]; then
  echo "[ERROR] server source repository is missing: $source_repo" >&2
  exit 1
fi
if [[ ! -L "$current_link" ]]; then
  echo "[ERROR] current production release link is missing: $current_link" >&2
  exit 1
fi
if [[ -e "$release_dir" ]]; then
  echo "[ERROR] release directory already exists: $release_dir" >&2
  exit 1
fi

previous_release="$(readlink -f "$current_link")"
if [[ ! -f "$previous_release/docker/bootstrap.conf" ]]; then
  echo "[ERROR] active production bootstrap file is missing" >&2
  exit 1
fi
if [[ ! -d "$previous_release/docker/secrets" ]]; then
  echo "[ERROR] active production secret directory is missing" >&2
  exit 1
fi

echo "[INFO] fetching origin/$deploy_branch on the server"
write_deploy_status running fetch "Fetching the requested Git commit"
fetch_release_branch_with_retries "$source_repo" "$deploy_branch"
server_origin_commit="$(git -C "$source_repo" rev-parse "origin/$deploy_branch")"
if [[ "$server_origin_commit" != "$release_commit" ]]; then
  echo "[ERROR] server resolved a different origin/$deploy_branch commit" >&2
  exit 1
fi

mkdir -p "$release_dir"
git -C "$source_repo" archive "$release_commit" | tar -x -C "$release_dir"
printf '%s\n' "$release_commit" > "$release_dir/RELEASE_COMMIT"
bootstrap_source="$previous_release/docker/bootstrap.conf"
# A protected export is opt-in and only eligible for its exact first release.
migration_file="$deploy_root/bootstrap.$release_commit.conf"
if [[ -f "$migration_file" ]] && ! grep -q '^CONFIG_CENTER_MIGRATED_RELEASE_IDS=.' "$bootstrap_source"; then
  if [[ -L "$migration_file" || "$(stat -c '%u:%a' "$migration_file")" != "0:600" ]] \
    || ! grep -Eq '^CONFIG_CENTER_MIGRATED_RELEASE_IDS=[a-zA-Z0-9_-]+$' "$migration_file"; then
    echo "[ERROR] invalid configuration migration file or permissions" >&2
    exit 1
  fi
  if (( deploy_all )) || ! service_is_selected user-service-backend \
    || ! service_is_selected plugin-management-backend || ! service_is_selected local-connector-service-backend \
    || service_is_selected configuration-center-backend; then
    echo "[ERROR] first deploy the three policy consumers together, then Configuration Center" >&2
    exit 1
  fi
  bootstrap_source="$migration_file"
fi
install -m 0600 "$bootstrap_source" "$release_dir/docker/bootstrap.conf"
cp -a "$previous_release/docker/secrets" "$release_dir/docker/secrets"
retired_sandbox_mtls="$release_dir/docker/secrets/sandbox-manager-mtls"
if [[ -e "$retired_sandbox_mtls" ]]; then
  echo "[INFO] removing retired Sandbox Manager mTLS material from the release"
  rm -rf -- "$retired_sandbox_mtls"
fi
retired_task_runner_mtls="$release_dir/docker/secrets/task-runner-mtls"
if [[ -e "$retired_task_runner_mtls" ]]; then
  echo "[INFO] removing retired Task Runner mTLS material from the release"
  rm -rf -- "$retired_task_runner_mtls"
fi
find "$release_dir/docker/secrets" -type f -name task-runner.identity.pem -delete
python3 "$release_dir/scripts/prepare-production-secrets.py" "$release_dir"

ensure_admin_certificate

echo "[INFO] validating copied production secrets and mTLS material"
write_deploy_status running validate "Validating production configuration and mTLS material"
(
  cd "$release_dir"
  ./docker/deploy.sh validate-runtime-material
)

update_image_tag=true
if (( deploy_all == 0 )) && [[ ${#deploy_services[@]} -eq 0 ]]; then
  update_image_tag=false
fi
python3 - \
  "$release_dir/docker/bootstrap.conf" \
  "$release_tag" \
  "$update_image_tag" \
  "$deploy_wechat_development_login_enabled" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
release_tag = sys.argv[2]
update_image_tag = sys.argv[3] == "true"
development_login_enabled = sys.argv[4]
updates = {
    "CHATOS_DOCKER_MODE": "build",
}
if update_image_tag:
    updates["CHATOS_IMAGE_TAG"] = release_tag
if development_login_enabled:
    updates["USER_SERVICE_WECHAT_MINI_PROGRAM_DEVELOPMENT_LOGIN_ENABLED"] = development_login_enabled
lines = path.read_text().splitlines()
current_values = {}
for line in lines:
    key, separator, value = line.partition("=")
    if separator:
        current_values[key] = value
website_public_base_key = "OFFICIAL_WEBSITE_PUBLIC_BASE_URL"
website_public_base = current_values.get(website_public_base_key, "").strip().lower()
if (
    not website_public_base
    or "localhost" in website_public_base
    or "127.0.0.1" in website_public_base
):
    updates[website_public_base_key] = "https://www.jgoool.com"
seen = set()
rendered = []
for line in lines:
    key, separator, _ = line.partition("=")
    if separator and key in updates:
        rendered.append(f"{key}={updates[key]}")
        seen.add(key)
    else:
        rendered.append(line)
for key, value in updates.items():
    if key not in seen:
        rendered.append(f"{key}={value}")
path.write_text("\n".join(rendered) + "\n")
path.chmod(0o600)
PY

echo "[INFO] building release images while the current release stays online"
write_deploy_status running build "Building selected production images"
(
  cd "$release_dir"
  if (( deploy_all == 1 )); then
    ./docker/deploy.sh build
  elif [[ ${#deploy_services[@]} -gt 0 ]]; then
    all_build_services="$(./docker/deploy.sh build-services)"
    while IFS= read -r service; do
      [[ -n "$service" ]] || continue
      if service_is_selected "$service"; then
        continue
      fi
      old_image="$(resolve_service_image "$previous_release" "$service")"
      new_image="$(resolve_service_image "$release_dir" "$service")"
      echo "[INFO] carrying forward image for unchanged service: $service"
      docker image inspect "$old_image" >/dev/null
      docker tag "$old_image" "$new_image"
    done <<< "$all_build_services"
    ./docker/deploy.sh build "${deploy_services[@]}"
  else
    echo "[INFO] no service image build is required for gateway configuration"
  fi
)

if (( deploy_all == 0 )); then
  selected_migration_services=()
  if service_is_selected configuration-center-backend; then
    selected_migration_services+=(configuration-center-migrate)
  fi
  if service_is_selected user-service-backend; then
    selected_migration_services+=(user-service-migrate)
  fi
  if service_is_selected plugin-management-backend; then
    selected_migration_services+=(plugin-management-migrate)
  fi
  if service_is_selected memory-engine-backend; then
    selected_migration_services+=(memory-engine-migrate)
  fi
  if service_is_selected local-connector-service-backend; then
    selected_migration_services+=(local-connector-migrate)
  fi
  if [[ ${#selected_migration_services[@]} -gt 0 ]]; then
    echo "[INFO] applying selected PostgreSQL migrations before release cutover: ${selected_migration_services[*]}"
    write_deploy_status running migrate "Applying selected PostgreSQL migrations"
    for migration_service in "${selected_migration_services[@]}"; do
      (
        cd "$release_dir"
        docker compose \
          -f docker/compose.yml \
          -f docker/compose.platform.yml \
          --env-file docker/bootstrap.conf \
          run --rm --no-deps "$migration_service"
      )
    done
  fi
fi

if [[ ${#deploy_services[@]} -gt 0 ]]; then
  while IFS= read -r service; do
    [[ -n "$service" ]] || continue
    selected_runtime_services+=("$service")
  done < <(resolve_runtime_services_for_images "$release_dir" "${deploy_services[@]}")
  if [[ ${#selected_runtime_services[@]} -eq 0 ]]; then
    echo "[ERROR] selected images do not map to any Compose runtime service" >&2
    exit 1
  fi
  echo "[INFO] runtime services selected for restart: ${selected_runtime_services[*]}"
fi
if (( deploy_gateway_config == 1 )); then
  selected_runtime_services+=("apisix-gateway")
  echo "[INFO] gateway configuration selected for restart"
fi

# Every completed release owns the canonical public ingress configuration.
# This also guarantees that a maintenance-window write block cannot survive a
# later targeted service deployment and leave GET-only health probes green.
nginx_backup="$deploy_root/backups/chatos-nginx-$release_tag.conf"
mkdir -p "$deploy_root/backups"
cp -p "$nginx_target" "$nginx_backup"

ln -sfn "$release_dir" "$deploy_root/current.next"
mv -Tf "$deploy_root/current.next" "$current_link"
switched=1

echo "[INFO] switching containers to the new release"
write_deploy_status running switch "Switching containers to the new release"
if (( deploy_all == 0 )); then
  restart_selected_release_with_retries "$release_dir" "${selected_runtime_services[@]}"
  if (( deploy_gateway_config == 0 && ${#deploy_services[@]} > 0 )); then
    echo "[INFO] refreshing APISIX after selected service containers changed addresses"
    restart_selected_release_with_retries "$release_dir" apisix-gateway
  fi
else
  start_release_with_retries "$release_dir"
fi
install -m 0644 "$release_dir/docker/nginx/jgoool-https.conf" "$nginx_target"
nginx -t
systemctl reload nginx

deadline=$((SECONDS + 300))
write_deploy_status running health "Waiting for service health checks"
while true; do
  health_state="$(
    docker ps \
      --filter label=com.docker.compose.project=chatos-rs \
      --format '{{.Names}} {{.Status}}' \
      | grep -E 'unhealthy|health: starting' || true
  )"
  if [[ -z "$health_state" ]]; then
    break
  fi
  if (( SECONDS >= deadline )); then
    echo "[ERROR] services did not become healthy in time" >&2
    printf '%s\n' "$health_state" >&2
    exit 1
  fi
  sleep 5
done

wait_for_http_probe local-user-service-health success \
  http://127.0.0.1:9080/api/user/health

wait_for_http_probe local-admin-user-service-health success \
  --header "Host: admin.jgoool.com" \
  http://127.0.0.1:9080/api/admin/user-service/health

frontend_hosts=(
  admin.jgoool.com
  config.jgoool.com
  user.jgoool.com
  memory.jgoool.com
  plugin.jgoool.com
  official.jgoool.com
)
for host in "${frontend_hosts[@]}"; do
  wait_for_http_probe "local-frontend-$host" success \
    --header "Host: $host" \
    http://127.0.0.1:9080/
done

wait_for_http_probe local-connector-route route \
  --header 'Host: connector.jgoool.com' \
  http://127.0.0.1:9080/health

for url in \
  https://gateway.jgoool.com/api/user/health \
  https://jgoool.com \
  https://admin.jgoool.com \
  https://user.jgoool.com \
  https://memory.jgoool.com \
  https://plugin.jgoool.com \
  https://official.jgoool.com
do
  wait_for_http_probe "public-$url" success "$url"
done

if (( deploy_all == 1 )) || service_is_selected admin-console-frontend; then
  wait_for_http_probe retired-admin-memory not_found \
    https://admin.jgoool.com/api/admin/memory-engine/health
fi

# Session restore is a POST even when it only reads browser session state. A
# maintenance write guard or other ingress drift must therefore fail the
# release instead of being hidden by GET-only frontend and health probes.
wait_for_http_probe public-admin-session-write-route route \
  --request POST \
  --header 'Origin: https://admin.jgoool.com' \
  --header 'Sec-Fetch-Site: same-origin' \
  --header 'X-Chatos-Admin-Session: 1' \
  https://admin.jgoool.com/api/admin/user-service/auth/admin/session

# The public Local Connector contract is /api/local/*. APISIX rewrites it to
# the backend-only /api/local-connectors/* namespace. A missing public route
# returns 404, while the existing unauthenticated assertion route returns 401.
wait_for_http_probe public-local-runtime-context-assertion-route unauthorized \
  --request POST \
  --header 'Content-Type: application/json' \
  --data '{}' \
  https://gateway.jgoool.com/api/local/runtime-context-assertions

if (( deploy_all == 1 )) || service_is_selected memory-engine-backend; then
  wait_for_http_probe public-memory-device-sync unauthorized \
    --header 'Content-Type: application/json' --data '{}' \
    https://gateway.jgoool.com/api/memory/device-sync
  retire_memory_workers
  bash "$release_dir/scripts/check-memory-deploy.sh" https://gateway.jgoool.com
fi

echo "[OK] production release is healthy: $release_tag"
if [[ ${#deploy_services[@]} -gt 0 ]]; then
  echo "[OK] updated services: ${deploy_services[*]}"
fi
echo "[OK] active release: $(readlink -f "$current_link")"
write_deploy_status complete healthy "Production release is healthy"
clear_deploy_pid
trap - EXIT
}
