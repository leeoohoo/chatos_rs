#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEPLOY_SERVER="${CHATOS_DEPLOY_SERVER:-root@8.155.171.124}"
DEPLOY_BRANCH="${CHATOS_DEPLOY_BRANCH:-3.0.9.25}"
REMOTE_SOURCE_REPO="${CHATOS_DEPLOY_SOURCE_REPO:-/opt/chatos_rs}"
REMOTE_DEPLOY_ROOT="${CHATOS_DEPLOY_ROOT:-/opt/chatos-deploy}"
DEPLOY_SERVICES_CSV="${CHATOS_DEPLOY_SERVICES:-}"
DEPLOY_WECHAT_DEVELOPMENT_LOGIN_ENABLED="${CHATOS_DEPLOY_WECHAT_DEVELOPMENT_LOGIN_ENABLED:-}"

source "$SCRIPT_DIR/deploy-production-preflight.sh"
validate_deploy_preflight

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

current_branch="$(git branch --show-current)"
if [[ "$current_branch" != "$DEPLOY_BRANCH" ]]; then
  echo "[ERROR] production deploy must run from branch $DEPLOY_BRANCH; current branch is $current_branch" >&2
  exit 1
fi

dirty_status="$(git status --porcelain --untracked-files=no)"
blocked_dirty_status=""
ignored_dirty_count=0
while IFS= read -r dirty_line; do
  [[ -n "$dirty_line" ]] || continue
  dirty_path="${dirty_line:3}"
  case "$dirty_path" in
    clients/macos/*|clients/windows-react/*|plugins/web-design-studio/*)
      ignored_dirty_count=$((ignored_dirty_count + 1))
      ;;
    *)
      blocked_dirty_status+="$dirty_line"$'\n'
      ;;
  esac
done <<< "$dirty_status"

if [[ -n "$blocked_dirty_status" ]]; then
  echo "[ERROR] tracked files are not clean; commit and push the release first" >&2
  printf '%s' "$blocked_dirty_status" >&2
  exit 1
fi
if (( ignored_dirty_count > 0 )); then
  echo "[WARN] ignoring $ignored_dirty_count tracked client/Web Design development changes; cloud deployment uses the pushed commit only" >&2
fi

echo "[INFO] checking origin/$DEPLOY_BRANCH"
fetch_release_branch_with_retries "$ROOT_DIR" "$DEPLOY_BRANCH"
release_commit="$(git rev-parse HEAD)"
origin_commit="$(git rev-parse "origin/$DEPLOY_BRANCH")"
if [[ "$release_commit" != "$origin_commit" ]]; then
  echo "[ERROR] HEAD is not the pushed origin/$DEPLOY_BRANCH commit" >&2
  echo "        HEAD:   $release_commit" >&2
  echo "        origin: $origin_commit" >&2
  exit 1
fi

if [[ "$DEPLOY_SERVICES_CSV" == "gateway-config" ]]; then
  echo "[INFO] gateway-only deployment skips unrelated Rust service builds"
else
  echo "[INFO] checking every production Rust service before remote deployment"
  bash scripts/verify-repository.sh rust-build
fi

release_tag="$(date +%Y%m%d-%H%M%S)-${release_commit:0:8}"
remote_deploy_services_arg="${DEPLOY_SERVICES_CSV:-__CHATOS_ALL_SERVICES__}"
echo "[INFO] starting background deployment of $release_commit as $release_tag on $DEPLOY_SERVER"

# Assemble and validate the complete program before opening an SSH connection.
remote_script="$(cat "$SCRIPT_DIR/deploy-production-operations.sh" "$SCRIPT_DIR/deploy-production-release.sh" "$SCRIPT_DIR/deploy-production-launch.sh")"
bash -n <<< "$remote_script"
if ! ssh -o BatchMode=yes "$DEPLOY_SERVER" bash -s -- \
  "$release_commit" \
  "$release_tag" \
  "$DEPLOY_BRANCH" \
  "$REMOTE_SOURCE_REPO" \
  "$REMOTE_DEPLOY_ROOT" \
  "$remote_deploy_services_arg" \
  "$DEPLOY_WECHAT_DEVELOPMENT_LOGIN_ENABLED" <<< "$remote_script"
then
  echo "[ERROR] failed to start remote background deployment: $release_tag" >&2
  echo "[INFO] inspect the server state with: ./scripts/deploy-online.sh status" >&2
  exit 1
fi

echo "[OK] deployment is running in the server background: $release_tag"
echo "[INFO] follow progress with: ./scripts/deploy-online.sh logs"
echo "[INFO] inspect status with: ./scripts/deploy-online.sh status"
