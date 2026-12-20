#!/usr/bin/env bash
# stumpnet: one-command local demo, no Docker and no AI agents.
# Builds a scratch mailbox, turns on a 2-hop supervised loop, and runs a full
# exchange: the orchestrator hop script sends, the worker watcher wakes up, and
# the reference worker script answers (a stand-in for the worker agent).
# Needs Linux, python3 and jq (and openssl with --signed). Takes about 10 seconds.
# Usage: bash demo/run_demo.sh [--signed] [--keep]
# See README.md ("Quick start"); for a real setup, docs/GUIDE.md.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)/scripts"
SIGNED=0; KEEP=0
for a in "$@"; do
  case "$a" in
    --signed) SIGNED=1 ;;
    --keep) KEEP=1 ;;
    *) echo "Usage: $0 [--signed] [--keep]" >&2; exit 1 ;;
  esac
done
for t in python3 jq; do command -v "$t" >/dev/null || { echo "Missing $t"; exit 1; }; done

D=$(mktemp -d)
[ "$KEEP" = 1 ] || trap 'rm -rf "$D"' EXIT
mkdir -p "$D/inbox" "$D/outbox" "$D/orch-home/.stumpnet"
cp "$SCRIPTS/loop_state.py" "$SCRIPTS/worker_inbox_check.sh" "$SCRIPTS/worker_respond.py" "$D/"
touch "$D/seen.txt" "$D/audit.jsonl"
if [ "$SIGNED" = 1 ]; then
  command -v openssl >/dev/null || { echo "Missing openssl (needed for --signed)"; exit 1; }
  (umask 077; openssl rand -hex 32 > "$D/REPLY_KEY")
  cp "$D/REPLY_KEY" "$D/orch-home/.stumpnet/reply.key"; chmod 600 "$D/orch-home/.stumpnet/reply.key"
fi

echo "== Mailbox: $D"
echo "== Human turns the loop on: 2 hops, 10 minutes"
printf '{"enabled": true, "loop_id": "demo-loop", "max_hops": 2, "expires_at": "%s", "topic": "demo"}\n' \
  "$(date -u -d '+10 minutes' +%Y-%m-%dT%H:%M:%SZ)" > "$D/LOOP_ON"
MAILBOX_ROOT="$D" python3 -I "$D/loop_state.py"

# Worker: wait for each request with the watcher, then answer it with the reference script.
worker() {
  for _ in 1 2; do
    out=$(MAILBOX_ROOT="$D" WATCH_ON_S=1 WATCH_OFF_S=1 timeout 60 bash "$D/worker_inbox_check.sh")
    name=$(sed -n 's/^NEW_REQUEST //p' <<<"$out" | head -n 1)
    [ -n "$name" ] || return 0
    body=$(MAILBOX_ROOT="$D" python3 -I "$D/worker_respond.py" read "$name" | jq -r '.request.body // empty')
    MAILBOX_ROOT="$D" python3 -I "$D/worker_respond.py" reply "$name" --status ok --body "echo: $body" >/dev/null
  done
}
worker &
WPID=$!

hop() { HOME="$D/orch-home" MAILBOX_INBOX="$D/inbox" MAILBOX_OUTBOX="$D/outbox" HOP_POLL_S=1 HOP_TIMEOUT_S=60 \
          "$SCRIPTS/orch_hop_local.sh" demo-loop "$@"; }
echo
echo "== Orchestrator sends hop 1"
hop 1 false demo-001 "hello" "first message"
echo
echo "== Orchestrator sends hop 2 (the last one allowed)"
hop 2 true demo-002 "bye" "second message"
wait "$WPID" || true

echo
echo "== Loop state after the final hop (the worker turned it off):"
MAILBOX_ROOT="$D" python3 -I "$D/loop_state.py"
echo
echo "== audit.jsonl (the record of truth):"
cat "$D/audit.jsonl"
[ "$KEEP" = 1 ] && echo && echo "== Kept the mailbox at $D"
echo
echo "Demo finished."
