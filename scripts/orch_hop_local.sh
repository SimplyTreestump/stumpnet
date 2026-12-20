#!/usr/bin/env bash
# stumpnet: orchestrator hop for the local container (Step 10e, Option A).
set -euo pipefail

# Container paths from Step 3. Override with MAILBOX_INBOX / MAILBOX_OUTBOX for testing.
INBOX="${MAILBOX_INBOX:-/mailbox/inbox}"
OUTBOX="${MAILBOX_OUTBOX:-/mailbox/outbox}"
ORCH_AGENT="${ORCH_AGENT:-orchestrator}"

if [ "$#" -ne 6 ]; then
  echo "Usage: $0 LOOP_ID HOP DONE_FLAG REQ_ID SUBJECT BODY" >&2
  exit 1
fi


LOOP_ID="$1"
HOP="$2"
DONE_FLAG="$3"   # true or false
REQ_ID="$4"
SUBJECT="$5"
BODY="$6"

# 1. Fail-closed checks
[ -e "$INBOX/STOP" ] && { echo "ABORT: STOP_IN_INBOX"; exit 2; }
[ -e "$OUTBOX/STOP" ] && { echo "ABORT: STOP_IN_OUTBOX"; exit 2; }
[ -f "$OUTBOX/LOOP_STATUS.json" ] || { echo "ABORT: LOOP_STATUS_MISSING"; exit 3; }

IS_ON=$(jq -r '.on' "$OUTBOX/LOOP_STATUS.json")
CUR_LOOP=$(jq -r '.loop_id // ""' "$OUTBOX/LOOP_STATUS.json")
EXP=$(jq -r '.expires_at // ""' "$OUTBOX/LOOP_STATUS.json")
MAX_HOPS=$(jq -r '.max_hops // ""' "$OUTBOX/LOOP_STATUS.json")
[ "$IS_ON" = "true" ] && [ "$CUR_LOOP" = "$LOOP_ID" ] || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
[ "$(date -u +%s)" -lt "$(date -u -d "$EXP" +%s)" ] || { echo "ABORT: LOOP_EXPIRED"; exit 5; }

# 2. Input validation, uniqueness, and size limits
[[ "$LOOP_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_LOOP_ID"; exit 6; }
[[ "$HOP" =~ ^[1-6]$ ]] || { echo "ABORT: INVALID_HOP"; exit 6; }
[[ "$MAX_HOPS" =~ ^[1-6]$ ]] && [ "$HOP" -le "$MAX_HOPS" ] || { echo "ABORT: HOP_OVER_MAX_HOPS"; exit 6; }
[[ "$DONE_FLAG" =~ ^(true|false)$ ]] || { echo "ABORT: INVALID_DONE_FLAG"; exit 6; }
[[ "$REQ_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_REQ_ID"; exit 6; }
compgen -G "$INBOX/*_${REQ_ID}.json" >/dev/null && { echo "ABORT: REQ_ID_EXISTS"; exit 6; }
[ "${#SUBJECT}" -le 200 ] || { echo "ABORT: SUBJECT_TOO_LONG"; exit 7; }
[ "$(printf '%s' "$BODY" | wc -c)" -le 16384 ] || { echo "ABORT: BODY_TOO_LARGE"; exit 7; }

# 3. Atomic write into inbox/
TS=$(date -u +%Y%m%dT%H%M%SZ)
ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
SEND_EPOCH=$(date -u +%s)
# Create the temp file exclusively (a symlink planted in inbox/ cannot redirect the
# write) and keep it readable by the worker, which runs as another user.
TMP_FILE=$(mktemp "$INBOX/.tmp_${REQ_ID}.XXXXXX")
chmod 644 "$TMP_FILE"
FINAL_FILE="$INBOX/${TS}_${REQ_ID}.json"

jq -n \
  --arg req_id "$REQ_ID" \
  --arg created_at "$ISO" \
  --arg from "$ORCH_AGENT" \
  --arg subject "$SUBJECT" \
  --arg body "$BODY" \
  --arg loop_id "$LOOP_ID" \
  --argjson hop "$HOP" \
  --argjson "done" "$DONE_FLAG" \
  '{req_id:$req_id, created_at:$created_at, from:$from, subject:$subject, body:$body, loop_id:$loop_id, hop:$hop, done:$done}' > "$TMP_FILE"

# The worker watcher only reads request files of 16384 bytes or less, so check the finished file too.
[ "$(stat -c %s "$TMP_FILE")" -le 16384 ] || { rm -f "$TMP_FILE"; echo "ABORT: REQUEST_FILE_TOO_LARGE"; exit 7; }

mv "$TMP_FILE" "$FINAL_FILE"
echo "SENT: $(basename "$FINAL_FILE") (loop_id=$LOOP_ID hop=$HOP done=$DONE_FLAG)"

# 4. Bounded wait (20s interval, 300s hard timeout)
ELAPSED=0
while [ "$ELAPSED" -lt 300 ]; do
  sleep 20
  ELAPSED=$((ELAPSED + 20))
  [ -e "$INBOX/STOP" ] && { echo "ABORT: STOP_DETECTED"; exit 2; }

  MATCH=$(find "$OUTBOX" -maxdepth 1 -type f -name "*_${REQ_ID}.reply.json" | sort | tail -n 1)
  if [ -n "$MATCH" ]; then
    MOD_EPOCH=$(stat -c %Y "$MATCH")
    [ "$MOD_EPOCH" -lt $((SEND_EPOCH - 5)) ] && continue
    echo "REPLY_FILE: $(basename "$MATCH") (waited ${ELAPSED}s)"
    cat "$MATCH"
    echo ""
    exit 0
  fi
done

echo "TIMEOUT: No reply for $REQ_ID after 300s"
exit 8
