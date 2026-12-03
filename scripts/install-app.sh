#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_DIR="$HOME/Applications"
SOURCE_APP="$ROOT_DIR/.build/Toki.app"
TARGET_APP="$INSTALL_DIR/Toki.app"

INSTALL_CLI=0
for arg in "$@"; do
  case "$arg" in
    --install-cli) INSTALL_CLI=1 ;;
  esac
done

"$ROOT_DIR/scripts/build-app.sh" >/dev/null

mkdir -p "$INSTALL_DIR"
ditto "$SOURCE_APP" "$TARGET_APP"

if [[ "$INSTALL_CLI" -eq 1 ]]; then
  "$TARGET_APP/Contents/MacOS/Toki" cli install
fi

echo "$TARGET_APP"
