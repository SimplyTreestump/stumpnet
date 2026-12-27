#!/usr/bin/env bash
# stumpnet: orchestrator hop for a cloud orchestrator (Step 10e, Option B).
# Usage, settings and exit codes: docs/GUIDE.md Step 10e. Signed replies: docs/signing.md.
# Cloud orchestrator hop (Step 9 and 10e). The `gdrive readonly ...` and `gdrive mutate ...`
# commands are the orchestrator's own Google Drive tooling (Antigravity's, in the setup this
# was written for). With another orchestrator, swap in its Google Drive connector's equivalents.
# Not tested end to end.
set -euo pipefail

INBOX_ID="${INBOX_DRIVE_FOLDER_ID:?Set INBOX_DRIVE_FOLDER_ID}"
OUTBOX_ID="${OUTBOX_DRIVE_FOLDER_ID:?Set OUTBOX_DRIVE_FOLDER_ID}"
ORCH_AGENT="${ORCH_AGENT:-orchestrator}"
# Seconds between reply checks (default 20) and the reply wait limit (default and maximum 300).
HOP_POLL_S="${HOP_POLL_S:-20}"
[[ "$HOP_POLL_S" =~ ^[1-9][0-9]?$ ]] && [ "$HOP_POLL_S" -le 60 ] || { echo "ABORT: INVALID_HOP_POLL_S"; exit 1; }
HOP_TIMEOUT_S="${HOP_TIMEOUT_S:-300}"
[[ "$HOP_TIMEOUT_S" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$HOP_TIMEOUT_S" -le 300 ] || { echo "ABORT: INVALID_HOP_TIMEOUT_S"; exit 1; }

if [ "$#" -ne 6 ]; then
  echo "Usage: $0 LOOP_ID HOP DONE_FLAG REQ_ID SUBJECT BODY" >&2
  exit 1
fi

# Signed replies (docs/signing.md): supports Ed25519 (recommended) or legacy HMAC-SHA256.
# Setting STUMPNET_REQUIRE_SIGNED=1 refuses to run without a verified signing key.
REQUIRE_SIGNED="${STUMPNET_REQUIRE_SIGNED:-0}"
[[ "$REQUIRE_SIGNED" =~ ^[01]$ ]] || { echo "ABORT: INVALID_STUMPNET_REQUIRE_SIGNED"; exit 1; }

PUBKEY_FILE="${STUMPNET_REPLY_PUBKEY_FILE:-${HOME:-/nonexistent}/.stumpnet/reply.pub.pem}"
KEY_FILE="${STUMPNET_REPLY_KEY_FILE:-${HOME:-/nonexistent}/.stumpnet/reply.key}"
HAS_ED25519=0
HAS_HMAC=0
if [ -n "${STUMPNET_REPLY_PUBKEY_FILE:-}" ] || [ -e "$PUBKEY_FILE" ] || [ -L "$PUBKEY_FILE" ]; then
  HAS_ED25519=1
fi
if [ -n "${STUMPNET_REPLY_KEY_FILE:-}" ] || [ -e "$KEY_FILE" ] || [ -L "$KEY_FILE" ]; then
  HAS_HMAC=1
fi
if [ "$HAS_ED25519" = 1 ] && [ "$HAS_HMAC" = 1 ]; then
  echo "ABORT: AMBIGUOUS_SIGNING_CONFIG"; exit 1
fi

SIGN_MODE=""
KEY_HEX=""
if [ "$HAS_ED25519" = 1 ]; then
  if [ -n "${STUMPNET_REPLY_PUBKEY_FILE:-}" ] && [ ! -e "$PUBKEY_FILE" ] && [ ! -L "$PUBKEY_FILE" ]; then
    echo "ABORT: REPLY_PUBKEY_MISSING"; exit 1
  fi
  { [ -f "$PUBKEY_FILE" ] && [ ! -L "$PUBKEY_FILE" ]; } || { echo "ABORT: REPLY_PUBKEY_NOT_A_REGULAR_FILE"; exit 1; }
  PUB_MODE=$(stat -c %a "$PUBKEY_FILE")
  [ $((8#$PUB_MODE & 8#022)) -eq 0 ] || { echo "ABORT: REPLY_PUBKEY_PERMISSIONS (run chmod 644)"; exit 1; }
  [ "$(stat -c %s "$PUBKEY_FILE")" -le 4096 ] || { echo "ABORT: REPLY_PUBKEY_MALFORMED"; exit 1; }
  command -v openssl >/dev/null || { echo "ABORT: OPENSSL_MISSING"; exit 1; }
  command -v base64 >/dev/null || { echo "ABORT: BASE64_MISSING"; exit 1; }
  grep -q '^-----BEGIN PUBLIC KEY-----$' "$PUBKEY_FILE" && grep -q '^-----END PUBLIC KEY-----$' "$PUBKEY_FILE" \
    || { echo "ABORT: REPLY_PUBKEY_MALFORMED"; exit 1; }
  openssl pkey -pubin -in "$PUBKEY_FILE" -text -noout 2>/dev/null | grep -qi 'ED25519' \
    || { echo "ABORT: REPLY_PUBKEY_MALFORMED"; exit 1; }
  SIGN_MODE="ed25519"
elif [ "$HAS_HMAC" = 1 ]; then
  if [ -n "${STUMPNET_REPLY_KEY_FILE:-}" ] && [ ! -e "$KEY_FILE" ] && [ ! -L "$KEY_FILE" ]; then
    echo "ABORT: REPLY_KEY_MISSING"; exit 1
  fi
  { [ -f "$KEY_FILE" ] && [ ! -L "$KEY_FILE" ]; } || { echo "ABORT: REPLY_KEY_NOT_A_REGULAR_FILE"; exit 1; }
  [[ "$(stat -c %a "$KEY_FILE")" =~ 00$ ]] || { echo "ABORT: REPLY_KEY_PERMISSIONS (run chmod 600)"; exit 1; }
  KEY_HEX=$(head -c 256 "$KEY_FILE" | tr -d ' \r\n')
  [[ "$KEY_HEX" =~ ^[0-9a-fA-F]{64}$ ]] || { echo "ABORT: REPLY_KEY_MALFORMED"; exit 1; }
  command -v openssl >/dev/null || { echo "ABORT: OPENSSL_MISSING"; exit 1; }
  SIGN_MODE="hmac"
elif [ "$REQUIRE_SIGNED" = "1" ]; then
  echo "ABORT: SIGNING_REQUIRED"; exit 1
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
echo "$INBOX_LIST" | jq -e '(. // [])[] | select(.name == "STOP")' >/dev/null && { echo "ABORT: STOP_IN_INBOX"; exit 2; }
OUTBOX_LIST=$(gdrive readonly ls "$OUTBOX_ID" --json)
echo "$OUTBOX_LIST" | jq -e '(. // [])[] | select(.name == "STOP")' >/dev/null && { echo "ABORT: STOP_IN_OUTBOX"; exit 2; }

STATUS_ID=$(echo "$OUTBOX_LIST" | jq -r '(. // [])[] | select(.name == "LOOP_STATUS.json") | .id' | head -n 1)
[ -n "$STATUS_ID" ] || { echo "ABORT: LOOP_STATUS_MISSING"; exit 3; }
gdrive readonly download "$STATUS_ID" --out "$TMP_DIR/loop_status.json" >/dev/null
IS_ON=$(jq -r '.on // empty' "$TMP_DIR/loop_status.json" 2>/dev/null) || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
CUR_LOOP=$(jq -r '.loop_id // ""' "$TMP_DIR/loop_status.json" 2>/dev/null) || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
EXP=$(jq -r '.expires_at // ""' "$TMP_DIR/loop_status.json" 2>/dev/null) || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
MAX_HOPS=$(jq -r '.max_hops // ""' "$TMP_DIR/loop_status.json" 2>/dev/null) || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
rm -f "$TMP_DIR/loop_status.json"
[ "$IS_ON" = "true" ] && [ "$CUR_LOOP" = "$LOOP_ID" ] || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
if [ -z "$EXP" ] || ! EXP_EPOCH=$(date -u -d "$EXP" +%s 2>/dev/null); then
  echo "ABORT: LOOP_EXPIRED"; exit 5
fi
[ "$(date -u +%s)" -lt "$EXP_EPOCH" ] || { echo "ABORT: LOOP_EXPIRED"; exit 5; }

# 2. Input validation, uniqueness, and size limits
[[ "$LOOP_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_LOOP_ID"; exit 6; }
[[ "$HOP" =~ ^[1-6]$ ]] || { echo "ABORT: INVALID_HOP"; exit 6; }
[[ "$MAX_HOPS" =~ ^[1-6]$ ]] && [ "$HOP" -le "$MAX_HOPS" ] || { echo "ABORT: HOP_OVER_MAX_HOPS"; exit 6; }
[[ "$DONE_FLAG" =~ ^(true|false)$ ]] || { echo "ABORT: INVALID_DONE_FLAG"; exit 6; }
[[ "$REQ_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_REQ_ID"; exit 6; }
echo "$INBOX_LIST" | jq -e --arg suf "_${REQ_ID}.json" '(. // [])[] | select(.name | endswith($suf))' >/dev/null && { echo "ABORT: REQ_ID_EXISTS"; exit 6; }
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

REPLY_RE="^[0-9]{8}T[0-9]{6}Z_${REQ_ID}\\.reply\\.json$"
IGNORED=" "
note_ignored() { # $1 = reply name
  case "$IGNORED" in *" $1 "*) ;; *)
    echo "IGNORED_UNVERIFIED_REPLY: $1 (missing or wrong signature, or wrong request)"
    IGNORED="$IGNORED$1 " ;;
  esac
}

# 4. Bounded wait (HOP_POLL_S interval, 20 s by default; HOP_TIMEOUT_S limit, 300 s by default)
ELAPSED=0
while [ "$ELAPSED" -lt "$HOP_TIMEOUT_S" ]; do
  sleep "$HOP_POLL_S"
  ELAPSED=$((ELAPSED + HOP_POLL_S))
  gdrive readonly ls "$INBOX_ID" --json | jq -e '(. // [])[] | select(.name == "STOP")' >/dev/null && { echo "ABORT: STOP_DETECTED"; exit 2; }

  CUR_OUTBOX=$(gdrive readonly ls "$OUTBOX_ID" --json)
  CANDS=$(echo "$CUR_OUTBOX" | jq -c --arg re "$REPLY_RE" '[(. // [])[] | select(.name | test($re))] | sort_by(.modifiedTime) | reverse | .[]')

  while IFS= read -r CAND; do
    [ -n "$CAND" ] || continue
    REPLY_MOD=$(echo "$CAND" | jq -r '.modifiedTime // empty')
    if [ -z "$REPLY_MOD" ] || ! MOD_EPOCH=$(date -u -d "$REPLY_MOD" +%s 2>/dev/null); then
      continue
    fi
    [ "$MOD_EPOCH" -lt $((SEND_EPOCH - 5)) ] && continue
    REPLY_ID=$(echo "$CAND" | jq -r '.id // empty')
    REPLY_NAME=$(echo "$CAND" | jq -r '.name // empty')
    [ -n "$REPLY_ID" ] && [ -n "$REPLY_NAME" ] || continue

    if [ -n "$SIGN_MODE" ]; then
      # Signed mode: accept only if .sig matches the configured signature scheme
      # (Ed25519 or legacy HMAC-SHA256) over the exact reply bytes and the reply
      # names this request. Anything else is reported once and skipped.
      SIG_ID=$(echo "$CUR_OUTBOX" | jq -r --arg n "${REPLY_NAME}.sig" '[(. // [])[] | select(.name == $n)][0].id // empty')
      if [ -z "$SIG_ID" ]; then
        note_ignored "$REPLY_NAME"; continue
      fi
      rm -f "$TMP_DIR/reply.json" "$TMP_DIR/reply.sig" "$TMP_DIR/reply.sig.bin"
      if ! gdrive readonly download "$REPLY_ID" --out "$TMP_DIR/reply.json" >/dev/null 2>&1 \
         || ! gdrive readonly download "$SIG_ID" --out "$TMP_DIR/reply.sig" >/dev/null 2>&1 \
         || [ "$(stat -c %s "$TMP_DIR/reply.json")" -gt 65536 ]; then
        note_ignored "$REPLY_NAME"; continue
      fi
      GOT=$(head -c 200 "$TMP_DIR/reply.sig" | tr -d '\r\n')
      SIG_OK=0
      if [ "$SIGN_MODE" = "ed25519" ]; then
        if [[ "$GOT" =~ ^ed25519:([A-Za-z0-9+/=]{80,100})$ ]] \
           && printf '%s' "${BASH_REMATCH[1]}" | base64 -d > "$TMP_DIR/reply.sig.bin" 2>/dev/null \
           && [ "$(stat -c %s "$TMP_DIR/reply.sig.bin")" -eq 64 ] \
           && openssl pkeyutl -verify -pubin -inkey "$PUBKEY_FILE" -rawin -in "$TMP_DIR/reply.json" -sigfile "$TMP_DIR/reply.sig.bin" >/dev/null 2>&1; then
          SIG_OK=1
        fi
      elif [ "$SIGN_MODE" = "hmac" ]; then
        WANT=$(openssl dgst -sha256 -mac HMAC -macopt "hexkey:$KEY_HEX" -r "$TMP_DIR/reply.json" | cut -d' ' -f1)
        [ "$GOT" = "hmac-sha256:$WANT" ] && SIG_OK=1
      fi
      if [ "$SIG_OK" != 1 ] \
         || ! jq -e --arg r "$REQ_ID" --arg l "$LOOP_ID" --argjson h "$HOP" \
            '.req_id == $r and ((has("loop_id") | not) or .loop_id == $l) and ((has("hop") | not) or .hop == $h)' \
            "$TMP_DIR/reply.json" >/dev/null 2>&1; then
        note_ignored "$REPLY_NAME"; continue
      fi
      echo "REPLY_FILE: $REPLY_NAME (waited ${ELAPSED}s, signature verified)"
      cat "$TMP_DIR/reply.json"
      echo ""
      exit 0
    else
      rm -f "$TMP_DIR/reply.json"
      if gdrive readonly download "$REPLY_ID" --out "$TMP_DIR/reply.json" >/dev/null 2>&1 \
         && [ "$(stat -c %s "$TMP_DIR/reply.json")" -le 65536 ] \
         && jq -e --arg r "$REQ_ID" '.req_id == $r' "$TMP_DIR/reply.json" >/dev/null 2>&1; then
        echo "REPLY_FILE: $REPLY_NAME (waited ${ELAPSED}s)"
        cat "$TMP_DIR/reply.json"
        echo ""
        exit 0
      fi
    fi
  done <<< "$CANDS"
done

echo "TIMEOUT: No reply for $REQ_ID after ${HOP_TIMEOUT_S}s"
exit 8
