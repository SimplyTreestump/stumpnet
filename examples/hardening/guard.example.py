#!/usr/bin/env python3
"""Example PreToolUse execution guard for an isolated worker container.

Install as a root-owned file outside the worker's writable workspace (see
examples/hardening/README.md). This script reads one JSON tool-call payload on
stdin and prints a JSON hook decision only when denying or asking for review.
Exiting 0 with no output allows the action.

Environment:
  GUARD_WORK_DIR   Allowed writable workspace prefix (default: /work).
"""
import json
import os
import re
import sys

WORK_DIR = os.path.realpath(os.environ.get("GUARD_WORK_DIR", "/work"))

DENY_CMD_PATTERNS = [
    (re.compile(r"(^|[;&|]\s*)(pkill|killall)\b"), "kill only by a verified process id"),
    (re.compile(r"(^|[;&|]\s*)(sudo|su)\b"), "privilege escalation commands are blocked"),
    (re.compile(r"(^|[;&|]\s*)docker\b"), "container management from inside the worker is blocked"),
    (re.compile(r"\bgit\s+push\b"), "git push requires independent operator action"),
    (re.compile(r"\b(curl|wget)\b[^|]*\|\s*(sh|bash|zsh)\b"), "piping downloads directly to a shell is blocked"),
    (re.compile(r"\brm\s+-[A-Za-z]*r[A-Za-z]*f?\s+(/|/work/?|\.\.?/?|\*)\s*($|[;&|])"), "recursive delete of a root or workspace directory is blocked"),
]

SENSITIVE_PATH_PATTERNS = [
    re.compile(r"(^|/)\.ssh(/|$)"),
    re.compile(r"(^|/)REPLY_SIGNING_KEY\.pem$"),
    re.compile(r"(^|/)REPLY_KEY$"),
    re.compile(r"(^|/)\.stumpnet/"),
    re.compile(r"(^|/)id_(rsa|ed25519|ecdsa)\b"),
]

ASK_CMD_PATTERNS = [
    (re.compile(r"(^|[;&|]\s*)(apt|apt-get|pip|pip3|npm|yarn|pnpm)\s+install\b"), "package installation requires operator confirmation"),
]


def _decision(kind: str, reason: str) -> dict:
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": kind,
            "permissionDecisionReason": f"guard.example.py: {reason}",
        }
    }


def _touches_sensitive_path(text: str) -> bool:
    return any(p.search(text) for p in SENSITIVE_PATH_PATTERNS)


def _is_outside_workdir(path: str) -> bool:
    if not path:
        return False
    expanded = os.path.expanduser(path)
    if not os.path.isabs(expanded):
        expanded = os.path.join(WORK_DIR, expanded)
    real = os.path.realpath(expanded)
    if real == "/tmp" or real.startswith("/tmp/"):
        return False
    return not (real == WORK_DIR or real.startswith(WORK_DIR + os.sep))


def evaluate(payload: dict) -> dict | None:
    if not isinstance(payload, dict):
        return _decision("deny", "malformed hook payload")
    tool = payload.get("tool_name", "")
    inp = payload.get("tool_input") or {}
    if not isinstance(inp, dict):
        return _decision("deny", "malformed tool_input")

    if tool == "Bash":
        cmd = str(inp.get("command", ""))
        for pat, reason in DENY_CMD_PATTERNS:
            if pat.search(cmd):
                return _decision("deny", reason)
        if _touches_sensitive_path(cmd):
            return _decision("deny", "access to sensitive keys or credential paths is blocked")
        for pat, reason in ASK_CMD_PATTERNS:
            if pat.search(cmd):
                return _decision("ask", reason)
        return None

    if tool in ("Read", "Write", "Edit", "MultiEdit"):
        path = str(inp.get("file_path") or inp.get("path") or "")
        if _touches_sensitive_path(path):
            return _decision("deny", "access to sensitive keys or credential paths is blocked")
        if tool in ("Write", "Edit", "MultiEdit") and _is_outside_workdir(path):
            return _decision("deny", f"writes outside {WORK_DIR} are blocked")
        return None

    return None


def main() -> int:
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
    except ValueError:
        print(json.dumps(_decision("deny", "invalid JSON on stdin")))
        return 0
    out = evaluate(payload)
    if out is not None:
        print(json.dumps(out))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
