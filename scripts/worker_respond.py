#!/usr/bin/env python3
# stumpnet: reference worker-side request reader and reply writer.
# Setup: docs/GUIDE.md Step 6. Message contract: Step 7. Signed replies: docs/signing.md.
"""Read and validate one mailbox request, then write its reply, so the worker
agent only has to decide the status and write the reply text.

  worker_respond.py read  <request-file-name>
      Validates the request and prints one JSON object:
        {"ok": true, "request": {...}, "mode": "one-shot" | "loop", "loop": {...}}
      or {"ok": false, "reason": "...", "suggested_status": "refused" | "stopped"}.
      Logs a request_read event to audit.jsonl.

  worker_respond.py reply <request-file-name> --status STATUS (--body TEXT | --body-file PATH | --body-file -)
      Writes outbox/<UTC timestamp>_<req_id>.reply.json atomically, logs
      reply_written, adds the request to seen.txt, and ends the loop
      (removes LOOP_ON, logs loop_off) when this reply is the loop's last.

Everything is fail-closed: anything unexpected is refused, never acted on.
The agent still owns the decision and the human-approval gates; this script
only enforces the file contract, the daily cap and the loop rules.

Settings (environment): MAILBOX_ROOT (default: this script's directory),
DAILY_CAP (default 10), WORKER_AGENT (default "worker"),
STUMPNET_AUDIT_LOG (optional path to audit JSONL; defaults to
<MAILBOX_ROOT>/audit.jsonl),
STUMPNET_WORKER_SIGNING_KEY_FILE (optional path to Ed25519 private key PEM;
defaults to <MAILBOX_ROOT>/REPLY_SIGNING_KEY.pem when unset),
STUMPNET_WORKER_REPLY_KEY_FILE (optional path to legacy HMAC signing key;
defaults to <MAILBOX_ROOT>/REPLY_KEY when unset),
STUMPNET_REQUIRE_SIGNED (set to 1 to refuse replying without a signing key).

Opt-in signed replies: if an Ed25519 private key exists (mode 600), every
reply gets a sidecar <reply>.sig holding "ed25519:<base64>". If a legacy
HMAC key exists instead (64 hex characters, mode 600), the sidecar holds
"hmac-sha256:<hex>". Configuring both is refused. See docs/signing.md.
"""
import argparse
import base64
import datetime as dt
import hashlib
import hmac
import importlib.util
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.environ.get("MAILBOX_ROOT") or HERE
AUDIT_LOG = os.environ.get("STUMPNET_AUDIT_LOG") or os.path.join(ROOT, "audit.jsonl")
try:
    DAILY_CAP = int(os.environ.get("DAILY_CAP", "10"))
except ValueError:
    raise SystemExit("DAILY_CAP must be a positive integer")
if DAILY_CAP < 1:
    raise SystemExit("DAILY_CAP must be a positive integer")
WORKER_AGENT = os.environ.get("WORKER_AGENT", "worker")

NAME_RE = re.compile(r"^([0-9]{8}T[0-9]{6}Z)_([A-Za-z0-9_-]{3,40})\.json$")
ID_RE = re.compile(r"^[A-Za-z0-9_-]{3,40}$")
STATUSES = ("ok", "needs_human_approval", "refused", "stopped", "error")
MAX_FILE = 16384
MAX_BODY = 16384
MAX_SUBJECT = 200
MAX_ED25519_KEY = 4096


def _load_loop_state():
    """Import evaluate_state/write_mirror from loop_state.py next to this script."""
    for base in (ROOT, HERE):
        path = os.path.join(base, "loop_state.py")
        if os.path.isfile(path) and not os.path.islink(path):
            spec = importlib.util.spec_from_file_location("stumpnet_loop_state", path)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            return mod
    raise SystemExit("loop_state.py not found next to worker_respond.py or at MAILBOX_ROOT")


def now_utc() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)


def iso(t: dt.datetime) -> str:
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def audit(event: str, **fields) -> None:
    """Append one JSON line to audit.jsonl (no secrets, no bodies)."""
    entry = {"ts": iso(now_utc()), "event": event}
    entry.update({k: v for k, v in fields.items() if v is not None})
    fd = os.open(AUDIT_LOG, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    with os.fdopen(fd, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(entry, sort_keys=True) + "\n")


def _open_readonly_regular(path: str):
    """Open a regular file without following symlinks, or return None if absent."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    except OSError:
        raise SystemExit(f"{os.path.basename(path)} cannot be opened safely (symlink?); refusing to proceed")
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise SystemExit(f"{os.path.basename(path)} is not a regular file; refusing to proceed")
    except BaseException:
        os.close(fd)
        raise
    return os.fdopen(fd, "r", encoding="utf-8")


def _iter_audit():
    fh = _open_readonly_regular(AUDIT_LOG)
    if fh is None:
        return
    with fh:
        for line in fh:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if isinstance(e, dict):
                yield e


def _valid_reads_today() -> set:
    """File names with a valid request_read event in the current UTC day."""
    today = now_utc().strftime("%Y-%m-%d")
    names = set()
    for e in _iter_audit():
        if e.get("event") == "request_read" and e.get("status") == "valid" and str(e.get("ts", "")).startswith(today):
            names.add(e.get("file"))
    return names


def _active_loop_progress(loop_id: str) -> tuple:
    """Return (last_replied_hop, reply_count) for the currently active LOOP_ON."""
    loop_on = os.path.join(ROOT, "LOOP_ON")
    try:
        fd = os.open(loop_on, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return (0, 0)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return (0, 0)
        made = dt.datetime.fromtimestamp(int(st.st_mtime), dt.timezone.utc)
    except OSError:
        return (0, 0)
    finally:
        os.close(fd)
    last_hop = 0
    replied = 0
    for e in _iter_audit():
        if e.get("loop_id") != loop_id:
            continue
        ev = e.get("event")
        if ev in ("loop_on", "loop_off"):
            last_hop = 0
            replied = 0
            continue
        if ev == "reply_written" and type(e.get("hop")) is int:
            try:
                ts = dt.datetime.fromisoformat(str(e.get("ts", "")).replace("Z", "+00:00"))
            except ValueError:
                continue
            if ts.tzinfo is not None and ts >= made:
                replied += 1
                if e["hop"] > last_hop:
                    last_hop = e["hop"]
    return (last_hop, replied)


def seen(name: str) -> bool:
    fh = _open_readonly_regular(os.path.join(ROOT, "seen.txt"))
    if fh is None:
        return False
    with fh:
        return any(line.rstrip("\n") == name for line in fh)


def read_request_file(name: str) -> dict:
    """Open inbox/<name> safely and return the parsed JSON object, or raise ValueError."""
    if not NAME_RE.match(name):
        raise ValueError("bad_name")
    path = os.path.join(ROOT, "inbox", name)
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        raise ValueError("unreadable_or_symlink")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError("not_regular_file")
        if st.st_size > MAX_FILE:
            raise ValueError("file_too_large")
        raw = os.read(fd, MAX_FILE + 1)
    finally:
        os.close(fd)
    if len(raw) > MAX_FILE:
        raise ValueError("file_too_large")
    try:
        data = json.loads(raw.decode("utf-8"))  # strict: a BOM or bad UTF-8 is rejected
    except (UnicodeDecodeError, ValueError):
        raise ValueError("malformed_json")
    if not isinstance(data, dict):
        raise ValueError("malformed_json")
    return data


def validate(name: str, data: dict) -> dict:
    """Check the request contract. Returns the cleaned request or raises ValueError."""
    req_id = data.get("req_id")
    if not (isinstance(req_id, str) and ID_RE.match(req_id)):
        raise ValueError("bad_req_id")
    if NAME_RE.match(name).group(2) != req_id:
        raise ValueError("req_id_does_not_match_file_name")
    for field in ("created_at", "from", "subject", "body"):
        if not isinstance(data.get(field), str):
            raise ValueError(f"missing_{field}")
    try:
        created = dt.datetime.fromisoformat(data["created_at"].replace("Z", "+00:00"))
        if created.tzinfo is None:
            raise ValueError
    except ValueError:
        raise ValueError("bad_created_at")
    if len(data["subject"]) > MAX_SUBJECT:
        raise ValueError("subject_too_long")
    if len(data["body"].encode("utf-8")) > MAX_BODY:
        raise ValueError("body_too_large")
    req = {k: data[k] for k in ("req_id", "created_at", "from", "subject", "body")}
    has_loop = "loop_id" in data or "hop" in data
    if has_loop:
        lid, hop, done = data.get("loop_id"), data.get("hop"), data.get("done", False)
        if not (isinstance(lid, str) and ID_RE.match(lid)):
            raise ValueError("bad_loop_id")
        if not (type(hop) is int and 1 <= hop <= 6):
            raise ValueError("bad_hop")
        if type(done) is not bool:
            raise ValueError("bad_done")
        req.update(loop_id=lid, hop=hop, done=done)
    return req


def loop_mode(req: dict, ls) -> dict:
    """Decide one-shot vs loop from the request and the root LOOP_ON."""
    if "loop_id" not in req:
        return {"mode": "one-shot"}
    state = ls.evaluate_state(ROOT)
    if not state.get("on"):
        return {"mode": "one-shot", "loop_note": f"loop is off ({state.get('reason')}); answering one-shot"}
    if state["loop_id"] != req["loop_id"]:
        return {"mode": "one-shot", "loop_note": "loop_id does not match LOOP_ON; answering one-shot"}
    if req["hop"] > state["max_hops"]:
        return {"mode": "refuse", "reason": "hop_over_max_hops"}
    last_hop, replied = _active_loop_progress(req["loop_id"])
    if replied >= state["max_hops"] or req["hop"] != last_hop + 1:
        return {"mode": "refuse", "reason": "hop_out_of_order"}
    final = req["done"] or req["hop"] >= state["max_hops"]
    return {"mode": "loop", "loop": {"loop_id": req["loop_id"], "hop": req["hop"], "max_hops": state["max_hops"], "final": final}}


def assess(name: str, ls, log: bool) -> dict:
    """Shared by read and reply: everything the reply depends on."""
    if os.path.lexists(os.path.join(ROOT, "inbox", "STOP")):
        result = {"ok": False, "reason": "stop_present", "suggested_status": "stopped"}
    else:
        try:
            req = validate(name, read_request_file(name))
        except ValueError as exc:
            result = {"ok": False, "reason": str(exc), "suggested_status": "refused"}
        else:
            result = {"ok": True, "request": req}
            if seen(name):
                result = {"ok": False, "reason": "already_handled", "suggested_status": "refused", "request": req}
            elif name not in (reads := _valid_reads_today()) and len(reads) >= DAILY_CAP:
                result = {"ok": False, "reason": "daily_cap_reached", "suggested_status": "refused", "request": req}
            else:
                lm = loop_mode(req, ls)
                if lm["mode"] == "refuse":
                    result = {"ok": False, "reason": lm["reason"], "suggested_status": "refused", "request": req}
                else:
                    result.update(lm)
    if log:
        req = result.get("request", {})
        audit("request_read", file=name, status="valid" if result["ok"] else "invalid",
              reason=result.get("reason"), loop_id=req.get("loop_id"), hop=req.get("hop"), done=req.get("done"))
    return result


def _require_signed() -> bool:
    val = os.environ.get("STUMPNET_REQUIRE_SIGNED", "")
    if val in ("", "0"):
        return False
    if val == "1":
        return True
    raise SystemExit("STUMPNET_REQUIRE_SIGNED must be 0 or 1; refusing to reply")


def _write_private(path: str, content: bytes) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as fh:
        fh.write(content)


def reply_key():
    """Opt-in legacy HMAC signing: return key bytes from STUMPNET_WORKER_REPLY_KEY_FILE or <MAILBOX_ROOT>/REPLY_KEY.

    The file holds 64 hex characters (32 random bytes). If STUMPNET_WORKER_REPLY_KEY_FILE
    is explicitly set and missing, or if the key file exists but is a symlink, not a
    regular file, readable by group or others, or malformed, refuse to reply rather
    than silently sending unsigned replies.
    """
    explicit = os.environ.get("STUMPNET_WORKER_REPLY_KEY_FILE", "")
    path = explicit or os.path.join(ROOT, "REPLY_KEY")
    if not os.path.lexists(path):
        if explicit:
            raise SystemExit("STUMPNET_WORKER_REPLY_KEY_FILE is set but does not exist; refusing to reply")
        return None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        raise SystemExit("REPLY_KEY exists but cannot be opened safely (symlink?); refusing to reply")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise SystemExit("REPLY_KEY is not a regular file; refusing to reply")
        if st.st_mode & 0o077:
            raise SystemExit("REPLY_KEY is readable by group or others; run chmod 600 REPLY_KEY")
        text = os.read(fd, 256).decode("ascii", "replace").strip()
    finally:
        os.close(fd)
    if not re.fullmatch(r"[0-9a-fA-F]{64}", text):
        raise SystemExit("REPLY_KEY must hold exactly 64 hex characters; refusing to reply")
    return bytes.fromhex(text)


def reply_signing_key():
    """Opt-in Ed25519 signing: return PEM bytes from STUMPNET_WORKER_SIGNING_KEY_FILE or <MAILBOX_ROOT>/REPLY_SIGNING_KEY.pem."""
    explicit = os.environ.get("STUMPNET_WORKER_SIGNING_KEY_FILE", "")
    path = explicit or os.path.join(ROOT, "REPLY_SIGNING_KEY.pem")
    if not os.path.lexists(path):
        if explicit:
            raise SystemExit("STUMPNET_WORKER_SIGNING_KEY_FILE is set but does not exist; refusing to reply")
        return None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        raise SystemExit("REPLY_SIGNING_KEY.pem exists but cannot be opened safely (symlink?); refusing to reply")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise SystemExit("REPLY_SIGNING_KEY.pem is not a regular file; refusing to reply")
        if st.st_mode & 0o077:
            raise SystemExit("REPLY_SIGNING_KEY.pem is readable by group or others; run chmod 600 REPLY_SIGNING_KEY.pem")
        if st.st_size > MAX_ED25519_KEY:
            raise SystemExit("REPLY_SIGNING_KEY.pem is too large; refusing to reply")
        raw = os.read(fd, MAX_ED25519_KEY + 1)
    finally:
        os.close(fd)
    if len(raw) > MAX_ED25519_KEY:
        raise SystemExit("REPLY_SIGNING_KEY.pem is too large; refusing to reply")
    try:
        text = raw.decode("ascii")
    except UnicodeDecodeError:
        raise SystemExit("REPLY_SIGNING_KEY.pem is malformed; refusing to reply")
    if "-----BEGIN PRIVATE KEY-----" not in text or "-----END PRIVATE KEY-----" not in text:
        raise SystemExit("REPLY_SIGNING_KEY.pem must be a PKCS#8 Ed25519 private key PEM; refusing to reply")
    if not shutil.which("openssl"):
        raise SystemExit("openssl is required for Ed25519 signing; refusing to reply")
    with tempfile.TemporaryDirectory() as td:
        kp = os.path.join(td, "key.pem")
        _write_private(kp, raw)
        proc = subprocess.run(
            ["openssl", "pkey", "-in", kp, "-text_pub", "-noout"],
            capture_output=True,
            timeout=10,
        )
    if proc.returncode != 0 or b"ED25519" not in proc.stdout.upper():
        raise SystemExit("REPLY_SIGNING_KEY.pem is not a valid Ed25519 private key; refusing to reply")
    return raw


def reply_signer():
    """Return ('ed25519', pem_bytes), ('hmac', key_bytes), or None."""
    require_signed = _require_signed()
    ed_explicit = os.environ.get("STUMPNET_WORKER_SIGNING_KEY_FILE", "")
    ed_path = ed_explicit or os.path.join(ROOT, "REPLY_SIGNING_KEY.pem")
    hmac_explicit = os.environ.get("STUMPNET_WORKER_REPLY_KEY_FILE", "")
    hmac_path = hmac_explicit or os.path.join(ROOT, "REPLY_KEY")
    has_ed = bool(ed_explicit or os.path.lexists(ed_path))
    has_hmac = bool(hmac_explicit or os.path.lexists(hmac_path))
    if has_ed and has_hmac:
        raise SystemExit("Both Ed25519 and HMAC signing keys are configured; remove one to avoid ambiguity")
    if has_ed:
        return ("ed25519", reply_signing_key())
    if has_hmac:
        return ("hmac", reply_key())
    if require_signed:
        raise SystemExit("STUMPNET_REQUIRE_SIGNED=1 but no signing key is configured; refusing to reply")
    return None


def _sign_ed25519(key_pem: bytes, data: bytes) -> str:
    with tempfile.TemporaryDirectory() as td:
        kp = os.path.join(td, "key.pem")
        mp = os.path.join(td, "msg.bin")
        sp = os.path.join(td, "sig.bin")
        _write_private(kp, key_pem)
        _write_private(mp, data)
        proc = subprocess.run(
            ["openssl", "pkeyutl", "-sign", "-inkey", kp, "-rawin", "-in", mp, "-out", sp],
            capture_output=True,
            timeout=10,
        )
        if proc.returncode != 0:
            raise SystemExit("Ed25519 signing failed; refusing to reply")
        with open(sp, "rb") as fh:
            sig = fh.read()
    if len(sig) != 64:
        raise SystemExit("Ed25519 signing produced unexpected signature length; refusing to reply")
    return base64.b64encode(sig).decode("ascii")


def _atomic_write(directory: str, final_name: str, data: bytes) -> None:
    fd, tmp = tempfile.mkstemp(prefix=".reply.", suffix=".tmp", dir=directory)
    try:
        os.fchmod(fd, 0o644)
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        os.replace(tmp, os.path.join(directory, final_name))
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def write_reply(name: str, reply: dict, key=None, signer=None) -> str:
    outbox = os.path.join(ROOT, "outbox")
    out_name = f"{now_utc().strftime('%Y%m%dT%H%M%SZ')}_{reply['req_id']}.reply.json"
    data = (json.dumps(reply, indent=2) + "\n").encode("utf-8")
    if signer is None and key is not None:
        signer = ("hmac", key)
    if signer is not None:
        scheme, secret = signer
        # The stamp covers the exact reply bytes (which include req_id). It is
        # written first, so it is already there when the reply appears.
        if scheme == "ed25519":
            sig_b64 = _sign_ed25519(secret, data)
            _atomic_write(outbox, out_name + ".sig", f"ed25519:{sig_b64}\n".encode("ascii"))
        elif scheme == "hmac":
            mac = hmac.new(secret, data, hashlib.sha256).hexdigest()
            _atomic_write(outbox, out_name + ".sig", f"hmac-sha256:{mac}\n".encode("ascii"))
        else:
            raise SystemExit(f"Unsupported signing scheme: {scheme}")
    _atomic_write(outbox, out_name, data)
    return out_name


def cmd_read(args, ls) -> int:
    result = assess(args.file, ls, log=True)
    print(json.dumps(result, indent=2))
    return 0 if result["ok"] else 3


def cmd_reply(args, ls) -> int:
    if args.status not in STATUSES:
        print(f"error: status must be one of {', '.join(STATUSES)}", file=sys.stderr)
        return 2
    if args.body_file == "-":
        body = sys.stdin.read()
    elif args.body_file:
        with open(args.body_file, encoding="utf-8") as fh:
            body = fh.read()
    else:
        body = args.body or ""
    if len(body.encode("utf-8")) > MAX_BODY:
        print("error: reply body is over 16384 bytes", file=sys.stderr)
        return 2
    signer = reply_signer()  # an unusable, ambiguous, or required-but-missing key stops here before anything is written
    m = NAME_RE.match(args.file)
    if not m:
        print("error: not a request file name", file=sys.stderr)
        return 2
    if seen(args.file):
        print("error: this request already has a reply (it is in seen.txt)", file=sys.stderr)
        return 2

    # Log the read if the agent skipped `read`, so the daily cap always counts it.
    result = assess(args.file, ls, log=args.file not in _valid_reads_today())
    status = args.status
    if not result["ok"] and status == "ok":
        status = result["suggested_status"]  # never answer ok to a request that failed the checks
    req = result.get("request", {})
    reply = {
        "req_id": req.get("req_id", m.group(2)),
        "replied_at": iso(now_utc()),
        "from": WORKER_AGENT,
        "status": status,
    }
    loop = result.get("loop") if result.get("mode") == "loop" else None
    ends_loop = False
    if loop:
        ends_loop = loop["final"] or status != "ok"
        reply.update(loop_id=loop["loop_id"], hop=loop["hop"], done=ends_loop)
    if not result["ok"]:
        body = body or f"Request not processed: {result['reason']}."
    reply["body"] = body

    out_name = write_reply(args.file, reply, signer=signer)
    audit("reply_written", file=out_name, status=status, loop_id=reply.get("loop_id"),
          hop=reply.get("hop"), done=reply.get("done"), by=WORKER_AGENT,
          note=None if result["ok"] else result["reason"])
    sfd = os.open(os.path.join(ROOT, "seen.txt"), os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    with os.fdopen(sfd, "a", encoding="utf-8") as fh:
        fh.write(args.file + "\n")
    if ends_loop:
        # Turning the loop off is always allowed; turning it on never is.
        try:
            os.unlink(os.path.join(ROOT, "LOOP_ON"))
        except FileNotFoundError:
            pass
        audit("loop_off", loop_id=loop["loop_id"], by=WORKER_AGENT, reason="final hop" if status == "ok" else f"status {status}")
    ls.write_mirror(ls.evaluate_state(ROOT), ROOT)
    print(json.dumps({"written": out_name, "status": status, "loop_ended": ends_loop}))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="stumpnet reference worker: read a request, write its reply.")
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("read", help="validate a request and print it")
    r.add_argument("file", help="request file name inside inbox/, as printed by worker_inbox_check.sh")
    w = sub.add_parser("reply", help="write the reply for a request")
    w.add_argument("file")
    w.add_argument("--status", required=True, choices=STATUSES)
    g = w.add_mutually_exclusive_group()
    g.add_argument("--body", help="reply text")
    g.add_argument("--body-file", help="read reply text from a file, or - for stdin")
    args = ap.parse_args()
    ls = _load_loop_state()
    return cmd_read(args, ls) if args.cmd == "read" else cmd_reply(args, ls)


if __name__ == "__main__":
    sys.exit(main())
