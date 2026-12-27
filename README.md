# stumpnet

Two-way Agent-to-Agent (A2A) communication between an **orchestrator agent** and a **worker agent**, exclusively through immutable JSON files in a shared mailbox directory: no shared shell, no cross-container command execution, no public HTTP tunnels, and a human-owned fail-closed toggle for bounded multi-turn loops.

The orchestrator (for example a CLI agent in a hardened Docker container, optionally a cloud project through synced folders) writes request JSON files into `inbox/`. The worker (for example Claude Code in its own container) answers with reply JSON files in `outbox/`. Multi-turn exchanges run only while the `LOOP_ON` toggle allows them, within hard limits on turns and time.

> **Status:** reference implementation. Every script is linted and tested on Linux against scratch mailboxes, and the tests run on each push (see [Testing](#testing)). The Docker hardening steps and the orchestrator CLI commands come from a working setup but were not re-run for this repository. `orch_hop_gdrive.sh` is tested only against a local stand-in for the Drive tooling, not against real Google Drive. Review everything before relying on it.
>
> **Tested pairing:** this setup has only been run with Antigravity as the orchestrator talking to a remote Claude Code session as the worker. The file contract, the protocol and the prompt wording are designed to be interchangeable across other orchestrator-to-agent setups and APIs, but no other pairing has been tested.

## Quick start: see it work in seconds

No Docker and no AI agents needed, just Linux (or WSL) with `python3` and `jq`:

```bash
git clone https://github.com/SimplyTreestump/stumpnet && cd stumpnet
bash demo/run_demo.sh            # a 2-hop supervised loop on a scratch mailbox
bash demo/run_demo.sh --ed25519  # the same with Ed25519 signed replies + require-signed (needs openssl)
bash demo/run_demo.sh --signed   # the same with legacy HMAC-SHA256 signed replies (needs openssl)
```

The demo turns the loop on, sends two requests with the orchestrator hop script, wakes the worker with the watcher, answers with the reference worker script (standing in for the worker agent), and shows the loop turning itself off and the audit log. For the real two-agent setup, follow [docs/GUIDE.md](docs/GUIDE.md).

## Contents

| Path | What it is |
| --- | --- |
| [docs/GUIDE.md](docs/GUIDE.md) | The full setup and operations guide (Steps 1 to 11). Start here for a real setup. |
| [docs/signing.md](docs/signing.md) | Signed replies: asymmetric Ed25519 (recommended), legacy HMAC-SHA256, and fail-closed `STUMPNET_REQUIRE_SIGNED=1`. |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Symptoms, causes and fixes for setup, the scripts and signed replies. |
| [demo/run_demo.sh](demo/run_demo.sh) | One-command local demo. |
| [scripts/loop_state.py](scripts/loop_state.py) | Fail-closed validator for the root `LOOP_ON` toggle; writes the advisory `outbox/LOOP_STATUS.json` mirror. |
| [scripts/worker_inbox_check.sh](scripts/worker_inbox_check.sh) | Worker-side shell watcher. Sleeps without using LLM tokens and exits when a new valid request or `STOP` appears. |
| [scripts/worker_respond.py](scripts/worker_respond.py) | Reference worker script: checks a request, then writes its reply, `audit.jsonl` lines and `seen.txt`, enforces the daily cap and loop rules, and signs replies when a key is set. The worker agent only decides the status and writes the reply text. |
| [scripts/orch_hop_local.sh](scripts/orch_hop_local.sh) | Orchestrator-side bounded hop for the local container: validates, writes one request atomically, waits up to 300 s for the reply. Needs `jq` (and `openssl` + `base64` for Ed25519 signed replies). |
| [scripts/orch_hop_gdrive.sh](scripts/orch_hop_gdrive.sh) | Same hop for a cloud orchestrator working through synced Drive folders, using the orchestrator's own Google Drive tooling. See [Known limits](#known-limits). |
| [templates/](templates) | `PROTOCOL.md` for the mailbox root, `GEMINI.md` standing rules (Step 4c), the bootstrap prompt (Step 8b), and example toggle, mirror, request and reply files. |
| [examples/hardening/](examples/hardening/README.md) | Optional Layer A/B/C hardening templates: execution guard hook, managed settings, Squid egress allowlist config, and container resource limits. |
| [tests/](tests) | Test scripts; `bash tests/run_all.sh` runs them all. |
| [.github/](.github) | The test workflow that runs on every push, and the Dependabot configuration that keeps its one Action up to date. |
| [SECURITY.md](SECURITY.md) | Supported versions, security model, deployment policy, how to report a vulnerability privately, and scope. |

## Architecture

```mermaid
flowchart LR
  subgraph Cloud["Optional: Cloud Orchestrator (Step 9)"]
    CloudOrch["Cloud Project Agent<br>(Storage plugin + mailbox skill)"]
  end

  subgraph Docker["Isolated Container: orch-mailbox"]
    Orch["Orchestrator CLI<br>non-root user<br>--cap-drop ALL<br>no-new-privileges"]
  end

  subgraph Host["Host PC: HOST_MAILBOX_ROOT"]
    INBOX["inbox/<br>(request JSONs + STOP)"]
    OUTBOX["outbox/<br>(reply JSONs + PROTOCOL.md<br>+ LOOP_STATUS.json mirror)"]
    ROOT["Root Control Files (Host & Worker Only)<br>LOOP_ON (authoritative toggle)<br>audit.jsonl · seen.txt<br>loop_state.py · worker_inbox_check.sh<br>worker_respond.py"]
  end

  subgraph WorkerBox["Worker Container"]
    Worker["Worker Agent (Claude Code)<br>Watcher: 15s ON / 60s OFF"]
  end

  Orch -- "RW (/mailbox/inbox)" --> INBOX
  OUTBOX -- "RO (/mailbox/outbox:ro)" --> Orch
  CloudOrch <-- "Sync inbox/ ONLY" --> INBOX
  OUTBOX -- "Sync outbox/ ONLY" --> CloudOrch
  INBOX --> Worker
  Worker --> OUTBOX
  Worker <--> ROOT
```

The orchestrator can write only to `inbox/` and read only `outbox/`. The toggle, the audit log and the scripts sit at the mailbox root, which is never mounted into the orchestrator container and never synced to the cloud.

## Guardrails

These six rules are the core of the design. The guide explains each one in full.

1. **Filesystem isolation:** the orchestrator container mounts only `inbox/` (read-write), `outbox/` (read-only) and its own home volume, and runs as a non-root user with `--cap-drop ALL` and `--security-opt no-new-privileges`.
2. **No self-approval:** messages from the orchestrator never count as human approval. Gated actions get `status: "needs_human_approval"` and nothing is done.
3. **Unreachable toggle:** `LOOP_ON` lives at the unmounted, unsynced root, so neither the orchestrator nor a cloud writer can turn on or extend its own loop. `outbox/LOOP_STATUS.json` is only an advisory mirror.
4. **Forged or stale replies:** `audit.jsonl` is the record of truth, and a reply is accepted only if it matches a sent `req_id` and arrived after the request. Optional [signed replies](docs/signing.md) also stop anyone who can write to `outbox/` from faking one.
5. **Fail closed:** a missing, symlinked, unreadable, BOM-prefixed, malformed, disabled, over-limit or expired `LOOP_ON` means loop OFF.
6. **No secrets or personal data in messages:** requests and replies may leave the machine when cloud sync is on, and synced folders stay unshared.

## Setup in brief

Follow [docs/GUIDE.md](docs/GUIDE.md) step by step and confirm each **Verify** check. In outline:

1. Create `<HOST_MAILBOX_ROOT>/inbox` and `outbox`, plus a Docker volume for the orchestrator CLI (Step 1).
2. Build a hardened orchestrator image in a temporary setup container, then run the orchestrator locked down with only the two mailbox folders mounted (Steps 2 and 3).
3. Install and sign in to the orchestrator CLI inside the container, and add the standing rules from [templates/GEMINI.md](templates/GEMINI.md) (Step 4).
4. Check isolation from the host: mounts, non-root UID, dropped capabilities, `no-new-privileges` (Step 5).
5. With human approval, set up the worker side at the mailbox root: `PROTOCOL.md` (from [templates/PROTOCOL.md](templates/PROTOCOL.md)), an empty `audit.jsonl` and `seen.txt`, and copies of `scripts/loop_state.py`, `scripts/worker_inbox_check.sh` and `scripts/worker_respond.py` (Step 6).
6. Prime the orchestrator with [templates/bootstrap-prompt.txt](templates/bootstrap-prompt.txt) and run the `test-001` smoke test (Step 8).
7. Optionally sync `inbox/` and `outbox/` (never the root) for a cloud orchestrator (Step 9), use the supervised loop toggle (Step 10), and turn on [signed replies](docs/signing.md) (Step 10g).

The orchestrator CLI commands in the guide (`agy`, `GEMINI.md`) are the ones used when the guide was written. If you use a different orchestrator, swap in its own install, sign-in and rules-file conventions from the vendor's documentation.

### Script settings

All settings are environment variables with defaults that match the guide:

| Script | Variable | Default |
| --- | --- | --- |
| `loop_state.py`, `worker_inbox_check.sh`, `worker_respond.py` | `MAILBOX_ROOT` | The directory the script is in (the guide places them at the mailbox root) |
| `worker_inbox_check.sh` | `WATCH_ON_S`, `WATCH_OFF_S` | `15`, `60` (seconds between checks with the loop on or off) |
| `worker_respond.py` | `DAILY_CAP`, `WORKER_AGENT` | `10`, `worker` |
| `worker_respond.py` | `STUMPNET_AUDIT_LOG` | `<MAILBOX_ROOT>/audit.jsonl` (point outside the writable mailbox root where possible) |
| `worker_respond.py` | `STUMPNET_WORKER_SIGNING_KEY_FILE` | `<MAILBOX_ROOT>/REPLY_SIGNING_KEY.pem` (Ed25519 private key, recommended; off when absent unless explicitly set or `STUMPNET_REQUIRE_SIGNED=1`) |
| `worker_respond.py` | `STUMPNET_WORKER_REPLY_KEY_FILE` | `<MAILBOX_ROOT>/REPLY_KEY` (legacy HMAC-SHA256; cannot be combined with Ed25519) |
| `worker_respond.py`, both hop scripts | `STUMPNET_REQUIRE_SIGNED` | `0` (set to `1` to fail closed without a signing key) |
| `orch_hop_local.sh` | `MAILBOX_INBOX`, `MAILBOX_OUTBOX` | `/mailbox/inbox`, `/mailbox/outbox` (the container paths from Step 3) |
| both hop scripts | `ORCH_AGENT` | `orchestrator` |
| both hop scripts | `HOP_POLL_S`, `HOP_TIMEOUT_S` | `20`, `300` (the timeout cannot be raised above 300) |
| both hop scripts | `STUMPNET_REPLY_PUBKEY_FILE` | `~/.stumpnet/reply.pub.pem` (Ed25519 public key, recommended; non-group/world-writable) |
| both hop scripts | `STUMPNET_REPLY_KEY_FILE` | `~/.stumpnet/reply.key` (legacy HMAC-SHA256; cannot be combined with Ed25519) |
| `orch_hop_gdrive.sh` | `INBOX_DRIVE_FOLDER_ID`, `OUTBOX_DRIVE_FOLDER_ID` | Required, no default |

Both hop scripts take six arguments: `LOOP_ID HOP DONE_FLAG REQ_ID SUBJECT BODY`. For example:

```bash
bash /home/<ORCH_USER>/orch_hop_local.sh loop-001 1 false req-001 "Short title" "Request text"
```

The worker side, with the reference script:

```bash
bash worker_inbox_check.sh                                   # wait for NEW_REQUEST <file>
python3 -I worker_respond.py read <file>                     # checked request as JSON
python3 -I worker_respond.py reply <file> --status ok --body "Reply text"
```

## Testing

On Linux with `python3`, `jq`, `openssl` and GNU coreutils, `bash tests/run_all.sh` runs everything (about a minute). The same tests, ShellCheck and all three demo runs run on every push in GitHub Actions.

| Test | Checks |
| --- | --- |
| `test_loop_state.sh` (20) | Every fail-closed case for `LOOP_ON` (missing, BOM, disabled, bad `max_hops`, expired, TTL over 60 minutes, naive time, bad `loop_id`, not JSON, symlink, FIFO, oversize, long topic), a valid toggle, and symlinks or a FIFO planted in `outbox/` against the mirror. |
| `test_worker_respond.sh` (29) | Reply contract and bookkeeping, refusals (wrong `req_id`, BOM, oversize, symlink, bad name, bad hop), no second reply, `STOP`, the daily cap, strict hop progression (`hop_out_of_order`), `STUMPNET_AUDIT_LOG`, `STUMPNET_REQUIRE_SIGNED=1`, explicit key overrides, and a full loop that turns itself off. |
| `test_e2e_local.sh` (30) | Every refusal of the local hop script with its exit code (including broken-symlink `STOP`, malformed `LOOP_STATUS.json`, empty expiry, explicit missing key), the watcher, a full request and reply, unsigned `req_id` mismatch rejection, the 16384-byte size boundary, a planted temp-name symlink, and the timeout. |
| `test_signing.sh` (21) | Signing off, HMAC-SHA256 suite (valid, tampered, wrong key, missing stamp, forged reply skipped, replayed reply rejected, unsafe key files), and Ed25519 suite (valid, tampered, wrong key, missing sig, HMAC rejected under Ed25519, forged reply skipped, `SIGNING_REQUIRED`, `AMBIGUOUS_SIGNING_CONFIG`, pubkey perms `0644`/`0666`). |
| `test_gdrive_hop.sh` (8) | `orch_hop_gdrive.sh` against a local stand-in for the Drive tooling: unsigned, HMAC signed, Ed25519 signed, `SIGNING_REQUIRED`, forged reply reporting (`IGNORED_UNVERIFIED_REPLY`), `STOP`, missing explicit key, and malformed `LOOP_STATUS.json`. |
| `test_hardening_guard.sh` (10) | Smoke tests for `examples/hardening/guard.example.py` (blocks `pkill`, `sudo`, `docker`, `git push`, piped downloads, sensitive key paths, writes outside `<WORK_DIR>`; asks for package installs; allows safe reads/writes). |

## Known limits

- **Communication vs execution boundary:** stumpnet controls the mailbox protocol, not what an agent can execute with its OS permissions. Pair it with independent container limits, egress allowlisting, and execution guards ([`examples/hardening/`](examples/hardening/README.md)).
- **Request size:** the watcher reads request files of 16384 bytes (16 KiB) or less. The hop scripts check both the body (16 KB, that is 16384 bytes) and the finished file, and refuse a request whose file would be larger (`ABORT: REQUEST_FILE_TOO_LARGE`). An orchestrator that writes requests without these scripts has to keep the whole file within 16384 bytes too.
- **Linux only:** the scripts use GNU `find -printf`, `date -d` and `stat -c`. Run them inside Linux containers as the guide describes.
- **Cloud hop script:** `orch_hop_gdrive.sh` calls `gdrive readonly ls|download` and `gdrive mutate upload|rename` with `--json` output. These are the orchestrator's own Google Drive tooling (Antigravity's, in the setup this was written for), not a standalone Drive CLI. With another orchestrator, swap in the equivalent calls from its Google Drive connector. Its tests use a local stand-in, so they check the script's logic, not real Drive behavior.
- **Synced folders can be forged.** With cloud sync on, whoever can write the synced `outbox/` can fake replies or `LOOP_STATUS.json`, which only the orchestrator reads. Avoid cloud sync initially where local isolation suffices; when enabled, use Ed25519 [signed replies](docs/signing.md) with `STUMPNET_REQUIRE_SIGNED=1` and a dedicated unshared cloud account. `LOOP_STATUS.json` stays advisory either way: the worker enforces the root `LOOP_ON`, and `audit.jsonl` is the record of what really happened.
- **Approval gates stay with the agent.** `worker_respond.py` enforces the file contract, the daily cap and the loop rules, but deciding whether a request needs a human is the worker agent's job, as set out in `PROTOCOL.md`.

## Changes from the original guide

The guide no longer repeats the scripts, templates or troubleshooting table. It links to the files in `scripts/` and `templates/` and to [docs/troubleshooting.md](docs/troubleshooting.md), so there is one copy of each. Its other edits: the project name added to its title and rules file, em dashes replaced, diagram labels fixed so they render, the request file size limit added to Steps 4c, 7, 8b and 10e, the Drive script described as the orchestrator's own tooling, `openssl` mentioned in Step 2, the worker script added to Step 6, and Step 10g added for signed replies.

Compared with the code in the original guide, the scripts change in these ways:

- **New files:** `worker_respond.py` (reference worker script), `demo/run_demo.sh`, opt-in [signed replies](docs/signing.md), the test suite, and the GitHub Actions workflow.
- **Settings:** placeholders became environment variables with defaults (see [Script settings](#script-settings)). The watcher's and hop scripts' wait times are now settable; the defaults are the guide's, and the hop timeout cannot go above 300 s.
- **Hop scripts:** a usage line for the wrong number of arguments; refusing a `HOP` above the `max_hops` in `LOOP_STATUS.json` (`ABORT: HOP_OVER_MAX_HOPS`); and refusing a finished request file over 16384 bytes (`ABORT: REQUEST_FILE_TOO_LARGE`). Before that check, a request with a full 16 KB body could come out larger than the watcher reads, so the watcher skipped it and the hop timed out.
- **`loop_state.py`:** split into functions so `worker_respond.py` can reuse it, with the same behavior when run directly. It writes the mirror through a new randomly named temp file (`tempfile.mkstemp`), and reads the old mirror without following symlinks (`O_NOFOLLOW`), regular files only, at most 64 KiB. A symlink planted in `outbox/` could otherwise make the worker overwrite another file it can write, such as `audit.jsonl`, and a planted FIFO could hang the watcher.
- **`orch_hop_local.sh`:** creates its temp file in `inbox/` with `mktemp` (`.tmp_<req_id>.XXXXXX`) and mode 644, so a symlink planted at the fixed name cannot redirect the write.
- **`orch_hop_gdrive.sh`:** keeps its temporary files in a private `mktemp -d` directory, removed on exit, instead of fixed names in the shared `/tmp`.
- **Small fixes:** a one-line `stumpnet:` header in each script, a `#!/usr/bin/env python3` line, quoted temp paths, and `--argjson "done"` so ShellCheck does not misread `done` as a keyword.

## License

[MIT](LICENSE).
