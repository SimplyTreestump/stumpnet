#!/usr/bin/env bash
# Opt-in signed replies: worker_respond.py signs, orch_hop_local.sh verifies.
# Needs Linux, python3, jq and openssl. Takes about 40 seconds.
# Usage: bash tests/test_signing.sh
# shellcheck disable=SC2034  # variables are read inside the eval strings passed to check()
# stumpnet tests.
set -u
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)/scripts"
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass+1)); printf 'PASS %s\n' "$1"; else fail=$((fail+1)); printf 'FAIL %s\n' "$1"; printf '     output: %s\n' "$OUT" | head -n 4; fi; }

new_box() {
  D=$(mktemp -d); mkdir -p "$D/inbox" "$D/outbox" "$D/orchhome/.stumpnet"
  cp "$SCRIPTS/loop_state.py" "$SCRIPTS/worker_respond.py" "$D/"
  touch "$D/seen.txt" "$D/audit.jsonl"
  printf '{"enabled": true, "loop_id": "loop-001", "max_hops": 6, "expires_at": "%s", "topic": "t"}' \
    "$(date -u -d '+30 minutes' +%Y-%m-%dT%H:%M:%SZ)" > "$D/LOOP_ON"
  MAILBOX_ROOT="$D" python3 -I "$D/loop_state.py" >/dev/null
}
key() { openssl rand -hex 32 > "$1"; chmod 600 "$1"; }
W() { MAILBOX_ROOT="$D" python3 -I "$D/worker_respond.py" "$@"; }
# hop REQ_ID [worker action]: runs the orchestrator hop with a worker answering in the background
hop() {
  local req="$1" action="${2:-reply}"
  (
    for _ in $(seq 1 30); do
      f=$(find "$D/inbox" -maxdepth 1 -name "*_${req}.json" -printf '%f\n' | head -n 1)
      [ -n "$f" ] && break; sleep 0.2
    done
    case "$action" in
      reply)  W reply "$f" --status ok --body pong >/dev/null 2>&1 ;;
      tamper) W reply "$f" --status ok --body pong >/dev/null 2>&1
              r=$(find "$D/outbox" -maxdepth 1 -name "*_${req}.reply.json" | head -n 1)
              sed -i 's/pong/PWNED/' "$r" ;;
    esac
  ) &
  OUT=$(HOME="$D/orchhome" MAILBOX_INBOX="$D/inbox" MAILBOX_OUTBOX="$D/outbox" HOP_POLL_S=1 HOP_TIMEOUT_S=4 \
        "$SCRIPTS/orch_hop_local.sh" loop-001 1 false "$req" s ping 2>&1); RC=$?
  wait
}

# 1. Signing off on both sides: unchanged behavior, no stamp written
new_box; hop off-001
check "signing off: reply accepted, no .sig written" '[ "$RC" = 0 ] && grep -q "\"pong\"" <<<"$OUT" && [ -z "$(find "$D/outbox" -name "*.sig")" ]'
rm -rf "$D"

# 2. Valid: same key on both sides
new_box; key "$D/REPLY_KEY"; cp "$D/REPLY_KEY" "$D/orchhome/.stumpnet/reply.key"; hop sig-001
check "valid stamp: reply accepted and marked verified" '[ "$RC" = 0 ] && grep -q "signature verified" <<<"$OUT" && grep -q "\"pong\"" <<<"$OUT"'
check "stamp format is hmac-sha256:<64 hex>" 'grep -Eq "^hmac-sha256:[0-9a-f]{64}$" "$(find "$D/outbox" -name "*_sig-001.reply.json.sig")"'
rm -rf "$D"

# 3. Tampered reply body after signing
new_box; key "$D/REPLY_KEY"; cp "$D/REPLY_KEY" "$D/orchhome/.stumpnet/reply.key"; hop sig-002 tamper
check "tampered reply ignored, hop times out" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT" && ! grep -q PWNED <<<"$OUT"'
rm -rf "$D"

# 4. Wrong key on the orchestrator side
new_box; key "$D/REPLY_KEY"; key "$D/orchhome/.stumpnet/reply.key"; hop sig-003
check "wrong key: reply ignored, hop times out" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT"'
rm -rf "$D"

# 5. Missing stamp: orchestrator expects signatures, worker has no key
new_box; key "$D/orchhome/.stumpnet/reply.key"; hop sig-004
check "missing stamp: unsigned reply ignored, hop times out" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT"'
rm -rf "$D"

# 6. A forged unsigned reply does not block the real signed one
new_box; key "$D/REPLY_KEY"; cp "$D/REPLY_KEY" "$D/orchhome/.stumpnet/reply.key"
( sleep 0.5; printf '{"req_id":"sig-005","status":"ok","body":"forged"}' > "$D/outbox/29991231T235959Z_sig-005.reply.json" ) &
hop sig-005
check "forged newer reply skipped, real signed reply accepted" '[ "$RC" = 0 ] && grep -q "\"pong\"" <<<"$OUT" && ! grep -q "\"forged\"" <<<"$OUT"'
rm -rf "$D"

# 7. A validly signed reply copied onto another request's name is rejected
new_box; key "$D/REPLY_KEY"; cp "$D/REPLY_KEY" "$D/orchhome/.stumpnet/reply.key"; hop sig-006
src=$(find "$D/outbox" -name "*_sig-006.reply.json"); now=$(date -u +%Y%m%dT%H%M%SZ)
( sleep 0.5; cp "$src.sig" "$D/outbox/${now}_sig-007.reply.json.sig"; cp "$src" "$D/outbox/${now}_sig-007.reply.json" ) &
hop sig-007 none
check "replayed signed reply for another req_id rejected" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT"'
rm -rf "$D"

# 8. Key file safety on both sides
new_box; key "$D/REPLY_KEY"; chmod 644 "$D/REPLY_KEY"
echo "x" > "$D/inbox/20260101T000000Z_key-001.json"
OUT=$(W reply 20260101T000000Z_key-001.json --status ok --body x 2>&1); RC=$?
check "worker refuses to reply with a group/world-readable key" '[ "$RC" != 0 ] && [ -z "$(find "$D/outbox" -name "*.reply.json")" ]'
rm -rf "$D"
new_box; key "$D/REPLY_KEY"; ln -s "$D/REPLY_KEY" "$D/orchhome/.stumpnet/reply.key"; hop key-002 none
check "orchestrator refuses a symlinked key file" '[ "$RC" = 1 ] && grep -q REPLY_KEY_NOT_A_REGULAR_FILE <<<"$OUT"'
rm -rf "$D"

# 9. Ed25519 asymmetric signing suite
ed_keypair() { # priv_out pub_out
  (umask 077; openssl genpkey -algorithm ED25519 -out "$1")
  openssl pkey -in "$1" -pubout -out "$2"
  chmod 644 "$2"
}
ed_hop() {
  local req="$1" action="${2:-reply}"
  (
    for _ in $(seq 1 30); do
      f=$(find "$D/inbox" -maxdepth 1 -name "*_${req}.json" -printf '%f\n' | head -n 1)
      [ -n "$f" ] && break; sleep 0.2
    done
    case "$action" in
      reply)  W reply "$f" --status ok --body pong >/dev/null 2>&1 ;;
      tamper) W reply "$f" --status ok --body pong >/dev/null 2>&1
              r=$(find "$D/outbox" -maxdepth 1 -name "*_${req}.reply.json" | head -n 1)
              sed -i 's/pong/PWNED/' "$r" ;;
      hmac)   local h; h=$(mktemp); openssl rand -hex 32 > "$h"; chmod 600 "$h"
              STUMPNET_WORKER_REPLY_KEY_FILE="$h" W reply "$f" --status ok --body spoof >/dev/null 2>&1
              rm -f "$h" ;;
      none)   : ;;
    esac
  ) &
  OUT=$(HOME="$D/orchhome" MAILBOX_INBOX="$D/inbox" MAILBOX_OUTBOX="$D/outbox" \
        STUMPNET_REQUIRE_SIGNED=1 HOP_POLL_S=1 HOP_TIMEOUT_S=4 \
        "$SCRIPTS/orch_hop_local.sh" loop-001 1 false "$req" s ping 2>&1); RC=$?
  wait
}

new_box; ed_keypair "$D/REPLY_SIGNING_KEY.pem" "$D/orchhome/.stumpnet/reply.pub.pem"; ed_hop ed-001
check "ed25519 valid (pubkey 0644): reply accepted and marked verified" '[ "$RC" = 0 ] && grep -q "signature verified" <<<"$OUT" && grep -q "\"pong\"" <<<"$OUT"'
check "ed25519 stamp format is ed25519:<base64>" 'grep -Eq "^ed25519:[A-Za-z0-9+/=]{80,100}$" "$(find "$D/outbox" -name "*_ed-001.reply.json.sig")"'
rm -rf "$D"

new_box; ed_keypair "$D/REPLY_SIGNING_KEY.pem" "$D/orchhome/.stumpnet/reply.pub.pem"; ed_hop ed-002 tamper
check "ed25519 tampered reply ignored, hop times out" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT" && ! grep -q PWNED <<<"$OUT"'
rm -rf "$D"

new_box; ed_keypair "$D/REPLY_SIGNING_KEY.pem" "$D/other.pub.pem"; ed_keypair "$D/other_priv.pem" "$D/orchhome/.stumpnet/reply.pub.pem"; ed_hop ed-003
check "ed25519 wrong public key: reply ignored, hop times out" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT"'
rm -rf "$D"

new_box; ed_keypair "$D/other_priv.pem" "$D/orchhome/.stumpnet/reply.pub.pem"; ed_hop ed-004
check "ed25519 missing signature: unsigned reply ignored, hop times out" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT"'
rm -rf "$D"

new_box; ed_keypair "$D/other_priv.pem" "$D/orchhome/.stumpnet/reply.pub.pem"; ed_hop ed-005 hmac
check "ed25519 rejects HMAC-signed reply" '[ "$RC" = 8 ] && grep -q "IGNORED_UNVERIFIED_REPLY" <<<"$OUT" && ! grep -q spoof <<<"$OUT"'
rm -rf "$D"

new_box; ed_keypair "$D/REPLY_SIGNING_KEY.pem" "$D/orchhome/.stumpnet/reply.pub.pem"
( sleep 0.5; printf '{"req_id":"ed-006","status":"ok","body":"forged"}' > "$D/outbox/29991231T235959Z_ed-006.reply.json" ) &
ed_hop ed-006
check "ed25519 forged newer reply skipped, real signed reply accepted" '[ "$RC" = 0 ] && grep -q "\"pong\"" <<<"$OUT" && ! grep -q "\"forged\"" <<<"$OUT"'
rm -rf "$D"

new_box
OUT=$(HOME="$D/orchhome" MAILBOX_INBOX="$D/inbox" MAILBOX_OUTBOX="$D/outbox" STUMPNET_REQUIRE_SIGNED=1 \
      "$SCRIPTS/orch_hop_local.sh" loop-001 1 false ed-007 s ping 2>&1); RC=$?
check "orchestrator STUMPNET_REQUIRE_SIGNED=1 without key aborts" '[ "$RC" = 1 ] && [ "$OUT" = "ABORT: SIGNING_REQUIRED" ]'
rm -rf "$D"

new_box; ed_keypair "$D/other_priv.pem" "$D/orchhome/.stumpnet/reply.pub.pem"; key "$D/orchhome/.stumpnet/reply.key"
OUT=$(HOME="$D/orchhome" MAILBOX_INBOX="$D/inbox" MAILBOX_OUTBOX="$D/outbox" \
      "$SCRIPTS/orch_hop_local.sh" loop-001 1 false ed-008 s ping 2>&1); RC=$?
check "orchestrator refuses ambiguous Ed25519 + HMAC config" '[ "$RC" = 1 ] && [ "$OUT" = "ABORT: AMBIGUOUS_SIGNING_CONFIG" ]'
rm -rf "$D"

new_box; ed_keypair "$D/other_priv.pem" "$D/orchhome/.stumpnet/reply.pub.pem"; chmod 666 "$D/orchhome/.stumpnet/reply.pub.pem"
OUT=$(HOME="$D/orchhome" MAILBOX_INBOX="$D/inbox" MAILBOX_OUTBOX="$D/outbox" \
      "$SCRIPTS/orch_hop_local.sh" loop-001 1 false ed-009 s ping 2>&1); RC=$?
check "orchestrator refuses world-writable Ed25519 public key (0666)" '[ "$RC" = 1 ] && grep -q REPLY_PUBKEY_PERMISSIONS <<<"$OUT"'
rm -rf "$D"

new_box; ed_keypair "$D/REPLY_SIGNING_KEY.pem" "$D/pub.pem"; chmod 644 "$D/REPLY_SIGNING_KEY.pem"
echo "x" > "$D/inbox/20260101T000000Z_edkey-001.json"
OUT=$(W reply 20260101T000000Z_edkey-001.json --status ok --body x 2>&1); RC=$?
check "worker refuses group/world-readable Ed25519 private key (0644)" '[ "$RC" != 0 ] && [ -z "$(find "$D/outbox" -name "*.reply.json")" ]'
rm -rf "$D"

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
