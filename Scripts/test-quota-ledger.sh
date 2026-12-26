#!/bin/sh
set -eu
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maxxbar-quota-ledger.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -module-cache-path "${MAXXBAR_TEST_MODULE_CACHE:-$ROOT_DIR/.build/test-module-cache}" \
    "$ROOT_DIR/Sources/MaxxBar/LLMUsageTypes.swift" \
    "$ROOT_DIR/Sources/MaxxBar/ClaudeQuotaEstimator.swift" \
    "$ROOT_DIR/Sources/MaxxBar/APICostLedger.swift" \
    "$ROOT_DIR/Sources/MaxxBar/QuotaWindowLedger.swift" \
    "$ROOT_DIR/Tests/QuotaWindowLedgerTests/main.swift" \
    -o "$TEST_DIR/quota-ledger-tests"
"$TEST_DIR/quota-ledger-tests" "$TEST_DIR"
