#!/usr/bin/env python3
# stumpnet: worker-side LOOP_ON validator and LOOP_STATUS.json mirror.
# Setup: docs/GUIDE.md Step 6 (toggle: Step 10). Settings: README.md, "Script settings".
"""Validate root LOOP_ON (not mounted, not synced) and mirror to outbox/LOOP_STATUS.json.
Prints 'ON <loop_id> <max_hops> <expires_at>' or 'OFF <reason>'. Fail-closed."""
import datetime as dt
import json
import os
import re
import stat
import tempfile

# Mailbox root: $MAILBOX_ROOT if set, otherwise the directory this script lives in
# (the guide places loop_state.py at the mailbox root).
MAILBOX_ROOT = os.environ.get("MAILBOX_ROOT") or os.path.dirname(os.path.abspath(__file__))


MAX_LOOP_ON = 65536


def evaluate_state(root: str = MAILBOX_ROOT) -> dict:
    path = os.path.join(root, "LOOP_ON")
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return {"on": False, "reason": "missing"}
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return {"on": False, "reason": "missing"}
        if st.st_size > MAX_LOOP_ON:
            return {"on": False, "reason": "malformed"}
        raw = os.read(fd, MAX_LOOP_ON + 1)
        made = dt.datetime.fromtimestamp(st.st_mtime, dt.timezone.utc)
    except OSError:
        return {"on": False, "reason": "missing"}
    finally:
        os.close(fd)
    if len(raw) > MAX_LOOP_ON:
        return {"on": False, "reason": "malformed"}
    try:
        data = json.loads(raw.decode("utf-8"))  # Rejects UTF-8 BOM, bad UTF-8 and invalid JSON
        if not isinstance(data, dict):
            raise ValueError("not an object")
        if data.get("enabled") is not True:
            return {"on": False, "reason": "disabled"}
        lid = data["loop_id"]
        hops = data["max_hops"]
        topic = data.get("topic", "")
        if not (isinstance(lid, str) and re.fullmatch(r"[A-Za-z0-9_-]{3,40}", lid)):
            raise ValueError("invalid loop_id")
        if not (type(hops) is int and 1 <= hops <= 6):
            raise ValueError("invalid max_hops")
        if not (isinstance(topic, str) and len(topic) <= 200):
            raise ValueError("invalid topic")
        exp = dt.datetime.fromisoformat(data["expires_at"].replace("Z", "+00:00"))
        if exp.tzinfo is None:
            raise ValueError("naive expires_at")
        now = dt.datetime.now(dt.timezone.utc)
        if exp > made + dt.timedelta(minutes=60):
            return {"on": False, "reason": "ttl_over_60min"}
        if now >= exp:
            return {"on": False, "reason": "expired", "loop_id": lid}
        return {
            "on": True,
            "loop_id": lid,
            "max_hops": hops,
            "expires_at": data["expires_at"],
            "topic": topic,
        }
    except Exception:
        return {"on": False, "reason": "malformed"}


def write_mirror(state: dict, root: str = MAILBOX_ROOT) -> None:
    """Atomically mirror state to outbox/LOOP_STATUS.json (advisory only)."""
    mirror = os.path.join(root, "outbox", "LOOP_STATUS.json")
    payload = json.dumps(
        {
            **state,
            "authoritative": False,
            "note": "advisory mirror; worker enforces root LOOP_ON only",
        },
        indent=2,
    )
    # Read the current mirror without following a symlink or blocking on a FIFO a
    # synced-folder writer may have planted, and read at most 64 KiB.
    existing = None
    try:
        rfd = os.open(mirror, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            if stat.S_ISREG(os.fstat(rfd).st_mode):
                existing = os.read(rfd, 65536).decode("utf-8", "replace")
        finally:
            os.close(rfd)
    except OSError:
        existing = None

    if existing != payload:
        # outbox/ can be written by cloud sync, so never open a fixed temp name there:
        # mkstemp creates a new file exclusively (a planted symlink cannot redirect the
        # write), and os.replace swaps the directory entry without following a symlink.
        fd, tmp = tempfile.mkstemp(prefix=".LOOP_STATUS.", suffix=".tmp", dir=os.path.dirname(mirror))
        try:
            os.fchmod(fd, 0o644)  # the orchestrator reads the mirror as another user
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(payload)
            os.replace(tmp, mirror)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise


def main() -> None:
    state = evaluate_state()
    write_mirror(state)
    if state["on"]:
        print(f"ON {state['loop_id']} {state['max_hops']} {state['expires_at']}")
    else:
        print(f"OFF {state['reason']}")


if __name__ == "__main__":
    main()
