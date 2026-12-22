#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUST_TOOLCHAIN_VERSION="${CHATOS_RUST_TOOLCHAIN:-1.94.0}"
CARGO=(cargo "+${RUST_TOOLCHAIN_VERSION}")

# Xcode 27's SwiftBuild emits a false ownership warning while signing SwiftTerm's
# executable-free Metal resource bundle. Filter only that exact toolchain diagnostic;
# compiler and linker warnings remain visible and still fail where configured.
run_swiftpm() {
  command swift "$@" 2> >(sed '/warning: missing creator for mutated node:.*SwiftTerm_SwiftTerm\.bundle\/Contents\/MacOS/d' >&2)
}

FRONTEND_DIRS=(
  "admin_console"
  "official_website_service/frontend"
)

usage() {
  cat <<'EOF'
Usage: scripts/verify-repository.sh <mode> [frontend-directory]

Modes:
  quality       Run repository code-quality policies.
  rust-build    Check every Rust binary shipped by the production Compose stack.
  rust-fmt      Check formatting in every Rust workspace.
  rust-lint     Run Rust formatting and Clippy for the root, services and Browser.
  rust-test     Run tests for the root, Memory Engine, and User Service workspaces.
  native-platform Build and test the native client and Computer Use plugin for this OS.
  plugins         Test the Browser and Document plugin workspaces.
  frontend DIR  Type-check, test when available, build, and lint when available.
  frontends     Verify all production frontends (dependencies must already be installed).
  fast          Run quality and Rust lint checks.
  full          Run quality, Rust lint/tests, and all frontend checks.
EOF
}

has_npm_script() {
  local directory="$1"
  local script_name="$2"
  node -e '
    const packageJson = require(process.argv[1]);
    process.exit(packageJson.scripts?.[process.argv[2]] ? 0 : 1);
  ' "$ROOT_DIR/$directory/package.json" "$script_name"
}

validate_frontend_directory() {
  local requested="$1"
  local directory
  for directory in "${FRONTEND_DIRS[@]}"; do
    if [[ "$directory" == "$requested" ]]; then
      return 0
    fi
  done
  echo "Unsupported production frontend: $requested" >&2
  return 2
}

run_quality() {
  cd "$ROOT_DIR"
  python3 -m unittest discover -s scripts/tests -p "test_code_quality_*.py"
  python3 scripts/check_source_size_policy.py
  python3 scripts/check_source_size_policy.py --scope owned
  python3 scripts/check_new_code_clones.py --min-lines 25
  python3 scripts/check-agent-tool-plane-boundaries.py
  python3 scripts/check-non-test-unwrap-expect.py
  python3 scripts/check-rust-dependency-drift.py
}

run_rust_build() {
  cd "$ROOT_DIR"
  python3 scripts/check_local_agent_host_dependency_boundary.py
  "${CARGO[@]}" check \
    -p config_center_service_backend \
    -p plugin_management_service_backend \
    -p local_connector_service_backend \
    -p official_website_service_backend
  "${CARGO[@]}" check \
    --manifest-path memory_engine/backend/Cargo.toml \
    --bin memory_engine
  "${CARGO[@]}" check \
    --manifest-path user_service/backend/Cargo.toml \
    --bin user_service_backend
}

run_rust_fmt() {
  cd "$ROOT_DIR"
  local lockfile lockfiles
  lockfiles="$(git ls-files --cached --others --exclude-standard -- '*Cargo.lock')"
  [[ -n "$lockfiles" ]] || { echo "No Rust workspaces found" >&2; return 1; }
  while IFS= read -r lockfile; do
    echo "Checking Rust formatting in $(dirname "$lockfile")"
    "${CARGO[@]}" fmt --manifest-path "$(dirname "$lockfile")/Cargo.toml" --all -- --check
  done <<< "$lockfiles"
}

run_rust_lint() {
  run_rust_fmt
  "${CARGO[@]}" clippy --workspace --all-targets -- -D warnings
  (
    cd memory_engine/backend
    "${CARGO[@]}" clippy --all-targets -- -D warnings
  )
  (
    cd user_service/backend
    "${CARGO[@]}" clippy --all-targets -- -D warnings
  )
  "${CARGO[@]}" clippy --manifest-path plugins/browser/Cargo.toml --workspace --all-targets -- -D warnings
}

run_rust_tests() {
  cd "$ROOT_DIR"
  "${CARGO[@]}" test --workspace --no-fail-fast
  (
    cd memory_engine/backend
    "${CARGO[@]}" test --no-fail-fast
  )
  (
    cd user_service/backend
    "${CARGO[@]}" test --no-fail-fast
  )
  "${CARGO[@]}" test --manifest-path plugins/browser/Cargo.toml --workspace --no-fail-fast
}

run_native_platform() {
  case "$(uname -s)" in
    Darwin)
      # These native integration tests launch the real Host. Without a prior Rust build
      # XCTest silently skips them, leaving startup/IPC regressions undetected in CI.
      # Snapshot the exact binary immediately. Later builds can replace Cargo's
      # top-level executable in the shared target directory.
      native_runtime_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/chatos-native-platform.XXXXXX")"
      trap 'rm -rf -- "$native_runtime_dir"' EXIT
      export CHATOS_LOCAL_AGENT_HOST_PATH="$native_runtime_dir/chatos_local_agent_host"
      export CHATOS_POSTGRES_HOME="$native_runtime_dir/postgresql"
      export CHATOS_POSTGRES_ROOT="$native_runtime_dir/Application Support"
      export CHATOS_POSTGRES_HELPER="$native_runtime_dir/chatos_desktop_postgres"
      python3 "$ROOT_DIR/scripts/prepare-desktop-postgres.py" --output "$CHATOS_POSTGRES_HOME"
      (cd "$ROOT_DIR" && "${CARGO[@]}" build --locked -p chatos_local_agent_host -p chatos_desktop_postgres --bins)
      cp "$ROOT_DIR/target-shared/debug/chatos_desktop_postgres" "$CHATOS_POSTGRES_HELPER"
      cp "$ROOT_DIR/target-shared/debug/chatos_local_agent_host" "$CHATOS_LOCAL_AGENT_HOST_PATH"
      test -x "$CHATOS_LOCAL_AGENT_HOST_PATH"
      export CHATOS_REQUIRE_NATIVE_HOST_TESTS=1
      (cd "$ROOT_DIR" && "${CARGO[@]}" test -p chatos_client_storage -p chatos_memory_core -p chatos_desktop_postgres)
      (cd "$ROOT_DIR" && "${CARGO[@]}" test -p chatos_local_agent_host -p chatos_local_agent_domain -p chatos_local_agent_protocol --lib -- --test-threads=4)
      # Capability discovery must survive both text budgets and durable per-tool gates.
      (cd "$ROOT_DIR" && "${CARGO[@]}" test -p chatos_agent_profiles -p chatos_local_agent_runtime -p chatos_ai_runtime -p chatos_mcp_runtime --lib)
      # Check smoke-test requests against the real Browser catalog without opening
      # Chrome or registering a native bridge in the user's profile.
      (cd "$ROOT_DIR" && "${CARGO[@]}" build --manifest-path plugins/browser/Cargo.toml -p browser-cdp-cli)
      export CHATOS_BROWSER_CDP_CATALOG_EXECUTABLE="$native_runtime_dir/chatos-browser-cdp"
      cp "$ROOT_DIR/target-shared/debug/chatos-browser-cdp" "$CHATOS_BROWSER_CDP_CATALOG_EXECUTABLE"
      export CHATOS_BROWSER_CDP_CATALOG_PACKAGE_ROOT="$ROOT_DIR/plugins/browser/npm"
      test -x "$CHATOS_BROWSER_CDP_CATALOG_EXECUTABLE"
      if [[ "${CI:-}" == "true" ]]; then
        "${CARGO[@]}" clean --target-dir "$ROOT_DIR/target-shared"
      fi
      run_swiftpm build --package-path "$ROOT_DIR/clients/macos"
      swift_bin_path="$(run_swiftpm build --package-path "$ROOT_DIR/clients/macos" --show-bin-path)"
      # A missing path silently skips real process, reconnect and cleanup tests.
      export CHATOS_CODE_READ_WORKER_PATH="$swift_bin_path/ChatOSCodeReadWorker"
      export CHATOS_TEST_AGENT_WORKER_PATH="$swift_bin_path/ChatOSAgentWorker"
      export CHATOS_TEST_MEDIA_WORKER_PATH="$swift_bin_path/ChatOSMediaWorker"
      test -x "$CHATOS_CODE_READ_WORKER_PATH"
      test -x "$CHATOS_TEST_AGENT_WORKER_PATH"
      test -x "$CHATOS_TEST_MEDIA_WORKER_PATH"
      # Run Swift Testing without a module filter. SwiftPM versions that honor filters
      # would otherwise omit the Core history and App lifecycle suites entirely.
      run_swiftpm test --package-path "$ROOT_DIR/clients/macos" \
        --no-parallel --disable-xctest
      for test_target in \
        ChatOSAgentRuntimeTests \
        ChatOSWorkerRuntimeTests ChatOSCoreTests ChatOSAPITests ChatOSAppTests \
        ChatOSMediaWorkerTests ChatOSCodeReadWorkerTests; do
        run_swiftpm test \
          --package-path "$ROOT_DIR/clients/macos" --skip-build --no-parallel \
          --disable-swift-testing --filter "$test_target"
      done
      connector_test_list="$native_runtime_dir/connector-tests"
      run_swiftpm test list --package-path "$ROOT_DIR/clients/macos" --skip-build \
        --disable-swift-testing > "$connector_test_list"
      grep -q '^ChatOSConnectorTests.NativeLocalAgentHostLifecycleTests/' "$connector_test_list" || {
        echo "No native Host lifecycle XCTest cases discovered" >&2
        return 1
      }
      while IFS= read -r test_class; do
        [[ -n "$test_class" ]] || continue
        if [[ "$test_class" == "ChatOSConnectorTests.LocalAgentGroupChatSchedulerTests" ]]; then
          scheduler_test_count=0
          scheduler_batch_count=0
          scheduler_test_filter=""
          while IFS= read -r test_case; do
            [[ "$test_case" == "$test_class/"* ]] || continue
            ((scheduler_test_count += 1))
            case "${test_case##*/}" in
              testRecoveryCircuitStopsOnlyRepeatedlyCrashingRunAndContinuesIndependentRun|\
              testRecoveryDoesNotReenterHumanRetryWhileExecutorIsStillRunning|\
              testRecoveryDoesNotResumeLiveCommunicationFastLane|\
              testRecoveryRefillsCapacityBeforeSlowIndependentRunFinishes|\
              testResumePreservesSyncedRouterWhenCurrentCatalogHasChanged)
                if [[ -n "$scheduler_test_filter" ]]; then
                  run_swiftpm test \
                    --package-path "$ROOT_DIR/clients/macos" --skip-build --no-parallel \
                    --disable-swift-testing --filter "$scheduler_test_filter"
                  scheduler_test_filter=""
                  scheduler_batch_count=0
                fi
                run_swiftpm test \
                  --package-path "$ROOT_DIR/clients/macos" --skip-build --no-parallel \
                  --disable-swift-testing --filter "$test_case"
                continue
                ;;
            esac
            scheduler_test_filter="${scheduler_test_filter:+$scheduler_test_filter|}$test_case"
            ((scheduler_batch_count += 1))
            if ((scheduler_batch_count == 5)); then
              run_swiftpm test \
                --package-path "$ROOT_DIR/clients/macos" --skip-build --no-parallel \
                --disable-swift-testing --filter "$scheduler_test_filter"
              scheduler_test_filter=""
              scheduler_batch_count=0
            fi
          done < "$connector_test_list"
          ((scheduler_test_count > 0))
          if [[ -n "$scheduler_test_filter" ]]; then
            run_swiftpm test \
              --package-path "$ROOT_DIR/clients/macos" --skip-build --no-parallel \
              --disable-swift-testing --filter "$scheduler_test_filter"
          fi
        else
          run_swiftpm test \
            --package-path "$ROOT_DIR/clients/macos" --skip-build --no-parallel \
            --disable-swift-testing --filter "$test_class"
        fi
      done < <(
        sed -n 's#^\(ChatOSConnectorTests\.[^/]*\)/.*#\1#p' "$connector_test_list" \
          | sort -u
      )
      rm -f "$connector_test_list"
      run_swiftpm build --package-path "$ROOT_DIR/plugins/computer-use"
      run_swiftpm test --package-path "$ROOT_DIR/plugins/computer-use" --no-parallel
      ;;
    MINGW*|MSYS*|CYGWIN*)
      dotnet build "$ROOT_DIR/plugins/computer-use/windows/VisualComputerUse.Windows/VisualComputerUse.Windows.csproj" --configuration Release
      ;;
    *)
      echo "Native platform verification supports only macOS and Windows" >&2
      return 2
      ;;
  esac
}

run_plugins() {
  cd "$ROOT_DIR"
  "${CARGO[@]}" test --manifest-path plugins/browser/Cargo.toml --workspace --no-fail-fast
  npm --prefix plugins/document run vendor:fetch:current
  npm --prefix plugins/document test
}

run_frontend() {
  local directory="$1"
  validate_frontend_directory "$directory"

  npm --prefix "$ROOT_DIR/$directory" run type-check

  if has_npm_script "$directory" "test"; then
    npm --prefix "$ROOT_DIR/$directory" run test
  fi

  if has_npm_script "$directory" "test:electron"; then
    npm --prefix "$ROOT_DIR/$directory" run test:electron
  fi

  npm --prefix "$ROOT_DIR/$directory" run build

  if has_npm_script "$directory" "lint"; then
    npm --prefix "$ROOT_DIR/$directory" run lint
  fi
}

run_frontends() {
  local directory
  for directory in "${FRONTEND_DIRS[@]}"; do
    echo "Verifying frontend: $directory"
    run_frontend "$directory"
  done
}

mode="${1:-}"
case "$mode" in
  quality)
    run_quality
    ;;
  rust-build)
    run_rust_build
    ;;
  rust-fmt)
    run_rust_fmt
    ;;
  rust-lint)
    run_rust_lint
    ;;
  rust-test)
    run_rust_tests
    ;;
  native-platform)
    run_native_platform
    ;;
  plugins)
    run_plugins
    ;;
  frontend)
    [[ "$#" -eq 2 ]] || {
      usage >&2
      exit 2
    }
    run_frontend "$2"
    ;;
  frontends)
    run_frontends
    ;;
  fast)
    run_quality
    run_rust_build
    run_rust_lint
    ;;
  full)
    run_quality
    run_rust_build
    run_rust_lint
    run_rust_tests
    run_frontends
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
