#!/usr/bin/env bash
# stumpnet tests.
# Fail-closed tests for loop_state.py on scratch mailboxes (Linux, GNU date).
# Usage: bash tests/test_loop_state.sh
S="$(cd "$(dirname "$0")/.." && pwd)/scripts/loop_state.py"
pass=0; fail=0
run() { # name expected_prefix setup_fn
  local name="$1" exp="$2"; local d; d=$(mktemp -d); mkdir -p "$d/inbox" "$d/outbox"
  "$3" "$d"
  local out; out=$(MAILBOX_ROOT="$d" python3 -I "$S" 2>&1)
  local mir; mir=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["on"],d["authoritative"])' "$d/outbox/LOOP_STATUS.json" 2>&1)
  if [[ "$out" == "$exp"* ]]; then pass=$((pass+1)); r=PASS; else fail=$((fail+1)); r=FAIL; fi
  printf '%-4s %-28s -> %-40s mirror(on,auth)=%s\n' "$r" "$name" "$out" "$mir"
  rm -rf "$d"
}
iso() { date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ; }
w() { printf '%s' "$2" > "$1/LOOP_ON"; }
t_missing(){ :; }
t_valid(){ w "$1" "{\"enabled\": true, \"loop_id\": \"loop-001\", \"max_hops\": 4, \"expires_at\": \"$(iso '+30 min')\", \"topic\": \"t\"}"; }
t_bom(){ printf '\xef\xbb\xbf{"enabled": true, "loop_id": "loop-001", "max_hops": 4, "expires_at": "%s"}' "$(iso '+30 min')" > "$1/LOOP_ON"; }
t_disabled(){ w "$1" "{\"enabled\": false, \"loop_id\": \"loop-001\", \"max_hops\": 4, \"expires_at\": \"$(iso '+30 min')\"}"; }
t_enabled_str(){ w "$1" "{\"enabled\": \"true\", \"loop_id\": \"loop-001\", \"max_hops\": 4, \"expires_at\": \"$(iso '+30 min')\"}"; }
t_hops7(){ w "$1" "{\"enabled\": true, \"loop_id\": \"loop-001\", \"max_hops\": 7, \"expires_at\": \"$(iso '+30 min')\"}"; }
t_hops0(){ w "$1" "{\"enabled\": true, \"loop_id\": \"loop-001\", \"max_hops\": 0, \"expires_at\": \"$(iso '+30 min')\"}"; }
t_hopsbool(){ w "$1" "{\"enabled\": true, \"loop_id\": \"loop-001\", \"max_hops\": true, \"expires_at\": \"$(iso '+30 min')\"}"; }
t_expired(){ w "$1" "{\"enabled\": true, \"loop_id\": \"loop-001\", \"max_hops\": 4, \"expires_at\": \"$(iso '-1 min')\"}"; }
t_ttl(){ w "$1" "{\"enabled\": true, \"loop_id\": \"loop-001\", \"max_hops\": 4, \"expires_at\": \"$(iso '+61 min')\"}"; }
t_naive(){ w "$1" "{\"enabled\": true, \"loop_id\": \"loop-001\", \"max_hops\": 4, \"expires_at\": \"$(date -u -d '+30 min' +%Y-%m-%dT%H:%M:%S)\"}"; }
t_badid(){ w "$1" "{\"enabled\": true, \"loop_id\": \"x\", \"max_hops\": 4, \"expires_at\": \"$(iso '+30 min')\"}"; }
t_garbage(){ w "$1" "not json"; }
t_list(){ w "$1" "[1,2]"; }
t_symlink(){ local o; o=$(mktemp); printf '{"enabled": true, "loop_id": "loop-001", "max_hops": 4, "expires_at": "%s"}' "$(iso '+30 min')" > "$o"; ln -s "$o" "$1/LOOP_ON"; }
t_longtopic(){ w "$1" "{\"enabled\": true, \"loop_id\": \"loop-001\", \"max_hops\": 4, \"expires_at\": \"$(iso '+30 min')\", \"topic\": \"$(printf 'a%.0s' {1..201})\"}"; }
run "missing" "OFF missing" t_missing
run "valid" "ON loop-001 4" t_valid
run "UTF-8 BOM" "OFF malformed" t_bom
run "enabled false" "OFF disabled" t_disabled
run "enabled \"true\" string" "OFF disabled" t_enabled_str
run "max_hops 7" "OFF malformed" t_hops7
run "max_hops 0" "OFF malformed" t_hops0
run "max_hops true" "OFF malformed" t_hopsbool
run "expired" "OFF expired" t_expired
run "TTL 61 min" "OFF ttl_over_60min" t_ttl
run "naive expires_at" "OFF malformed" t_naive
run "loop_id too short" "OFF malformed" t_badid
run "not JSON" "OFF malformed" t_garbage
run "JSON list" "OFF malformed" t_list
run "symlink" "OFF missing" t_symlink
run "topic 201 chars" "OFF malformed" t_longtopic
# A planted symlink at the old fixed temp name must not redirect the mirror write.
d=$(mktemp -d); mkdir -p "$d/inbox" "$d/outbox"; echo "victim" > "$d/victim.txt"
ln -s "$d/victim.txt" "$d/outbox/LOOP_STATUS.json.tmp"; ln -s "$d/victim.txt" "$d/outbox/LOOP_STATUS.json"
MAILBOX_ROOT="$d" python3 -I "$S" >/dev/null 2>&1
if [ "$(cat "$d/victim.txt")" = "victim" ] && [ ! -L "$d/outbox/LOOP_STATUS.json" ] \
   && [ "$(stat -c %a "$d/outbox/LOOP_STATUS.json")" = "644" ] && [ -z "$(find "$d/outbox" -name '.LOOP_STATUS.*')" ]; then
  pass=$((pass+1)); echo "PASS planted symlinks             -> victim untouched, mirror is a regular 644 file, no temp left"
else
  fail=$((fail+1)); echo "FAIL planted symlinks"
fi
rm -rf "$d"
# A FIFO planted at the mirror path must not hang the validator.
d=$(mktemp -d); mkdir -p "$d/inbox" "$d/outbox"; mkfifo "$d/outbox/LOOP_STATUS.json"
if timeout 10 env MAILBOX_ROOT="$d" python3 -I "$S" >/dev/null 2>&1 && [ -f "$d/outbox/LOOP_STATUS.json" ] && [ ! -p "$d/outbox/LOOP_STATUS.json" ]; then
  pass=$((pass+1)); echo "PASS planted FIFO                 -> no hang, replaced by a regular mirror file"
else
  fail=$((fail+1)); echo "FAIL planted FIFO"
fi
rm -rf "$d"
# A FIFO planted at LOOP_ON must not hang the validator and must fail closed.
d=$(mktemp -d); mkdir -p "$d/inbox" "$d/outbox"; mkfifo "$d/LOOP_ON"
out=$(timeout 10 env MAILBOX_ROOT="$d" python3 -I "$S" 2>&1)
if [[ "$out" == "OFF missing"* ]]; then
  pass=$((pass+1)); echo "PASS FIFO at LOOP_ON              -> $out"
else
  fail=$((fail+1)); echo "FAIL FIFO at LOOP_ON ($out)"
fi
rm -rf "$d"
# An oversize LOOP_ON (> 65536 bytes) must fail closed as malformed.
d=$(mktemp -d); mkdir -p "$d/inbox" "$d/outbox"
head -c 65537 /dev/zero | tr '\0' 'a' > "$d/LOOP_ON"
out=$(MAILBOX_ROOT="$d" python3 -I "$S" 2>&1)
if [[ "$out" == "OFF malformed"* ]]; then
  pass=$((pass+1)); echo "PASS oversize LOOP_ON             -> $out"
else
  fail=$((fail+1)); echo "FAIL oversize LOOP_ON ($out)"
fi
rm -rf "$d"
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
