#!/bin/sh
set -eu
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maxxbar-refresh.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -module-cache-path "${MAXXBAR_TEST_MODULE_CACHE:-$ROOT_DIR/.build/test-module-cache}" \
    "$ROOT_DIR/Sources/MaxxBar/RefreshActivityState.swift" \
    "$ROOT_DIR/Sources/MaxxBar/RefreshSocket.swift" \
    "$ROOT_DIR/Tests/RefreshWhileLockedTests/main.swift" \
    -o "$TEST_DIR/refresh-tests"
MAXXBAR_ROOT="$ROOT_DIR" "$TEST_DIR/refresh-tests"
