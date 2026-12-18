#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

# Called inside the background shell so rollback and probes share the release context.
define_release_operations() {
ensure_admin_certificate() {
  local certificate=/etc/letsencrypt/live/jgoool.com/fullchain.pem
  local expected_domains=(
    jgoool.com
    www.jgoool.com
    app.jgoool.com
    gateway.jgoool.com
    admin.jgoool.com
    config.jgoool.com
    user.jgoool.com
    memory.jgoool.com
    plugin.jgoool.com
    official.jgoool.com
    connector.jgoool.com
    local-connector.jgoool.com
    harness.jgoool.com
    ci.jgoool.com
  )
  local expected_sans current_sans
  expected_sans="$(printf 'DNS:%s\n' "${expected_domains[@]}" | sort)"
  current_sans="$(
    openssl x509 -in "$certificate" -noout -ext subjectAltName \
      | grep -oE 'DNS:[^,[:space:]]+' \
      | sort
  )"
  if [[ "$current_sans" == "$expected_sans" ]]; then
    return 0
  fi

  echo "[INFO] refreshing the public certificate domain set"
  local certbot_domains=()
  local domain
  for domain in "${expected_domains[@]}"; do
    certbot_domains+=( -d "$domain" )
  done
  certbot certonly \
    --non-interactive \
    --agree-tos \
    --webroot \
    --webroot-path /var/www/letsencrypt \
    --cert-name jgoool.com \
    --force-renewal \
    "${certbot_domains[@]}"

  current_sans="$(
    openssl x509 -in "$certificate" -noout -ext subjectAltName \
      | grep -oE 'DNS:[^,[:space:]]+' \
      | sort
  )"
  [[ "$current_sans" == "$expected_sans" ]]
}

start_release_with_retries() {
  local target_release="$1"
  local attempt
  ensure_release_postgres_running "$target_release"
  for attempt in 1 2 3; do
    if (
      cd "$target_release"
      ./docker/deploy.sh fast
    ); then
      return 0
    fi
    echo "[WARN] release startup attempt $attempt failed: $target_release" >&2
    if (( attempt < 3 )); then
      sleep 10
    fi
  done
  return 1
}

ensure_release_postgres_running() {
  local target_release="$1"
  local deadline container_id health
  if ! (
    cd "$target_release"
    docker compose \
      -f docker/compose.yml \
      -f docker/compose.platform.yml \
      --env-file docker/bootstrap.conf \
      config --services
  ) | grep -Fxq postgres; then
    return 0
  fi
  (
    cd "$target_release"
    docker compose \
      -f docker/compose.yml \
      -f docker/compose.platform.yml \
      --env-file docker/bootstrap.conf \
      up -d --no-build --pull never postgres
  )
  deadline=$((SECONDS + 180))
  while true; do
    container_id="$(
      cd "$target_release"
      docker compose \
        -f docker/compose.yml \
        -f docker/compose.platform.yml \
        --env-file docker/bootstrap.conf \
        ps -q postgres
    )"
    health=""
    if [[ -n "$container_id" ]]; then
      health="$(
        docker inspect \
          --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
          "$container_id"
      )"
    fi
    if [[ "$health" == "healthy" || "$health" == "running" ]]; then
      echo "[OK] PostgreSQL is $health before production import verification"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      echo "[ERROR] PostgreSQL did not become healthy before production import verification: ${health:-missing}" >&2
      return 1
    fi
    sleep 3
  done
}

restart_selected_release_with_retries() {
  local target_release="$1"
  shift
  local attempt
  for attempt in 1 2 3; do
    if (
      cd "$target_release"
      ./docker/deploy.sh restart-fast "$@"
    ); then
      return 0
    fi
    echo "[WARN] selected service restart attempt $attempt failed: $target_release" >&2
    if (( attempt < 3 )); then
      sleep 10
    fi
  done
  return 1
}

prepare_stopped_memory_worker() {
  local target_release="$1"
  docker stop chatos-rs-memory-engine-worker-1 >/dev/null 2>&1 || true
  (
    cd "$target_release"
    docker compose \
      -f docker/compose.yml \
      -f docker/compose.platform.yml \
      --env-file docker/bootstrap.conf \
      up --no-start --no-build --pull never --no-deps --force-recreate memory-engine-worker
  )
  if [[ "$(docker inspect -f '{{.State.Status}}' chatos-rs-memory-engine-worker-1)" != "created" ]]; then
    echo "[ERROR] Memory Engine worker was not left stopped after release preparation" >&2
    return 1
  fi
  echo "[OK] Memory Engine worker is prepared on the new image and remains stopped"
}

restore_memory_worker_runtime_state() {
  if (( prepare_memory_worker_stopped == 0 || memory_worker_was_running == 0 )); then
    return 0
  fi

  echo "[INFO] restoring the pre-deployment Memory Engine worker runtime state"
  write_deploy_status running worker "Starting and verifying the Memory Engine worker"
  docker start chatos-rs-memory-engine-worker-1 >/dev/null
  # A successful docker start only proves that the process was spawned. Give the
  # entrypoint time to fail closed before declaring the deployment complete.
  sleep 3
  if [[ "$(docker inspect -f '{{.State.Running}}' chatos-rs-memory-engine-worker-1)" != "true" ]]; then
    echo "[ERROR] Memory Engine worker did not remain running after release cutover" >&2
    docker logs --tail 100 chatos-rs-memory-engine-worker-1 >&2 || true
    return 1
  fi
  echo "[OK] Memory Engine worker is running on the new release image"
}

wait_for_http_probe() {
  local label="$1"
  local acceptance="$2"
  shift 2
  local attempt status
  for ((attempt = 1; attempt <= 12; attempt++)); do
    status="$(
      curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
        --max-time 30 "$@" || true
    )"
    case "$acceptance:$status" in
      success:2??|success:3??)
        echo "[OK] deployment probe $label returned HTTP $status"
        return 0
        ;;
      unauthorized:401)
        echo "[OK] deployment probe $label returned expected HTTP $status"
        return 0
        ;;
      route:???)
        case "$status" in
          000|502|503|504) ;;
          *)
            echo "[OK] deployment probe $label returned HTTP $status"
            return 0
            ;;
        esac
        ;;
    esac
    if (( attempt < 12 )); then
      echo "[WARN] deployment probe $label returned HTTP ${status:-000}; retrying ($attempt/12)" >&2
      sleep 5
    fi
  done
  echo "[ERROR] deployment probe $label remained unavailable: HTTP ${status:-000}" >&2
  return 1
}

rollback() {
  local exit_code=$?
  trap - EXIT
  if (( exit_code == 0 )); then
    return
  fi

  echo "[ERROR] deployment failed; restoring the previous release" >&2
  write_deploy_status failed rollback "Deployment failed; restoring the previous release"
  if (( switched == 1 )) && [[ -n "$previous_release" && -d "$previous_release" ]]; then
    ln -sfn "$previous_release" "$deploy_root/current.rollback"
    mv -Tf "$deploy_root/current.rollback" "$current_link"
    if [[ ${#selected_runtime_services[@]} -gt 0 ]]; then
      restart_selected_release_with_retries "$previous_release" "${selected_runtime_services[@]}" || true
      if (( deploy_gateway_config == 0 && ${#deploy_services[@]} > 0 )); then
        restart_selected_release_with_retries "$previous_release" apisix-gateway || true
      fi
    else
      start_release_with_retries "$previous_release" || true
    fi
    if (( prepare_memory_worker_stopped == 1 )); then
      prepare_stopped_memory_worker "$previous_release" || true
      if (( memory_worker_was_running == 1 )); then
        docker start chatos-rs-memory-engine-worker-1 >/dev/null || true
      fi
    fi
  fi
  if [[ -n "$nginx_backup" && -f "$nginx_backup" ]]; then
    install -m 0644 "$nginx_backup" "$nginx_target"
    nginx -t >/dev/null 2>&1 && systemctl reload nginx || true
  fi
  clear_deploy_pid
  exit "$exit_code"
}
cancel_deployment() {
  echo "[WARN] deployment was superseded by a newer deployment request" >&2
  exit 143
}
}
export -f define_release_operations
