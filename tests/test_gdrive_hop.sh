#!/usr/bin/env bash
# orch_hop_gdrive.sh against tests/fake_gdrive, a local stand-in for the
# orchestrator's Drive tooling. This checks the script's own logic only; it is
# not a test against real Google Drive.
# Needs Linux, python3, jq and openssl. Takes about 20 seconds.
# Usage: bash tests/test_gdrive_hop.sh
# shellcheck disable=SC2034  # variables are read inside the eval strings passed to check()
# stumpnet tests.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$HERE/../scripts"
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass+1)); printf 'PASS %s\n' "$1"; else fail=$((fail+1)); printf 'FAIL %s\n' "$1"; printf '     output: %s\n' "$OUT" | head -n 4; fi; }

new_box() {
  # The fake Drive folders "inbox" and "outbox" are the mailbox folders themselves (instant sync).
  D=$(mktemp -d); mkdir -p "$D/inbox" "$D/outbox" "$D/orchhome/.stumpnet"
  cp "$SCRIPTS/loop_state.py" "$SCRIPTS/worker_respond.py" "$D/"
  touch "$D/seen.txt" "$D/audit.jsonl"
  printf '{"enabled": true, "loop_id": "loop-001", "max_hops": 6, "expires_at": "%s", "topic": "t"}' \
    "$(date -u -d '+30 minutes' +%Y-%m-%dT%H:%M:%SZ)" > "$D/LOOP_ON"
  MAILBOX_ROOT="$D" python3 -I "$D/loop_state.py" >/dev/null
}
key() { openssl rand -hex 32 > "$1"; chmod 600 "$1"; }
hop() { # REQ_ID [reply|none]
  local req="$1" action="${2:-reply}"
  (
    [ "$action" = reply ] || exit 0
    for _ in $(seq 1 30); do
      f=$(find "$D/inbox" -maxdepth 1 -name "*_${req}.json" -printf '%f\n' | head -n 1)
      [ -n "$f" ] && break; sleep 0.2
    done
    MAILBOX_ROOT="$D" python3 -I "$D/worker_respond.py" reply "$f" --status ok --body pong >/dev/null 2>&1
  ) &
  OUT=$(PATH="$HERE/fake_gdrive:$PATH" FAKE_GDRIVE_ROOT="$D" HOME="$D/orchhome" \
        INBOX_DRIVE_FOLDER_ID=inbox OUTBOX_DRIVE_FOLDER_ID=outbox HOP_POLL_S=1 HOP_TIMEOUT_S=4 \
        "$SCRIPTS/orch_hop_gdrive.sh" loop-001 1 false "$req" s ping 2>&1); RC=$?
  wait
}

new_box; hop g-001
check "unsigned: request uploaded under its final name, reply read back" '[ "$RC" = 0 ] && [ -n "$(find "$D/inbox" -name "*_g-001.json")" ] && [ -z "$(find "$D/inbox" -name ".tmp_*")" ] && grep -q "\"pong\"" <<<"$OUT"'
rm -rf "$D"

new_box; key "$D/REPLY_KEY"; cp "$D/REPLY_KEY" "$D/orchhome/.stumpnet/reply.key"; hop g-002
check "signed: stamp verified" '[ "$RC" = 0 ] && grep -q "signature verified" <<<"$OUT"'
rm -rf "$D"

new_box; key "$D/orchhome/.stumpnet/reply.key"
( sleep 1; printf '{"req_id":"g-003","status":"ok","body":"forged"}' > "$D/outbox/$(date -u +%Y%m%dT%H%M%SZ)_g-003.reply.json" ) &
hop g-003 none
check "signed: unsigned forged reply reported as IGNORED_UNVERIFIED_REPLY, times out" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT" && ! grep -q forged <<<"$OUT"'
rm -rf "$D"

new_box; touch "$D/inbox/STOP"; hop g-004 none
check "STOP in the Drive inbox blocks sending" '[ "$RC" = 2 ] && grep -q "ABORT: STOP_IN_INBOX" <<<"$OUT"'
rm -rf "$D"

new_box
OUT=$(PATH="$HERE/fake_gdrive:$PATH" FAKE_GDRIVE_ROOT="$D" HOME="$D/orchhome" \
      STUMPNET_REPLY_KEY_FILE="$D/missing.key" INBOX_DRIVE_FOLDER_ID=inbox OUTBOX_DRIVE_FOLDER_ID=outbox \
      "$SCRIPTS/orch_hop_gdrive.sh" loop-001 1 false g-005 s ping 2>&1); RC=$?
check "explicit missing key file fails closed (exit 1)" '[ "$RC" = 1 ] && [ "$OUT" = "ABORT: REPLY_KEY_MISSING" ]'
printf 'not json' > "$D/outbox/LOOP_STATUS.json"
hop g-006 none
check "malformed LOOP_STATUS.json fails closed (exit 4)" '[ "$RC" = 4 ] && [ "$OUT" = "ABORT: LOOP_NOT_ON" ]'
rm -rf "$D"

new_box
(umask 077; openssl genpkey -algorithm ED25519 -out "$D/REPLY_SIGNING_KEY.pem")
openssl pkey -in "$D/REPLY_SIGNING_KEY.pem" -pubout -out "$D/orchhome/.stumpnet/reply.pub.pem"
chmod 644 "$D/orchhome/.stumpnet/reply.pub.pem"
hop g-007
check "ed25519 signed: stamp verified" '[ "$RC" = 0 ] && grep -q "signature verified" <<<"$OUT"'
rm -rf "$D"

new_box
OUT=$(PATH="$HERE/fake_gdrive:$PATH" FAKE_GDRIVE_ROOT="$D" HOME="$D/orchhome" \
      STUMPNET_REQUIRE_SIGNED=1 INBOX_DRIVE_FOLDER_ID=inbox OUTBOX_DRIVE_FOLDER_ID=outbox \
      "$SCRIPTS/orch_hop_gdrive.sh" loop-001 1 false g-008 s ping 2>&1); RC=$?
check "STUMPNET_REQUIRE_SIGNED=1 without key fails closed (exit 1)" '[ "$RC" = 1 ] && [ "$OUT" = "ABORT: SIGNING_REQUIRED" ]'
rm -rf "$D"

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
