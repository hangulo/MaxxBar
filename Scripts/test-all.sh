#!/bin/sh
# Runs every Scripts/test-*.sh check at the same time and prints one line for each, plus the output of any that fail.
# JOBS sets how many run at once (default 6).
set -eu
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maxxbar-checks.XXXXXX")"
trap 'rm -rf "$LOG_DIR"' EXIT
export LOG_DIR

run_one='
name="$(basename "$1" .sh)"
if sh "$1" >"$LOG_DIR/$name.log" 2>&1; then
    echo "ok    $name"
else
    echo "FAIL  $name"
    sed "s/^/      /" "$LOG_DIR/$name.log"
    exit 1
fi'

[ "$(find "$ROOT_DIR/Scripts" -name "test-*.sh" ! -name "test-all.sh" | wc -l)" -gt 0 ] || { echo "No checks found"; exit 1; }

find "$ROOT_DIR/Scripts" -name "test-*.sh" ! -name "test-all.sh" -print0 |
    xargs -0 -n 1 -P "${JOBS:-6}" sh -c "$run_one" check || { echo "Some checks failed"; exit 1; }
echo "All checks passed"
