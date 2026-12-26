#!/bin/sh
set -eu
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maxxbar-usage-feed.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -module-cache-path "${MAXXBAR_TEST_MODULE_CACHE:-$ROOT_DIR/.build/test-module-cache}" \
    "$ROOT_DIR/Sources/MaxxBar/LLMUsageTypes.swift" \
    "$ROOT_DIR/Sources/MaxxBar/ClaudeQuotaEstimator.swift" \
    "$ROOT_DIR/Sources/MaxxBar/APICostLedger.swift" \
    "$ROOT_DIR/Sources/MaxxBar/UsageFeed.swift" \
    "$ROOT_DIR/Tests/UsageFeedTests/main.swift" \
    -o "$TEST_DIR/usage-feed-tests"
"$TEST_DIR/usage-feed-tests"
