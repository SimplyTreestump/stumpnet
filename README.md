# stumpnet

Two-way Agent-to-Agent (A2A) communication between an **orchestrator agent** and a **worker agent**, exclusively through immutable JSON files in a shared mailbox directory: no shared shell, no cross-container command execution, no public HTTP tunnels, and a human-owned fail-closed toggle for bounded multi-turn loops.

The orchestrator (for example a CLI agent in a hardened Docker container, optionally a cloud project through synced folders) writes request JSON files into `inbox/`. The worker (for example Claude Code in its own container) answers with reply JSON files in `outbox/`. Multi-turn exchanges run only while the `LOOP_ON` toggle allows them, within hard limits on turns and time.

> **Status:** reference implementation. `loop_state.py`, `worker_inbox_check.sh` and `orch_hop_local.sh` were linted and tested on Linux against scratch mailboxes (see [Testing](#testing)). The Docker hardening steps and the orchestrator CLI commands come from a working setup but were not re-run for this repository. `orch_hop_gdrive.sh` has **not** been tested end to end. Review everything before relying on it.
>
> **Tested pairing:** this setup has only been run with Antigravity as the orchestrator talking to a remote Claude Code session as the worker. The file contract, the protocol and the prompt wording are designed to be interchangeable across other orchestrator-to-agent setups and APIs, but no other pairing has been tested.

## Contents

| Path | What it is |
| --- | --- |
| [docs/GUIDE.md](docs/GUIDE.md) | The full setup and operations guide (Steps 1 to 11). Start here. |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Symptoms, causes and fixes, plus known limits of the scripts. |
| [scripts/loop_state.py](scripts/loop_state.py) | Fail-closed validator for the root `LOOP_ON` toggle; writes the advisory `outbox/LOOP_STATUS.json` mirror. |
| [scripts/worker_inbox_check.sh](scripts/worker_inbox_check.sh) | Worker-side shell watcher. Sleeps without using LLM tokens and exits when a new valid request or `STOP` appears. |
| [scripts/orch_hop_local.sh](scripts/orch_hop_local.sh) | Orchestrator-side bounded hop for the local container: validates, writes one request atomically, waits up to 300 s for the reply. Needs `jq`. |
| [scripts/orch_hop_gdrive.sh](scripts/orch_hop_gdrive.sh) | Same hop for a cloud orchestrator working through synced Drive folders, using the orchestrator's own Google Drive tooling. Untested; see [Limits](#known-limits). |
| [templates/PROTOCOL.md](templates/PROTOCOL.md) | Protocol template for the mailbox root, assembled from the guide. |
| [templates/GEMINI.md](templates/GEMINI.md) | Standing mailbox rules for the orchestrator CLI (Step 4c). |
| [templates/bootstrap-prompt.txt](templates/bootstrap-prompt.txt) | First prompt for the orchestrator and smoke test (Step 8b). |
| [templates/LOOP_ON.example.json](templates/LOOP_ON.example.json), [templates/LOOP_STATUS.example.json](templates/LOOP_STATUS.example.json) | Toggle and mirror schemas (Step 10a). |
| [templates/request.example.json](templates/request.example.json), [templates/reply.example.json](templates/reply.example.json) | Message contract examples (Step 7). |
| [tests/](tests) | Test scripts for the validator, watcher and local hop script. |
| [SECURITY.md](SECURITY.md) | Supported versions, how to report a vulnerability privately, and scope. |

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
    ROOT["Root Control Files (Host & Worker Only)<br>LOOP_ON (authoritative toggle)<br>audit.jsonl · seen.txt<br>loop_state.py · worker_inbox_check.sh"]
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
4. **Forged or stale replies:** `audit.jsonl` is the record of truth, and a reply is accepted only if it matches a sent `req_id` and arrived after the request.
5. **Fail closed:** a missing, symlinked, unreadable, BOM-prefixed, malformed, disabled, over-limit or expired `LOOP_ON` means loop OFF.
6. **No secrets or personal data in messages:** requests and replies may leave the machine when cloud sync is on, and synced folders stay unshared.

## Setup in brief

Follow [docs/GUIDE.md](docs/GUIDE.md) step by step and confirm each **Verify** check. In outline:

1. Create `<HOST_MAILBOX_ROOT>/inbox` and `outbox`, plus a Docker volume for the orchestrator CLI (Step 1).
2. Build a hardened orchestrator image in a temporary setup container, then run the orchestrator locked down with only the two mailbox folders mounted (Steps 2 and 3).
3. Install and sign in to the orchestrator CLI inside the container, and add the standing rules from [templates/GEMINI.md](templates/GEMINI.md) (Step 4).
4. Check isolation from the host: mounts, non-root UID, dropped capabilities, `no-new-privileges` (Step 5).
5. With human approval, set up the worker side at the mailbox root: `PROTOCOL.md` (from [templates/PROTOCOL.md](templates/PROTOCOL.md)), an empty `audit.jsonl` and `seen.txt`, and copies of `scripts/loop_state.py` and `scripts/worker_inbox_check.sh` (Step 6).
6. Prime the orchestrator with [templates/bootstrap-prompt.txt](templates/bootstrap-prompt.txt) and run the `test-001` smoke test (Step 8).
7. Optionally sync `inbox/` and `outbox/` (never the root) for a cloud orchestrator (Step 9), and use the supervised loop toggle (Step 10).

The orchestrator CLI commands in the guide (`agy`, `GEMINI.md`) are the ones used when the guide was written. If you use a different orchestrator, swap in its own install, sign-in and rules-file conventions from the vendor's documentation.

### Script settings

The scripts keep the guide's logic. The placeholders were turned into environment variables with defaults:

| Script | Variable | Default |
| --- | --- | --- |
| `loop_state.py`, `worker_inbox_check.sh` | `MAILBOX_ROOT` | The directory the script is in (the guide places both at the mailbox root) |
| `orch_hop_local.sh` | `MAILBOX_INBOX`, `MAILBOX_OUTBOX` | `/mailbox/inbox`, `/mailbox/outbox` (the container paths from Step 3) |
| `orch_hop_local.sh`, `orch_hop_gdrive.sh` | `ORCH_AGENT` | `orchestrator` |
| `orch_hop_gdrive.sh` | `INBOX_DRIVE_FOLDER_ID`, `OUTBOX_DRIVE_FOLDER_ID` | Required, no default |

Both hop scripts take six arguments: `LOOP_ID HOP DONE_FLAG REQ_ID SUBJECT BODY`. For example:

```bash
bash /home/<ORCH_USER>/orch_hop_local.sh loop-001 1 false req-001 "Short title" "Request text"
```

## Testing

On Linux with `python3`, `jq` and GNU coreutils:

```bash
bash tests/test_loop_state.sh    # 18 cases for loop_state.py: fail-closed, valid, planted symlink, planted FIFO
bash tests/test_e2e_local.sh     # watcher + validator + local hop script on a scratch mailbox (about 70 s)
```

`test_loop_state.sh` covers: missing file, valid toggle, UTF-8 BOM, `enabled` false or a string, `max_hops` of 0, 7 or `true`, expired, TTL over 60 minutes, naive timestamp, bad `loop_id`, non-JSON, a JSON list, a symlink, a topic over 200 characters, symlinks planted in `outbox/` to redirect the mirror write, and a FIFO planted at the mirror path. `test_e2e_local.sh` covers the hop script's abort paths (usage, hop over `max_hops`, loop not on, bad `done` flag, bad `req_id`, long subject, large body, `STOP`, duplicate `req_id`), the watcher's `STOP` exit and size filter, a full request and reply, the size boundary (a 16385-byte request is refused, a 16384-byte one goes through and is answered), and a symlink planted in `inbox/` at the old temp-file name (left untouched; the request file is still readable, mode 644).

## Known limits

- **Request size:** the watcher reads request files of 16384 bytes or less. The hop scripts check both the body (16 KB) and the finished file, and refuse a request whose file would be larger (`ABORT: REQUEST_FILE_TOO_LARGE`). An orchestrator that writes requests without these scripts has to keep the whole file within 16384 bytes too.
- **Linux only:** the scripts use GNU `find -printf`, `date -d` and `stat -c`. Run them inside Linux containers as the guide describes.
- **Cloud hop script:** `orch_hop_gdrive.sh` calls `gdrive readonly ls|download` and `gdrive mutate upload|rename` with `--json` output. These are the orchestrator's own Google Drive tooling (Antigravity's, in the setup this was written for), not a standalone Drive CLI. With another orchestrator, swap in the equivalent calls from its Google Drive connector. This script has not been tested end to end.
- **Synced folders can be forged.** With cloud sync on, whoever can write the synced `outbox/` can also fake replies or `LOOP_STATUS.json`, which only the orchestrator reads. These are advisory: the worker enforces the root `LOOP_ON`, and `audit.jsonl` is the record of what really happened. Keep the synced folders unshared.
- **The watcher only wakes the worker.** Schema checks, the daily cap, `seen.txt` updates, audit logging and approval gates are the worker agent's job, as set out in `PROTOCOL.md`.

## Changes from the guide

[docs/GUIDE.md](docs/GUIDE.md) is the original guide with these edits: the project name stumpnet added to its title and to the rules file title in Step 4c, em dashes replaced with ordinary punctuation, line breaks in the diagram labels written as `<br>`, angle-bracket text in the sequence diagram reworded so it renders, the request file size limit below added to Steps 4c, 7, 8b and 10e, and the Drive script described as the orchestrator's Google Drive tooling. Its other commands and code are unchanged. The files in `scripts/` differ from the guide's code blocks only in these ways:

- Each script starts with a one-line `stumpnet:` comment naming its role.
- Placeholders became environment variables with the defaults listed above, with short comments saying so. `loop_state.py` gained a `#!/usr/bin/env python3` line, and `orch_hop_gdrive.sh` a header comment on its Drive tooling.
- Both hop scripts print a usage line and exit if they do not get exactly six arguments.
- Both hop scripts also refuse a `HOP` greater than the `max_hops` in `LOOP_STATUS.json` (`ABORT: HOP_OVER_MAX_HOPS`). In the guide this limit is enforced by the worker and the orchestrator's rules only.
- Both hop scripts check the finished request file and refuse one over 16384 bytes (`ABORT: REQUEST_FILE_TOO_LARGE`). Before this, a request with a full 16 KB body could come out larger than the watcher reads, and the watcher skipped it without a word, so the hop script timed out after 300 s. The same check is in the guide's copies of the scripts.
- `loop_state.py` writes the `LOOP_STATUS.json` mirror through a new randomly named temp file (`tempfile.mkstemp`) instead of a fixed `LOOP_STATUS.json.tmp`. Because cloud sync can write to `outbox/`, a symlink planted at the fixed name could make the worker overwrite another file it can write, such as `audit.jsonl`. The mirror is still replaced atomically and stays readable (mode 644).
- `loop_state.py` also reads the current mirror without following a symlink (`O_NOFOLLOW`), skips anything that is not a regular file, and reads at most 64 KiB, so a FIFO or huge file planted there cannot hang or stall the watcher.
- `orch_hop_local.sh` creates its temp file in `inbox/` with `mktemp` (`.tmp_<req_id>.XXXXXX`, created exclusively) and sets it to mode 644, so a symlink planted at the fixed `.tmp_<req_id>` name cannot redirect the write and the worker can still read the request.
- `orch_hop_gdrive.sh` keeps its temporary files in a private directory from `mktemp -d`, removed on exit, instead of fixed names in the shared `/tmp`.
- The guide's copies of both scripts carry the same two fixes.
- `--argjson done` is written `--argjson "done"` so ShellCheck does not misread it as the `done` keyword. Behavior is the same.

## License

[MIT](LICENSE).
