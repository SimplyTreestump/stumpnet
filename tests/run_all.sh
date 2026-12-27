#!/usr/bin/env bash
# stumpnet tests: run every test script and fail if any fails.
# Needs Linux, python3, jq and openssl. Takes about a minute.
# Usage: bash tests/run_all.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
failed=0
for t in test_loop_state.sh test_worker_respond.sh test_e2e_local.sh test_signing.sh test_gdrive_hop.sh test_hardening_guard.sh; do
  echo "=== $t"
  if bash "$HERE/$t"; then :; else failed=$((failed + 1)); fi
done
echo "=== $failed test file(s) failed"
[ "$failed" -eq 0 ]
