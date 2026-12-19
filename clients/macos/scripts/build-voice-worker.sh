#!/bin/zsh
set -euo pipefail
ROOT=${0:A:h:h:h:h}
cd "$ROOT"
CACHE="$ROOT/clients/macos/.build/voice"
NAME=sherpa-onnx-v2.0.4-onnxruntime-1.24.4-osx-arm64-shared
SHA=340930c173acd73b330bc04128064e9fb9a2ec585728cb0e5c707f1013d9a4c9
mkdir -p "$CACHE"
ARCHIVE="$CACHE/$NAME.tar.bz2"
verify_archive() {
  [[ -f "$1" && "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$SHA" ]]
}
if ! verify_archive "$ARCHIVE"; then
  TEMP_ARCHIVE=$(mktemp "$CACHE/runtime.XXXXXXXX")
  trap 'rm -f "$TEMP_ARCHIVE"' EXIT
  curl -fsSL --proto '=https' --retry 3 -o "$TEMP_ARCHIVE" \
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/$NAME.tar.bz2"
  verify_archive "$TEMP_ARCHIVE" || { echo 'Invalid speech runtime archive' >&2; exit 1; }
  mv "$TEMP_ARCHIVE" "$ARCHIVE"
fi
tar -xjf "$ARCHIVE" -C "$CACHE" "$NAME/lib"
export SHERPA_ONNX_LIB_DIR="$CACHE/$NAME/lib"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target-shared}/voice"
export RUSTFLAGS="${RUSTFLAGS:-} -C link-arg=-Wl,-rpath,@executable_path/../Frameworks -C link-arg=-Wl,-rpath,@executable_path"
cargo build --locked --release --manifest-path clients/voice_worker/Cargo.toml
