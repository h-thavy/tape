#!/usr/bin/env bash
# Builds build/Tape.app from the Swift package.
#
#   scripts/build-app.sh                         # signs with your first "Apple Development" identity
#   SIGN_IDENTITY=- scripts/build-app.sh         # ad-hoc (permissions reset on every rebuild)
#
# A real identity matters: macOS ties the microphone, system audio and Accessibility grants, and access to the
# API keys in the Keychain, to the signature. So builds use the release certificate when it's here (the same
# one as the installed app: no Keychain prompts when switching between the two), else Apple Development.
set -euo pipefail
cd "$(dirname "$0")/.."

SIGNING_DIR="${TAPE_SIGNING_DIR:-../onword-backups/signing}"
if [[ -z "${SIGN_IDENTITY:-}" && -f "$SIGNING_DIR/onword-signing.keychain-db" && -f "$SIGNING_DIR/keychain-password.txt" ]]; then
  KEYCHAIN="$(cd "$SIGNING_DIR" && pwd)/onword-signing.keychain-db"
  security unlock-keychain -p "$(cat "$SIGNING_DIR/keychain-password.txt")" "$KEYCHAIN"
  if ! security list-keychains -d user | grep -q "$KEYCHAIN"; then
    security list-keychains -d user -s $(security list-keychains -d user | tr -d '"') "$KEYCHAIN"
  fi
  SIGN_IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN" | awk '/"Onword Release"/ {print $2; exit}')"
fi
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning \
    | awk -F'"' '/Apple Development|Developer ID Application/ { print $2; exit }')"
  SIGN_IDENTITY="${SIGN_IDENTITY:--}"
fi
OUT_DIR="${OUT_DIR:-build}"
APP="$OUT_DIR/Tape.app"

swift build -c release --product Tape
BIN_DIR="$(swift build -c release --show-bin-path)"

# Build the optional Blood processing engine (`tape-engine`) when the Blood compiler is installed.
BLOOD_BIN=""
if command -v blood >/dev/null 2>&1; then
  BLOOD_BIN="$(command -v blood)"
elif [[ -x "$HOME/.blood/bin/blood" ]]; then
  BLOOD_BIN="$HOME/.blood/bin/blood"
fi
ENGINE_BIN=""
if [[ -n "$BLOOD_BIN" && -f "engine/package.blood" ]]; then
  echo "Building Blood processing engine (tape-engine)..."
  PROFDATA_TOOL=""
  if command -v xcrun >/dev/null 2>&1 && xcrun --find llvm-profdata >/dev/null 2>&1; then
    PROFDATA_TOOL="$(xcrun --find llvm-profdata)"
  elif command -v llvm-profdata >/dev/null 2>&1; then
    PROFDATA_TOOL="$(command -v llvm-profdata)"
  fi
  if [[ -n "$PROFDATA_TOOL" ]]; then
    PGO_DIR="$(mktemp -d)"
    (cd engine && "$BLOOD_BIN" build tape_engine.main --release --opt 3 --pgo "generate=$PGO_DIR" -o "$PGO_DIR/tape-engine-pgo")
    "$PGO_DIR/tape-engine-pgo" --bench >/dev/null
    "$PROFDATA_TOOL" merge -output="$PGO_DIR/tape-engine.profdata" "$PGO_DIR"/*.profraw
    (cd engine && "$BLOOD_BIN" build tape_engine.main --release --opt 3 --lto full --pgo "use=$PGO_DIR/tape-engine.profdata" -o ./tape-engine)
    rm -rf "$PGO_DIR"
  else
    (cd engine && "$BLOOD_BIN" build tape_engine.main --release --opt 3 --lto full -o ./tape-engine)
  fi
  ENGINE_BIN="engine/tape-engine"
else
  echo "Note: Blood compiler not found; Tape.app will use the Swift processing fallback."
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Tape" "$APP/Contents/MacOS/Tape"
if [[ -n "$ENGINE_BIN" && -x "$ENGINE_BIN" ]]; then
  cp "$ENGINE_BIN" "$APP/Contents/MacOS/tape-engine"
  chmod 755 "$APP/Contents/MacOS/tape-engine"
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"   # regenerate: swift scripts/make-icon.swift
cp -R "$BIN_DIR/Tape_TapeCore.bundle" "$APP/Contents/Resources/" # recap PDF stylesheet
cp -R Resources/Fonts "$APP/Contents/Resources/Fonts"            # Geist and Geist Mono (OFL)
if [[ -x "$APP/Contents/MacOS/tape-engine" ]]; then
  codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP/Contents/MacOS/tape-engine"
fi
codesign --force --options runtime --sign "$SIGN_IDENTITY" --entitlements Resources/Tape.entitlements "$APP"
# Register the fresh bundle with LaunchServices (dev builds only; releases are registered by the installer).
if [[ "$OUT_DIR" == "build" ]]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"
fi

echo "Built $APP ($(du -sh "$APP" | cut -f1), signed with: $SIGN_IDENTITY)"
