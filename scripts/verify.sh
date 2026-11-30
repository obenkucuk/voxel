#!/usr/bin/env bash
# Single local & CI verification gate for the voxel workspace.
# Runs format check, zero-warning strict analysis, and all package tests.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DART_CMD="${DART_CMD:-fvm dart}"
FLUTTER_CMD="${FLUTTER_CMD:-fvm flutter}"

if ! command -v fvm >/dev/null 2>&1; then
  DART_CMD="dart"
  FLUTTER_CMD="flutter"
fi

echo "==> Formatting check (page_width: 120)"
(cd "$ROOT_DIR/packages/voxel_engine" && $DART_CMD format --page-width 120 --output=none --set-exit-if-changed lib test)
(cd "$ROOT_DIR/packages/voxel_gameplay" && $DART_CMD format --page-width 120 --output=none --set-exit-if-changed lib test)
(cd "$ROOT_DIR/packages/voxel_scene" && $DART_CMD format --page-width 120 --output=none --set-exit-if-changed lib test)

echo "==> Strict analyze: voxel_engine"
(cd "$ROOT_DIR/packages/voxel_engine" && $DART_CMD analyze --fatal-infos)

echo "==> Strict analyze: voxel_gameplay"
(cd "$ROOT_DIR/packages/voxel_gameplay" && $DART_CMD analyze --fatal-infos)

echo "==> Strict analyze: voxel_scene"
(cd "$ROOT_DIR/packages/voxel_scene" && $FLUTTER_CMD analyze --fatal-infos)

echo "==> Tests: voxel_engine"
(cd "$ROOT_DIR/packages/voxel_engine" && $DART_CMD test)

echo "==> Tests: voxel_gameplay"
(cd "$ROOT_DIR/packages/voxel_gameplay" && $DART_CMD test)

echo "==> Tests: voxel_scene"
(cd "$ROOT_DIR/packages/voxel_scene" && $FLUTTER_CMD test)

echo "==> All voxel verification gates passed."
