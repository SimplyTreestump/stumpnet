#!/usr/bin/env bash
# stumpnet: orchestrator hop for the local container (Step 10e, Option A).
# Usage, settings and exit codes: docs/GUIDE.md Step 10e. Signed replies: docs/signing.md.
set -euo pipefail

# Container paths from Step 3. Override with MAILBOX_INBOX / MAILBOX_OUTBOX for testing.
INBOX="${MAILBOX_INBOX:-/mailbox/inbox}"
OUTBOX="${MAILBOX_OUTBOX:-/mailbox/outbox}"
ORCH_AGENT="${ORCH_AGENT:-orchestrator}"
# Seconds between reply checks (default 20, as in the guide); the 300 s limit stays.
HOP_POLL_S="${HOP_POLL_S:-20}"
[[ "$HOP_POLL_S" =~ ^[1-9][0-9]?$ ]] && [ "$HOP_POLL_S" -le 60 ] || { echo "ABORT: INVALID_HOP_POLL_S"; exit 1; }
# Reply wait limit in seconds (default and maximum 300, as in the guide).
HOP_TIMEOUT_S="${HOP_TIMEOUT_S:-300}"
[[ "$HOP_TIMEOUT_S" =~ ^[1-9][0-9]{0,2}$ ]] && [ "$HOP_TIMEOUT_S" -le 300 ] || { echo "ABORT: INVALID_HOP_TIMEOUT_S"; exit 1; }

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
{ [ -e "$INBOX/STOP" ] || [ -L "$INBOX/STOP" ]; } && { echo "ABORT: STOP_IN_INBOX"; exit 2; }
{ [ -e "$OUTBOX/STOP" ] || [ -L "$OUTBOX/STOP" ]; } && { echo "ABORT: STOP_IN_OUTBOX"; exit 2; }
{ [ -f "$OUTBOX/LOOP_STATUS.json" ] && [ ! -L "$OUTBOX/LOOP_STATUS.json" ]; } || { echo "ABORT: LOOP_STATUS_MISSING"; exit 3; }

IS_ON=$(jq -r '.on // empty' "$OUTBOX/LOOP_STATUS.json" 2>/dev/null) || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
CUR_LOOP=$(jq -r '.loop_id // ""' "$OUTBOX/LOOP_STATUS.json" 2>/dev/null) || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
EXP=$(jq -r '.expires_at // ""' "$OUTBOX/LOOP_STATUS.json" 2>/dev/null) || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
MAX_HOPS=$(jq -r '.max_hops // ""' "$OUTBOX/LOOP_STATUS.json" 2>/dev/null) || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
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
compgen -G "$INBOX/*_${REQ_ID}.json" >/dev/null && { echo "ABORT: REQ_ID_EXISTS"; exit 6; }
[ "${#SUBJECT}" -le 200 ] || { echo "ABORT: SUBJECT_TOO_LONG"; exit 7; }
[ "$(printf '%s' "$BODY" | wc -c)" -le 16384 ] || { echo "ABORT: BODY_TOO_LARGE"; exit 7; }

TMP_FILE=""
WORK=""
cleanup() {
  if [ -n "$TMP_FILE" ]; then rm -f "$TMP_FILE"; fi
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
}
trap cleanup EXIT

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
[ "$(stat -c %s "$TMP_FILE")" -le 16384 ] || { echo "ABORT: REQUEST_FILE_TOO_LARGE"; exit 7; }

mv "$TMP_FILE" "$FINAL_FILE"
TMP_FILE=""
echo "SENT: $(basename "$FINAL_FILE") (loop_id=$LOOP_ID hop=$HOP done=$DONE_FLAG)"

WORK=$(mktemp -d)
REPLY_RE="^[0-9]{8}T[0-9]{6}Z_${REQ_ID}\\.reply\\.json$"
IGNORED=" "

copy_bounded() { # $1 = source path, $2 = dest path; returns 1 if > 65536 bytes or unreadable
  timeout 5 head -c 65537 -- "$1" > "$2" 2>/dev/null || return 1
  [ "$(stat -c %s "$2")" -le 65536 ] || return 1
}

# Signed mode: accept a reply only if its .sig sidecar matches the configured
# signature scheme (Ed25519 or legacy HMAC-SHA256) over the exact reply bytes
# and the reply names this request. Anything else is ignored (a forged or
# half-synced reply must not end the wait early).
verified_reply() { # $1 = reply path; prints the verified copy's path or returns 1
  local copy="$WORK/reply.json" sig_bin="$WORK/reply.sig.bin" want got
  copy_bounded "$1" "$copy" || return 1
  { [ -f "$1.sig" ] && [ ! -L "$1.sig" ]; } || return 1
  got=$(timeout 5 head -c 200 -- "$1.sig" | tr -d '\r\n')
  if [ "$SIGN_MODE" = "ed25519" ]; then
    [[ "$got" =~ ^ed25519:([A-Za-z0-9+/=]{80,100})$ ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}" | base64 -d > "$sig_bin" 2>/dev/null || return 1
    [ "$(stat -c %s "$sig_bin")" -eq 64 ] || return 1
    openssl pkeyutl -verify -pubin -inkey "$PUBKEY_FILE" -rawin -in "$copy" -sigfile "$sig_bin" >/dev/null 2>&1 || return 1
  elif [ "$SIGN_MODE" = "hmac" ]; then
    want=$(openssl dgst -sha256 -mac HMAC -macopt "hexkey:$KEY_HEX" -r "$copy" | cut -d' ' -f1)
    [ "$got" = "hmac-sha256:$want" ] || return 1
  else
    return 1
  fi
  jq -e --arg r "$REQ_ID" --arg l "$LOOP_ID" --argjson h "$HOP" \
    '.req_id == $r and ((has("loop_id") | not) or .loop_id == $l) and ((has("hop") | not) or .hop == $h)' \
    "$copy" >/dev/null 2>&1 || return 1
  echo "$copy"
}

# 4. Bounded wait (HOP_POLL_S interval, 20 s by default; HOP_TIMEOUT_S limit, 300 s by default)
ELAPSED=0
while [ "$ELAPSED" -lt "$HOP_TIMEOUT_S" ]; do
  sleep "$HOP_POLL_S"
  ELAPSED=$((ELAPSED + HOP_POLL_S))
  { [ -e "$INBOX/STOP" ] || [ -L "$INBOX/STOP" ]; } && { echo "ABORT: STOP_DETECTED"; exit 2; }

  while IFS= read -r CAND; do
    [ -n "$CAND" ] || continue
    BASE=$(basename "$CAND")
    [[ "$BASE" =~ $REPLY_RE ]] || continue
    [ "$(stat -c %Y "$CAND")" -lt $((SEND_EPOCH - 5)) ] && continue

    if [ -n "$SIGN_MODE" ]; then
      if COPY=$(verified_reply "$CAND"); then
        echo "REPLY_FILE: $BASE (waited ${ELAPSED}s, signature verified)"
        cat "$COPY"
        echo ""
        exit 0
      fi
      case "$IGNORED" in *" $BASE "*) ;; *)
        echo "IGNORED_UNVERIFIED_REPLY: $BASE (missing or wrong signature, or wrong request)"
        IGNORED="$IGNORED$BASE " ;;
      esac
    else
      COPY="$WORK/reply.json"
      if copy_bounded "$CAND" "$COPY" \
         && jq -e --arg r "$REQ_ID" '.req_id == $r' "$COPY" >/dev/null 2>&1; then
        echo "REPLY_FILE: $BASE (waited ${ELAPSED}s)"
        cat "$COPY"
        echo ""
        exit 0
      fi
    fi
  done < <(find "$OUTBOX" -maxdepth 1 -type f -name "*_${REQ_ID}.reply.json" | sort -r)
done

echo "TIMEOUT: No reply for $REQ_ID after ${HOP_TIMEOUT_S}s"
exit 8
