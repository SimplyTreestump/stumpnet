#!/usr/bin/env bash
# stumpnet tests.
# End-to-end local test: worker watcher + loop_state.py + orch_hop_local.sh on a scratch mailbox.
# Needs Linux (GNU date/find/stat), python3 and jq. Takes about 70 seconds.
# Usage: bash tests/test_e2e_local.sh
R="$(cd "$(dirname "$0")/.." && pwd)/scripts"
D=$(mktemp -d); mkdir -p "$D/inbox" "$D/outbox"
cp "$R/loop_state.py" "$R/worker_inbox_check.sh" "$D/"
export MAILBOX_INBOX="$D/inbox" MAILBOX_OUTBOX="$D/outbox"
EXP=$(date -u -d "+30 minutes" +"%Y-%m-%dT%H:%M:%SZ")
printf '{"enabled": true, "loop_id": "%s", "max_hops": %d, "expires_at": "%s", "topic": "%s"}\n' "loop-001" 2 "$EXP" "short scope" > "$D/LOOP_ON"
echo "== loop_state with no MAILBOX_ROOT (default = script dir):"; (cd / && python3 -I "$D/loop_state.py")
echo "== negative cases"
"$R/orch_hop_local.sh" loop-001 1 false; echo "exit $?"
"$R/orch_hop_local.sh" loop-001 3 false r-003 s b; echo "exit $?"
"$R/orch_hop_local.sh" loop-999 1 false r-004 s b; echo "exit $?"
"$R/orch_hop_local.sh" loop-001 1 maybe r-005 s b; echo "exit $?"
"$R/orch_hop_local.sh" loop-001 1 false 'bad id!' s b; echo "exit $?"
"$R/orch_hop_local.sh" loop-001 1 false r-006 "$(head -c 201 /dev/zero | tr '\0' a)" b; echo "exit $?"
"$R/orch_hop_local.sh" loop-001 1 false r-007 s "$(head -c 16385 /dev/zero | tr '\0' a)"; echo "exit $?"
touch "$D/inbox/STOP"; "$R/orch_hop_local.sh" loop-001 1 false r-008 s b; echo "exit $?"
echo "== watcher with STOP:"; timeout 5 bash "$D/worker_inbox_check.sh"; rm "$D/inbox/STOP"
echo "== happy path hop 1"
( "$R/orch_hop_local.sh" loop-001 1 false test-001 "mailbox test" ping > "$D/hop.out" 2>&1; echo "hop exit $?" >> "$D/hop.out" ) &
sleep 2
echo "-- watcher sees:"; timeout 5 bash "$D/worker_inbox_check.sh"
F=$(basename "$(find "$D/inbox" -maxdepth 1 -name "*_test-001.json")"); echo "-- request file $F:"; cat "$D/inbox/$F"; echo
echo "$F" >> "$D/seen.txt"
TS=$(date -u +%Y%m%dT%H%M%SZ)
printf '{"req_id":"test-001","replied_at":"%s","from":"worker","status":"ok","loop_id":"loop-001","hop":1,"done":false,"body":"pong"}' "$(date -u +%FT%TZ)" > "$D/outbox/.tmp" && mv "$D/outbox/.tmp" "$D/outbox/${TS}_test-001.reply.json"
wait; echo "-- hop script output:"; cat "$D/hop.out"
echo "== duplicate req_id:"; "$R/orch_hop_local.sh" loop-001 2 true test-001 s b; echo "exit $?"
echo "== watcher with nothing new (should keep waiting, timeout 3s):"; timeout 3 bash "$D/worker_inbox_check.sh"; echo "exit $? (124 = still waiting)"
echo "== oversize request file (>16 KiB) ignored by watcher:"
head -c 17000 /dev/zero | tr '\0' x > "$D/inbox/20260101T000000Z_big-001.json"; timeout 3 bash "$D/worker_inbox_check.sh"; echo "exit $?"
echo "== request file size boundary (watcher reads files of 16384 bytes or less):"
rm -f "$D/inbox/20260101T000000Z_big-001.json"
# Size of this request's file with an empty body; every body byte adds one byte (plain 'a' needs no escaping).
O=$(jq -n --arg req_id size-001 --arg created_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg from orchestrator \
  --arg subject s --arg body "" --arg loop_id loop-001 --argjson hop 1 --argjson "done" false \
  '{req_id:$req_id, created_at:$created_at, from:$from, subject:$subject, body:$body, loop_id:$loop_id, hop:$hop, done:$done}' | wc -c)
"$R/orch_hop_local.sh" loop-001 1 false size-002 s "$(head -c $((16385 - O)) /dev/zero | tr '\0' a)"; echo "exit $? (file would be 16385 bytes)"
echo "size-002 files left in inbox: $(find "$D/inbox" -maxdepth 1 -name "*size-002*" | wc -l)"
( "$R/orch_hop_local.sh" loop-001 1 false size-001 s "$(head -c $((16384 - O)) /dev/zero | tr '\0' a)" > "$D/hop2.out" 2>&1; echo "hop exit $?" >> "$D/hop2.out" ) &
sleep 2
F2=$(basename "$(find "$D/inbox" -maxdepth 1 -name "*_size-001.json")"); echo "-- $F2 is $(wc -c < "$D/inbox/$F2") bytes; watcher sees:"
timeout 5 bash "$D/worker_inbox_check.sh" | grep NEW_REQUEST
printf '{"req_id":"size-001","status":"ok","body":"pong"}' > "$D/outbox/$(date -u +%Y%m%dT%H%M%SZ)_size-001.reply.json"
wait; grep -E "SENT|REPLY_FILE|hop exit" "$D/hop2.out"
echo "== planted symlink at the old fixed temp name, and request file mode:"
echo victim > "$D/victim.txt"; ln -s "$D/victim.txt" "$D/inbox/.tmp_sym-001"
( "$R/orch_hop_local.sh" loop-001 2 true sym-001 s b > /dev/null 2>&1 ) &
sleep 2
F3=$(find "$D/inbox" -maxdepth 1 -name "*_sym-001.json")
echo "victim: $(cat "$D/victim.txt"); request mode: $(stat -c %a "$F3"); temp files left: $(find "$D/inbox" -maxdepth 1 -name '.tmp_sym-001.*' | wc -l)"
printf '{"req_id":"sym-001","status":"ok","body":"pong"}' > "$D/outbox/$(date -u +%Y%m%dT%H%M%SZ)_sym-001.reply.json"
wait
rm -rf "$D"
