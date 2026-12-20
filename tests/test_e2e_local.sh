#!/usr/bin/env bash
# End-to-end local test: worker watcher + loop_state.py + orch_hop_local.sh on a scratch mailbox.
# Needs Linux (GNU date/find/stat), python3 and jq. Takes about 20 seconds.
# Usage: bash tests/test_e2e_local.sh
# shellcheck disable=SC2034  # variables are read inside the eval strings passed to check()
# stumpnet tests.
set -u
R="$(cd "$(dirname "$0")/.." && pwd)/scripts"
pass=0; fail=0
check() { if eval "$2"; then pass=$((pass+1)); printf 'PASS %s\n' "$1"; else fail=$((fail+1)); printf 'FAIL %s\n' "$1"; fi; }
H() { "$R/orch_hop_local.sh" "$@" 2>&1; }   # hop, output to stdout
D=$(mktemp -d); mkdir -p "$D/inbox" "$D/outbox"
cp "$R/loop_state.py" "$R/worker_inbox_check.sh" "$D/"
export MAILBOX_INBOX="$D/inbox" MAILBOX_OUTBOX="$D/outbox" HOP_POLL_S=1 HOP_TIMEOUT_S=10 WATCH_ON_S=1 WATCH_OFF_S=1
EXP=$(date -u -d "+30 minutes" +"%Y-%m-%dT%H:%M:%SZ")
printf '{"enabled": true, "loop_id": "%s", "max_hops": %d, "expires_at": "%s", "topic": "%s"}\n' "loop-001" 2 "$EXP" "short scope" > "$D/LOOP_ON"
OUT=$(cd / && python3 -I "$D/loop_state.py")
check "loop_state defaults to its own directory as MAILBOX_ROOT" '[[ "$OUT" == "ON loop-001 2 "* ]]'

# Refusals: each must fail with the documented exit code and message
OUT=$(H loop-001 1 false); RC=$?;                       check "usage line on wrong argument count (exit 1)" '[ $RC = 1 ] && [[ "$OUT" == Usage:* ]]'
OUT=$(H loop-001 3 false r-003 s b); RC=$?;             check "hop over max_hops (exit 6)" '[ $RC = 6 ] && [ "$OUT" = "ABORT: HOP_OVER_MAX_HOPS" ]'
OUT=$(H loop-999 1 false r-004 s b); RC=$?;             check "loop id not on (exit 4)" '[ $RC = 4 ] && [ "$OUT" = "ABORT: LOOP_NOT_ON" ]'
OUT=$(H loop-001 1 maybe r-005 s b); RC=$?;             check "bad done flag (exit 6)" '[ $RC = 6 ] && [ "$OUT" = "ABORT: INVALID_DONE_FLAG" ]'
OUT=$(H loop-001 1 false 'bad id!' s b); RC=$?;         check "bad req_id (exit 6)" '[ $RC = 6 ] && [ "$OUT" = "ABORT: INVALID_REQ_ID" ]'
OUT=$(H loop-001 1 false r-006 "$(head -c 201 /dev/zero | tr '\0' a)" b); RC=$?
check "subject over 200 characters (exit 7)" '[ $RC = 7 ] && [ "$OUT" = "ABORT: SUBJECT_TOO_LONG" ]'
OUT=$(H loop-001 1 false r-007 s "$(head -c 16385 /dev/zero | tr '\0' a)"); RC=$?
check "body over 16384 bytes (exit 7)" '[ $RC = 7 ] && [ "$OUT" = "ABORT: BODY_TOO_LARGE" ]'
OUT=$(HOP_POLL_S=0 H loop-001 1 false r-009 s b); RC=$?; check "bad poll interval refused" '[ $RC = 1 ] && [ "$OUT" = "ABORT: INVALID_HOP_POLL_S" ]'
touch "$D/inbox/STOP"
OUT=$(H loop-001 1 false r-008 s b); RC=$?;             check "STOP blocks sending (exit 2)" '[ $RC = 2 ] && [ "$OUT" = "ABORT: STOP_IN_INBOX" ]'
OUT=$(timeout 5 bash "$D/worker_inbox_check.sh"); RC=$?; check "watcher exits on STOP" '[ $RC = 0 ] && [ "$OUT" = "STOP present in inbox" ]'
rm "$D/inbox/STOP"
check "no request files were written by the refusals" '[ -z "$(find "$D/inbox" -maxdepth 1 -name "*.json")" ]'

# Happy path: request, watcher wake-up, reply, duplicate refused
( H loop-001 1 false test-001 "mailbox test" ping > "$D/hop.out"; echo "rc=$?" >> "$D/hop.out" ) &
sleep 2
OUT=$(timeout 5 bash "$D/worker_inbox_check.sh"); F=$(basename "$(find "$D/inbox" -maxdepth 1 -name "*_test-001.json")")
check "watcher reports the new request" 'grep -qx "NEW_REQUEST $F" <<<"$OUT" && grep -q "^LOOP_STATE ON loop-001" <<<"$OUT"'
check "request has the contract fields" '[ "$(jq -c "[.req_id,.from,.subject,.body,.loop_id,.hop,.done]" "$D/inbox/$F")" = "[\"test-001\",\"orchestrator\",\"mailbox test\",\"ping\",\"loop-001\",1,false]" ]'
check "request file mode 644, no temp file left" '[ "$(stat -c %a "$D/inbox/$F")" = 644 ] && [ -z "$(find "$D/inbox" -name ".tmp_*")" ]'
echo "$F" >> "$D/seen.txt"
printf '{"req_id":"test-001","status":"ok","loop_id":"loop-001","hop":1,"done":false,"body":"pong"}' > "$D/outbox/.t" && mv "$D/outbox/.t" "$D/outbox/$(date -u +%Y%m%dT%H%M%SZ)_test-001.reply.json"
wait
check "hop prints the reply and exits 0" 'grep -q "^REPLY_FILE: .*_test-001.reply.json" "$D/hop.out" && grep -q "\"pong\"" "$D/hop.out" && grep -qx "rc=0" "$D/hop.out"'
OUT=$(H loop-001 2 true test-001 s b); RC=$?;           check "duplicate req_id refused (exit 6)" '[ $RC = 6 ] && [ "$OUT" = "ABORT: REQ_ID_EXISTS" ]'
OUT=$(timeout 3 bash "$D/worker_inbox_check.sh"); RC=$?; check "watcher keeps waiting when nothing is new" '[ $RC = 124 ]'
head -c 17000 /dev/zero | tr '\0' x > "$D/inbox/20260101T000000Z_big-001.json"
OUT=$(timeout 3 bash "$D/worker_inbox_check.sh"); RC=$?; check "watcher ignores a request file over 16 KiB" '[ $RC = 124 ]'
rm -f "$D/inbox/20260101T000000Z_big-001.json"

# Size boundary: the watcher reads request files of 16384 bytes or less
O=$(jq -n --arg req_id size-001 --arg created_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg from orchestrator \
  --arg subject s --arg body "" --arg loop_id loop-001 --argjson hop 1 --argjson "done" false \
  '{req_id:$req_id, created_at:$created_at, from:$from, subject:$subject, body:$body, loop_id:$loop_id, hop:$hop, done:$done}' | wc -c)
OUT=$(H loop-001 1 false size-002 s "$(head -c $((16385 - O)) /dev/zero | tr '\0' a)"); RC=$?
check "16385-byte request file refused, nothing left behind" '[ $RC = 7 ] && [ "$OUT" = "ABORT: REQUEST_FILE_TOO_LARGE" ] && [ -z "$(find "$D/inbox" -name "*size-002*")" ]'
( H loop-001 1 false size-001 s "$(head -c $((16384 - O)) /dev/zero | tr '\0' a)" > "$D/hop2.out"; echo "rc=$?" >> "$D/hop2.out" ) &
sleep 2
F2=$(find "$D/inbox" -maxdepth 1 -name "*_size-001.json")
OUT=$(timeout 5 bash "$D/worker_inbox_check.sh")
check "16384-byte request file is seen by the watcher" '[ "$(wc -c < "$F2")" = 16384 ] && grep -q "NEW_REQUEST .*_size-001.json" <<<"$OUT"'
printf '{"req_id":"size-001","status":"ok","body":"pong"}' > "$D/outbox/$(date -u +%Y%m%dT%H%M%SZ)_size-001.reply.json"
wait
check "16384-byte request gets its reply" 'grep -qx "rc=0" "$D/hop2.out"'

# A symlink planted at the old fixed temp name must not redirect the write
echo victim > "$D/victim.txt"; ln -s "$D/victim.txt" "$D/inbox/.tmp_sym-001"
( H loop-001 2 true sym-001 s b > /dev/null ) &
sleep 2
printf '{"req_id":"sym-001","status":"ok","body":"pong"}' > "$D/outbox/$(date -u +%Y%m%dT%H%M%SZ)_sym-001.reply.json"
wait
check "planted temp-name symlink left untouched" '[ "$(cat "$D/victim.txt")" = victim ] && [ -n "$(find "$D/inbox" -name "*_sym-001.json")" ]'

# Timeout path
OUT=$(HOP_TIMEOUT_S=2 H loop-001 2 true late-001 s b); RC=$?
check "no reply: TIMEOUT after HOP_TIMEOUT_S (exit 8)" '[ $RC = 8 ] && grep -q "^TIMEOUT: No reply for late-001 after 2s" <<<"$OUT"'

# Broken symlink STOP must still halt both hop script and watcher
ln -s /nonexistent/stop-target "$D/inbox/STOP"
OUT=$(H loop-001 1 false brk-001 s b); RC=$?
check "broken symlink STOP blocks hop script (exit 2)" '[ $RC = 2 ] && [ "$OUT" = "ABORT: STOP_IN_INBOX" ]'
OUT=$(timeout 5 bash "$D/worker_inbox_check.sh"); RC=$?
check "broken symlink STOP halts watcher (exit 0)" '[ $RC = 0 ] && [ "$OUT" = "STOP present in inbox" ]'
rm -f "$D/inbox/STOP"

# Explicit missing STUMPNET_REPLY_KEY_FILE must fail closed
OUT=$(STUMPNET_REPLY_KEY_FILE="$D/no-such.key" H loop-001 1 false miss-001 s b); RC=$?
check "explicit missing key file fails closed (exit 1)" '[ $RC = 1 ] && [ "$OUT" = "ABORT: REPLY_KEY_MISSING" ]'

# Unsigned reply with mismatched req_id inside JSON is ignored
( sleep 0.5; printf '{"req_id":"other-id","status":"ok","body":"wrong"}' > "$D/outbox/$(date -u +%Y%m%dT%H%M%SZ)_badreq-001.reply.json" ) &
OUT=$(HOP_TIMEOUT_S=2 H loop-001 1 false badreq-001 s b); RC=$?
wait
check "unsigned reply with wrong req_id is ignored (exit 8)" '[ $RC = 8 ] && ! grep -q "\"wrong\"" <<<"$OUT"'

# Malformed LOOP_STATUS.json and empty expires_at fail closed cleanly
printf 'not json' > "$D/outbox/LOOP_STATUS.json"
OUT=$(H loop-001 1 false mal-001 s b); RC=$?
check "malformed LOOP_STATUS.json fails closed (exit 4)" '[ $RC = 4 ] && [ "$OUT" = "ABORT: LOOP_NOT_ON" ]'
printf '{"on": true, "loop_id": "loop-001", "max_hops": 2, "expires_at": ""}' > "$D/outbox/LOOP_STATUS.json"
OUT=$(H loop-001 1 false exp-001 s b); RC=$?
check "empty expires_at fails closed (exit 5)" '[ $RC = 5 ] && [ "$OUT" = "ABORT: LOOP_EXPIRED" ]'

rm -rf "$D"
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
