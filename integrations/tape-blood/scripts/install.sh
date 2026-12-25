#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR"

export PATH="$HOME/.blood/bin:$PATH"
command -v blood >/dev/null 2>&1 || {
  echo "blood not found on PATH. Install from https://github.com/anomalyco/blood" >&2
  exit 1
}

PROFDATA_TOOL=""
if command -v xcrun >/dev/null 2>&1 && xcrun --find llvm-profdata >/dev/null 2>&1; then
  PROFDATA_TOOL="$(xcrun --find llvm-profdata)"
elif command -v llvm-profdata >/dev/null 2>&1; then
  PROFDATA_TOOL="$(command -v llvm-profdata)"
fi

if [ -n "$PROFDATA_TOOL" ]; then
  PGO_DIR="$(mktemp -d)"
  trap 'rm -rf "$PGO_DIR"' EXIT
  echo "Building PGO-instrumented tape-blood binary (--release --opt 3 --lto full)..."
  blood build tape_blood.main --release --opt 3 --lto full --pgo "generate=$PGO_DIR" -o "$PGO_DIR/tape-blood-pgo"
  "$PGO_DIR/tape-blood-pgo" bench >/dev/null
  "$PROFDATA_TOOL" merge -output="$PGO_DIR/tape-blood.profdata" "$PGO_DIR"/*.profraw
  echo "Building final O3 + full-LTO + PGO tape-blood binary..."
  blood build tape_blood.main --release --opt 3 --lto full --pgo "use=$PGO_DIR/tape-blood.profdata" -o "$REPO_DIR/tape-blood"
else
  echo "llvm-profdata not found; building O3 + full-LTO binary without PGO..."
  blood build tape_blood.main --release --opt 3 --lto full -o "$REPO_DIR/tape-blood"
fi

mkdir -p "$HOME/.local/bin"
cp "$REPO_DIR/tape-blood" "$HOME/.local/bin/tape-blood.new"
chmod 755 "$HOME/.local/bin/tape-blood.new"
mv -f "$HOME/.local/bin/tape-blood.new" "$HOME/.local/bin/tape-blood"
echo "Installed $HOME/.local/bin/tape-blood"
