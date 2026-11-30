#!/usr/bin/env bash
set -euo pipefail

ARGUS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ARGUS_ROOT

PASS=0
FAIL=0
SKIP=0

run_suite() {
    local script="$1"
    local name
    name=$(basename "$script")
    printf '\n=== Running %s ===\n' "$name"
    local out rc=0
    out=$(bash "$script" 2>&1) || rc=$?
    printf '%s\n' "$out"
    local p f s
    p=$(printf '%s\n' "$out" | grep -c '^\[PASS\]' || true)
    f=$(printf '%s\n' "$out" | grep -c '^\[FAIL\]' || true)
    s=$(printf '%s\n' "$out" | grep -c '^\[SKIPPED\]' || true)
    PASS=$((PASS + p))
    FAIL=$((FAIL + f))
    SKIP=$((SKIP + s))
    if (( rc != 0 && f == 0 )); then
        FAIL=$((FAIL + 1))
        printf '[FAIL] %s exited with %d\n' "$name" "$rc"
    fi
}

run_suite "${ARGUS_ROOT}/tests/test_scoring_and_replay.sh"
run_suite "${ARGUS_ROOT}/tests/test_files_and_recovery.sh"
run_suite "${ARGUS_ROOT}/tests/test_api_and_security.sh"
run_suite "${ARGUS_ROOT}/tests/test_classroom_workflow.sh"
run_suite "${ARGUS_ROOT}/tests/test_netlab.sh"

printf '\n========================================\n'
printf 'ARGUS Test Summary: PASS=%d FAIL=%d SKIPPED=%d\n' "$PASS" "$FAIL" "$SKIP"
printf '========================================\n'
(( FAIL == 0 ))
