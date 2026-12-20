#!/usr/bin/env bash
# stumpnet: orchestrator hop for a cloud orchestrator (Step 10e, Option B).
# Cloud orchestrator hop (Step 9 and 10e). The `gdrive readonly ...` and `gdrive mutate ...`
# commands are the orchestrator's own Google Drive tooling (Antigravity's, in the setup this
# was written for). With another orchestrator, swap in its Google Drive connector's equivalents.
# Not tested end to end.
set -euo pipefail

INBOX_ID="${INBOX_DRIVE_FOLDER_ID:?Set INBOX_DRIVE_FOLDER_ID}"
OUTBOX_ID="${OUTBOX_DRIVE_FOLDER_ID:?Set OUTBOX_DRIVE_FOLDER_ID}"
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

# Private temp dir (not fixed names in shared /tmp), removed on exit.
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. Fail-closed checks
INBOX_LIST=$(gdrive readonly ls "$INBOX_ID" --json)
echo "$INBOX_LIST" | jq -e '.[] | select(.name == "STOP")' >/dev/null && { echo "ABORT: STOP_IN_INBOX"; exit 2; }
OUTBOX_LIST=$(gdrive readonly ls "$OUTBOX_ID" --json)
echo "$OUTBOX_LIST" | jq -e '.[] | select(.name == "STOP")' >/dev/null && { echo "ABORT: STOP_IN_OUTBOX"; exit 2; }

STATUS_ID=$(echo "$OUTBOX_LIST" | jq -r '.[] | select(.name == "LOOP_STATUS.json") | .id' | head -n 1)
[ -n "$STATUS_ID" ] || { echo "ABORT: LOOP_STATUS_MISSING"; exit 3; }
gdrive readonly download "$STATUS_ID" --out "$TMP_DIR/loop_status.json" >/dev/null
IS_ON=$(jq -r '.on' "$TMP_DIR/loop_status.json")
CUR_LOOP=$(jq -r '.loop_id // ""' "$TMP_DIR/loop_status.json")
EXP=$(jq -r '.expires_at // ""' "$TMP_DIR/loop_status.json")
MAX_HOPS=$(jq -r '.max_hops // ""' "$TMP_DIR/loop_status.json")
rm -f "$TMP_DIR/loop_status.json"
[ "$IS_ON" = "true" ] && [ "$CUR_LOOP" = "$LOOP_ID" ] || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
[ "$(date -u +%s)" -lt "$(date -u -d "$EXP" +%s)" ] || { echo "ABORT: LOOP_EXPIRED"; exit 5; }

# 2. Input validation, uniqueness, and size limits
[[ "$LOOP_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_LOOP_ID"; exit 6; }
[[ "$HOP" =~ ^[1-6]$ ]] || { echo "ABORT: INVALID_HOP"; exit 6; }
[[ "$MAX_HOPS" =~ ^[1-6]$ ]] && [ "$HOP" -le "$MAX_HOPS" ] || { echo "ABORT: HOP_OVER_MAX_HOPS"; exit 6; }
[[ "$DONE_FLAG" =~ ^(true|false)$ ]] || { echo "ABORT: INVALID_DONE_FLAG"; exit 6; }
[[ "$REQ_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_REQ_ID"; exit 6; }
echo "$INBOX_LIST" | jq -e --arg suf "_${REQ_ID}.json" '.[] | select(.name | endswith($suf))' >/dev/null && { echo "ABORT: REQ_ID_EXISTS"; exit 6; }
[ "${#SUBJECT}" -le 200 ] || { echo "ABORT: SUBJECT_TOO_LONG"; exit 7; }
[ "$(printf '%s' "$BODY" | wc -c)" -le 16384 ] || { echo "ABORT: BODY_TOO_LARGE"; exit 7; }

# 3. Atomic upload -> rename
TS=$(date -u +%Y%m%dT%H%M%SZ)
ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
SEND_EPOCH=$(date -u +%s)
TMP_FILE="$TMP_DIR/.tmp_${REQ_ID}"
FINAL_NAME="${TS}_${REQ_ID}.json"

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

FILE_ID=$(gdrive mutate upload "$TMP_FILE" --parent "$INBOX_ID" --mime-type application/json --json | jq -r '.id // empty')
rm -f "$TMP_FILE"
test -n "$FILE_ID"
gdrive mutate rename "$FILE_ID" "$FINAL_NAME" --json >/dev/null
echo "SENT: $FINAL_NAME (loop_id=$LOOP_ID hop=$HOP done=$DONE_FLAG)"

# 4. Bounded wait (20s interval, 300s hard timeout)
ELAPSED=0
while [ "$ELAPSED" -lt 300 ]; do
  sleep 20
  ELAPSED=$((ELAPSED + 20))
  gdrive readonly ls "$INBOX_ID" --json | jq -e '.[] | select(.name == "STOP")' >/dev/null && { echo "ABORT: STOP_DETECTED"; exit 2; }

  CUR_OUTBOX=$(gdrive readonly ls "$OUTBOX_ID" --json)
  MATCH=$(echo "$CUR_OUTBOX" | jq -c --arg re "_${REQ_ID}\\.reply\\.json$" '[.[] | select(.name | test($re))] | sort_by(.modifiedTime) | last // empty')
  if [ -n "$MATCH" ]; then
    REPLY_MOD=$(echo "$MATCH" | jq -r '.modifiedTime')
    [ "$(date -u -d "$REPLY_MOD" +%s)" -lt $((SEND_EPOCH - 5)) ] && continue
    REPLY_ID=$(echo "$MATCH" | jq -r '.id')
    REPLY_NAME=$(echo "$MATCH" | jq -r '.name')
    gdrive readonly download "$REPLY_ID" --out "$TMP_DIR/${REQ_ID}.reply.json" >/dev/null
    echo "REPLY_FILE: $REPLY_NAME (waited ${ELAPSED}s)"
    cat "$TMP_DIR/${REQ_ID}.reply.json"
    echo ""
    rm -f "$TMP_DIR/${REQ_ID}.reply.json"
    exit 0
  fi
done

echo "TIMEOUT: No reply for $REQ_ID after 300s"
exit 8
