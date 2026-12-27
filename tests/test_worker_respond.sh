#!/usr/bin/env bash
# Variables such as R, rc and out are read inside the eval strings passed to check().
# shellcheck disable=SC2034
# stumpnet tests.
# Tests for scripts/worker_respond.py on scratch mailboxes (Linux, python3, jq).
# Usage: bash tests/test_worker_respond.sh
set -u
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)/scripts"
pass=0; fail=0
ok()   { pass=$((pass+1)); printf 'PASS %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf 'FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

new_box() {
  D=$(mktemp -d); mkdir -p "$D/inbox" "$D/outbox"
  cp "$SCRIPTS/loop_state.py" "$SCRIPTS/worker_respond.py" "$D/"
  touch "$D/seen.txt" "$D/audit.jsonl"
}
W() { MAILBOX_ROOT="$D" python3 -I "$D/worker_respond.py" "$@"; }
req() { # name req_id [extra jq object]
  jq -n --arg r "$2" --argjson x "${3:-{\}}" \
    '{req_id:$r, created_at:"2026-01-01T08:05:00Z", from:"orchestrator", subject:"s", body:"ping"} + $x' > "$D/inbox/$1"
}
loop_on() { # max_hops
  printf '{"enabled": true, "loop_id": "loop-001", "max_hops": %d, "expires_at": "%s", "topic": "t"}' \
    "$1" "$(date -u -d '+30 minutes' +%Y-%m-%dT%H:%M:%SZ)" > "$D/LOOP_ON"
}
reply_of() { find "$D/outbox" -maxdepth 1 -name "*_$1.reply.json" | head -n 1; }

# 1. One-shot request: read, reply, bookkeeping
new_box; req 20260101T080500Z_req-001.json req-001
out=$(W read 20260101T080500Z_req-001.json)
check "read valid one-shot" '[ "$(jq -r .ok <<<"$out")" = true ] && [ "$(jq -r .mode <<<"$out")" = one-shot ]'
W reply 20260101T080500Z_req-001.json --status ok --body pong >/dev/null
R=$(reply_of req-001)
check "reply written with contract fields" '[ -n "$R" ] && [ "$(jq -r "[.req_id,.from,.status,.body]|join(\",\")" "$R")" = "req-001,worker,ok,pong" ] && [ "$(jq -r "has(\"loop_id\")" "$R")" = false ]'
check "reply file mode 644, no temp left" '[ "$(stat -c %a "$R")" = 644 ] && [ -z "$(find "$D/outbox" -name ".reply.*")" ]'
check "seen.txt and audit updated" 'grep -qx 20260101T080500Z_req-001.json "$D/seen.txt" && [ "$(jq -r .event "$D/audit.jsonl" | tr "\n" " ")" = "request_read reply_written " ]'
W reply 20260101T080500Z_req-001.json --status ok --body again >/dev/null 2>&1; rc=$?
check "second reply refused" '[ "$rc" -ne 0 ] && [ "$(find "$D/outbox" -name "*_req-001.reply.json" | wc -l)" = 1 ]'
rm -rf "$D"

# 2. Requests that must be refused on read
new_box
req 20260101T080500Z_req-002.json other-id
check "req_id must match file name" '[ "$(W read 20260101T080500Z_req-002.json | jq -r .reason)" = req_id_does_not_match_file_name ]'
printf '\xef\xbb\xbf{"req_id":"req-003"}' > "$D/inbox/20260101T080500Z_req-003.json"
check "BOM rejected" '[ "$(W read 20260101T080500Z_req-003.json | jq -r .reason)" = malformed_json ]'
head -c 17000 /dev/zero | tr "\0" a > "$D/inbox/20260101T080500Z_req-004.json"
check "file over 16384 bytes rejected" '[ "$(W read 20260101T080500Z_req-004.json | jq -r .reason)" = file_too_large ]'
echo secret > "$D/victim.txt"; ln -s "$D/victim.txt" "$D/inbox/20260101T080500Z_req-005.json"
check "symlinked request rejected" '[ "$(W read 20260101T080500Z_req-005.json | jq -r .reason)" = unreadable_or_symlink ]'
check "bad file name rejected" '[ "$(W read ../LOOP_ON | jq -r .reason)" = bad_name ]'
req 20260101T080500Z_req-006.json req-006 '{"hop": 9, "loop_id": "loop-001"}'
check "bad hop rejected" '[ "$(W read 20260101T080500Z_req-006.json | jq -r .reason)" = bad_hop ]'
W reply 20260101T080500Z_req-002.json --status ok --body yes >/dev/null
check "ok is downgraded to refused for a failed request" '[ "$(jq -r .status "$(reply_of req-002)")" = refused ]'
rm -rf "$D"

# 3. STOP and the daily cap
new_box; req 20260101T080500Z_req-007.json req-007; touch "$D/inbox/STOP"
check "STOP blocks reading" '[ "$(W read 20260101T080500Z_req-007.json | jq -r .reason)" = stop_present ]'
W reply 20260101T080500Z_req-007.json --status ok --body x >/dev/null
check "reply under STOP is status stopped" '[ "$(jq -r .status "$(reply_of req-007)")" = stopped ]'
rm -rf "$D"
new_box; for i in 1 2 3; do req "20260101T08050${i}Z_cap-00$i.json" "cap-00$i"; done
export DAILY_CAP=2
W read 20260101T080501Z_cap-001.json >/dev/null; W read 20260101T080502Z_cap-002.json >/dev/null
check "daily cap reached on the third request" '[ "$(W read 20260101T080503Z_cap-003.json | jq -r .reason)" = daily_cap_reached ]'
check "re-reading an already counted request still works" '[ "$(W read 20260101T080501Z_cap-001.json | jq -r .ok)" = true ]'
unset DAILY_CAP
rm -rf "$D"

# 4. Supervised loop: two hops, then the loop ends itself
new_box; loop_on 2
req 20260101T080500Z_hop-001.json hop-001 '{"loop_id":"loop-001","hop":1,"done":false}'
out=$(W read 20260101T080500Z_hop-001.json)
check "hop 1 read in loop mode, not final" '[ "$(jq -r .mode <<<"$out")" = loop ] && [ "$(jq -r .loop.final <<<"$out")" = false ]'
W reply 20260101T080500Z_hop-001.json --status ok --body one >/dev/null
check "hop 1 reply carries loop fields, done false, loop still on" '[ "$(jq -c "[.loop_id,.hop,.done]" "$(reply_of hop-001)")" = "[\"loop-001\",1,false]" ] && [ -f "$D/LOOP_ON" ]'
req 20260101T080501Z_hop-002.json hop-002 '{"loop_id":"loop-001","hop":2,"done":false}'
W reply 20260101T080501Z_hop-002.json --status ok --body two >/dev/null
check "final hop: done true, LOOP_ON removed, loop_off logged, mirror off" '[ "$(jq -r .done "$(reply_of hop-002)")" = true ] && [ ! -e "$D/LOOP_ON" ] && grep -q "\"loop_off\"" "$D/audit.jsonl" && [ "$(jq -r .on "$D/outbox/LOOP_STATUS.json")" = false ]'
req 20260101T080502Z_hop-003.json hop-003 '{"loop_id":"loop-001","hop":3,"done":false}'
out=$(W read 20260101T080502Z_hop-003.json)
check "loop fields with the loop off are answered one-shot" '[ "$(jq -r .mode <<<"$out")" = one-shot ]'
rm -rf "$D"
new_box; loop_on 2
req 20260101T080500Z_hop-004.json hop-004 '{"loop_id":"loop-001","hop":3,"done":false}'
check "hop over max_hops refused" '[ "$(W read 20260101T080500Z_hop-004.json | jq -r .reason)" = hop_over_max_hops ]'
req 20260101T080501Z_hop-005.json hop-005 '{"loop_id":"loop-001","hop":1,"done":false}'
W reply 20260101T080501Z_hop-005.json --status needs_human_approval --body "needs a human" >/dev/null
check "a non-ok status ends the loop" '[ "$(jq -r .done "$(reply_of hop-005)")" = true ] && [ ! -e "$D/LOOP_ON" ]'
rm -rf "$D"

# 5. Strict hop progression (prevents max_hops bypass by repeating hop 1)
new_box; loop_on 2
req 20260101T080500Z_ord-001.json ord-001 '{"loop_id":"loop-001","hop":2,"done":false}'
check "skipping hop 1 refused as hop_out_of_order" '[ "$(W read 20260101T080500Z_ord-001.json | jq -r .reason)" = hop_out_of_order ]'
req 20260101T080501Z_ord-002.json ord-002 '{"loop_id":"loop-001","hop":1,"done":false}'
W reply 20260101T080501Z_ord-002.json --status ok --body one >/dev/null
req 20260101T080502Z_ord-003.json ord-003 '{"loop_id":"loop-001","hop":1,"done":false}'
check "repeating hop 1 after hop 1 replied refused as hop_out_of_order" '[ "$(W read 20260101T080502Z_ord-003.json | jq -r .reason)" = hop_out_of_order ]'
rm -rf "$D"

# 6. Explicit STUMPNET_WORKER_REPLY_KEY_FILE override (for Windows bind-mount setups)
new_box
req 20260101T080500Z_wkey-001.json wkey-001
STUMPNET_WORKER_REPLY_KEY_FILE="$D/missing.key" W reply 20260101T080500Z_wkey-001.json --status ok --body x >/dev/null 2>&1; rc=$?
check "missing explicit STUMPNET_WORKER_REPLY_KEY_FILE fails closed" '[ "$rc" -ne 0 ] && [ -z "$(find "$D/outbox" -name "*.reply.json")" ]'
extkey=$(mktemp); openssl rand -hex 32 > "$extkey"; chmod 600 "$extkey"
STUMPNET_WORKER_REPLY_KEY_FILE="$extkey" W reply 20260101T080500Z_wkey-001.json --status ok --body signed >/dev/null
check "external STUMPNET_WORKER_REPLY_KEY_FILE signs reply" 'grep -Eq "^hmac-sha256:[0-9a-f]{64}$" "$(reply_of wkey-001).sig"'
rm -rf "$D" "$extkey"

# 7. External STUMPNET_AUDIT_LOG, STUMPNET_REQUIRE_SIGNED=1, and ambiguous signing config
new_box
extaudit=$(mktemp)
req 20260101T080500Z_aud-001.json aud-001
STUMPNET_AUDIT_LOG="$extaudit" W reply 20260101T080500Z_aud-001.json --status ok --body logged >/dev/null
check "STUMPNET_AUDIT_LOG redirects audit lines away from mailbox root" 'grep -q "\"reply_written\"" "$extaudit" && [ ! -s "$D/audit.jsonl" ]'
req 20260101T080501Z_reqsig-001.json reqsig-001
STUMPNET_REQUIRE_SIGNED=1 W reply 20260101T080501Z_reqsig-001.json --status ok --body unsigned >/dev/null 2>&1; rc=$?
check "STUMPNET_REQUIRE_SIGNED=1 without key fails closed" '[ "$rc" -ne 0 ] && [ -z "$(reply_of reqsig-001)" ]'
(umask 077; openssl genpkey -algorithm ED25519 -out "$D/REPLY_SIGNING_KEY.pem"; openssl rand -hex 32 > "$D/REPLY_KEY")
W reply 20260101T080501Z_reqsig-001.json --status ok --body both >/dev/null 2>&1; rc=$?
check "both Ed25519 and HMAC keys configured fails closed" '[ "$rc" -ne 0 ] && [ -z "$(reply_of reqsig-001)" ]'
rm -rf "$D" "$extaudit"

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
