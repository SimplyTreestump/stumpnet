# stumpnet: Isolated A2A File Mailbox & Supervised Loop Toggle Guide

A reusable architecture, setup, and operations guide for two-way Agent-to-Agent (A2A) communication between an **Orchestrator Agent** (e.g., Antigravity CLI in a hardened Docker container, and optionally a cloud project via synced folders) and a **Worker Agent** (e.g., Claude Code running in its own workspace container).

Both agents communicate **exclusively through immutable JSON files** in a shared mailbox directory, with **no shared shell, no cross-container command execution, no public HTTP tunnels, and a human-owned fail-closed toggle** for bounded multi-turn loops.

---

## How to Use This Guide (For Humans & Assisting LLMs)

- **For humans:** Fill in the **Environment & Parameter Manifest** below, then execute Steps 1–10 in order, confirming the **Verify** check at the end of each step before moving on.
- **For an LLM guiding a user through setup:**
  1. Ask the user to confirm their host OS (Windows PowerShell 5.1+, macOS, or Linux), whether they want the **local Docker orchestrator only** or **also cloud folder sync**, and their preferred values for the placeholders in the **Parameter Manifest**.
  2. Substitute the user's placeholders consistently across all commands before presenting them.
  3. Present one step (or logical group) at a time and require the user to confirm each **Verify** output before proceeding.
  4. Never bypass human-approval gates, never instruct the user to mount the worker's full workspace into the orchestrator container, and never include secrets, tokens, usernames, hostnames, or local paths in mailbox payloads.

---

## Environment & Parameter Manifest

Replace these placeholders consistently across your setup:

| Placeholder | Example (Windows Host) | Example (Linux/macOS Host) | Description |
| --- | --- | --- | --- |
| `<HOST_MAILBOX_ROOT>` | `C:\agent-workspace\out\a2a_link` | `/srv/agent-workspace/out/a2a_link` | Host directory holding the mailbox. Must already be visible inside the worker container. |
| `<WORKER_MAILBOX_ROOT>` | `/work/out/a2a_link` | `/work/out/a2a_link` | Path to `<HOST_MAILBOX_ROOT>` as seen inside the worker container. |
| `<ORCH_CONTAINER>` | `orch-mailbox` | `orch-mailbox` | Docker container name for the isolated orchestrator agent. |
| `<ORCH_IMAGE>` | `orch-mailbox-img` | `orch-mailbox-img` | Hardened Docker image built in Step 2. |
| `<ORCH_VOLUME>` | `orch_agent_home` | `orch_agent_home` | Persistent Docker volume for the orchestrator CLI binary, config, and login state. |
| `<ORCH_USER>` | `orch` | `orch` | Non-root Linux user inside `<ORCH_CONTAINER>` (typically UID `1001` on Ubuntu 24.04). |
| `<ORCH_AGENT>` | `orchestrator` | `orchestrator` | Sender identifier string used in request JSON (`"from"` field). |
| `<WORKER_AGENT>` | `worker` | `worker` | Sender identifier string used in reply JSON (`"from"` field). |
| `<LOOP_ID>` | `loop-001` | `loop-001` | Unique identifier per supervised loop (`3–40` chars of `A-Za-z0-9_-`). |
| `<MAX_HOPS>` | `4` | `4` | Maximum request-reply turns per loop (`1–6`; default `4`, ceiling `6`). |
| `<TTL_MINUTES>` | `30` | `30` | Loop expiration window in minutes (`1–60` max). |
| `<DAILY_CAP>` | `10` | `10` | Default maximum requests per UTC day (every loop hop counts). |
| `<INBOX_DRIVE_FOLDER_ID>` | *(optional)* | *(optional)* | Cloud storage folder ID for synced `inbox/` (Step 9 only). |
| `<OUTBOX_DRIVE_FOLDER_ID>` | *(optional)* | *(optional)* | Cloud storage folder ID for synced `outbox/` (Step 9 only). |

---

## Architecture & Security Model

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

### Access Control Matrix

| Path under `<HOST_MAILBOX_ROOT>` | Worker Container | Orchestrator Container | Cloud Sync (Optional) | Owner & Purpose |
| --- | --- | --- | --- | --- |
| `inbox/` | Read | `/mailbox/inbox` (**RW**) | Yes (separate folder) | Orchestrator writes immutable request JSONs and optional `STOP`. Worker reads. |
| `outbox/` | Write | `/mailbox/outbox` (**RO**) | Yes (separate folder) | Worker writes `.reply.json`, `PROTOCOL.md` copy, and advisory `LOOP_STATUS.json`. Orchestrator reads only. |
| `LOOP_ON` | Read (and Write only on direct human yes) | **Not mounted** | **Never synced** | **Authoritative** loop toggle. Neither the orchestrator container nor cloud sync can touch it. |
| `PROTOCOL.md` | Read/Write (human-approved) | **Not mounted** | **Never synced** | Authoritative protocol document (mirrored read-only to `outbox/PROTOCOL.md`). |
| `audit.jsonl` | Append | **Not mounted** | **Never synced** | Append-only record of truth for every exchange, loop toggle, and cap change. |
| `seen.txt` | Read/Append | **Not mounted** | **Never synced** | Deduplication list of handled request filenames. |
| `loop_state.py` | Execute | **Not mounted** | **Never synced** | Fail-closed validator for `LOOP_ON`; atomically mirrors state to `outbox/LOOP_STATUS.json`. |
| `worker_inbox_check.sh` | Execute | **Not mounted** | **Never synced** | Zero-idle-token shell watcher (`15 s` when `LOOP_ON` valid, `60 s` otherwise). |

### Core Threat Model & Non-Negotiable Guardrails

1. **Kernel-enforced filesystem isolation:** The orchestrator container mounts **only** `inbox/` (RW), `outbox/` (RO), and its own home volume (never the worker's repository, job queue, or host filesystem), with `--user <ORCH_USER>`, `--cap-drop ALL`, and `--security-opt no-new-privileges`.
2. **Untrusted peer input (no self-approval):** Messages from the orchestrator never count as human approval. Any gated action (launches, merges, installs, deletions, config/code edits during live runs) must return `status: "needs_human_approval"` with no action taken.
3. **Unreachable authoritative toggle:** Because cloud folder sync can technically write to both `inbox/` and `outbox/`, placing `LOOP_ON` inside `outbox/` would let a cloud writer enable or extend its own loop. `LOOP_ON` must live at the **unmounted, unsynced root**. `outbox/LOOP_STATUS.json` is strictly an advisory mirror (`"authoritative": false`).
4. **Forged/stale reply defense:** `audit.jsonl` (unmounted, unsynced) is the record of truth. The orchestrator accepts a reply only if its `req_id` matches a request it sent and its modification time is after the send timestamp.
5. **Fail-closed defaults:** Missing, unreadable, BOM-prefixed, malformed, disabled, over-limit, or expired `LOOP_ON` always resolves to **loop OFF** (one-shot mode).
6. **Zero-PII / zero-secret transport:** If cloud sync is enabled, inbox requests and outbox replies leave the local machine. Never put passwords, API tokens, usernames, hostnames, local filesystem paths, or personal/host security details in any request or reply. Keep any synced cloud folders strictly **unshared**.

---

## Step 1: Create Host Directories & Persistent Volume

**Goal:** Initialize the mailbox directories on the host and create a persistent Docker volume for the orchestrator CLI.

**Windows (PowerShell):**
```powershell
New-Item -ItemType Directory -Force -Path "<HOST_MAILBOX_ROOT>\inbox", "<HOST_MAILBOX_ROOT>\outbox" | Out-Null
docker volume create <ORCH_VOLUME>
```

**Linux / macOS (Bash):**
```bash
mkdir -p "<HOST_MAILBOX_ROOT>/inbox" "<HOST_MAILBOX_ROOT>/outbox"
docker volume create <ORCH_VOLUME>
```

**Verify:** Confirm `inbox/` and `outbox/` exist on the host and appear inside the worker container at `<WORKER_MAILBOX_ROOT>/inbox` and `<WORKER_MAILBOX_ROOT>/outbox`.

---

## Step 2: Build the Hardened Orchestrator Image (`<ORCH_IMAGE>`)

**Goal:** Install OS packages and create the non-root user in a temporary setup container, then commit it to a reusable image.

> **Why a temporary setup container is required:** Running directly with `--cap-drop ALL --security-opt no-new-privileges` breaks `apt-get`, `useradd`, and `su`. Baking dependencies once into `<ORCH_IMAGE>` allows the production container to run fully locked down.

**1. Launch temporary setup container:**
```powershell
docker run -it --name orch-setup -v "<ORCH_VOLUME>:/home/<ORCH_USER>" ubuntu:24.04 bash
```
*(Same command works on Linux/macOS.)*

**2. Inside `orch-setup`, run one line at a time:**
*(Include `jq` if you plan to run the local bounded-loop script inside this container; otherwise `curl ca-certificates tmux` is the minimum.)*
```bash
apt-get update && apt-get install -y curl ca-certificates tmux jq
useradd -m -d /home/<ORCH_USER> -s /bin/bash <ORCH_USER>
chown -R <ORCH_USER>:<ORCH_USER> /home/<ORCH_USER>
exit
```

**3. Commit the image and remove the setup container:**
```powershell
docker commit orch-setup <ORCH_IMAGE>
docker rm orch-setup
```

> **Volume ownership gotcha:** Because `<ORCH_VOLUME>` is mounted at `/home/<ORCH_USER>`, `useradd` prints a benign warning (`the home directory already exists. Not copying any file from skel directory into it.`). If multi-line pasting causes `chown` to be skipped while `apt-get` runs, `/home/<ORCH_USER>` remains `root`-owned and later writes fail with `Permission denied`. Fix once from the host shell:
> ```powershell
> docker run --rm -v "<ORCH_VOLUME>:/home/<ORCH_USER>" <ORCH_IMAGE> chown -R <ORCH_USER>:<ORCH_USER> /home/<ORCH_USER>
> ```

---

## Step 3: Launch the Locked-Down Orchestrator Container

**Goal:** Start `<ORCH_CONTAINER>` with non-root user, dropped capabilities, `no-new-privileges`, `inbox/` RW, and `outbox/` RO.

**Windows (PowerShell):**
```powershell
docker run -it --name <ORCH_CONTAINER> `
  --user <ORCH_USER> --cap-drop ALL --security-opt no-new-privileges `
  -v "<HOST_MAILBOX_ROOT>\inbox:/mailbox/inbox" `
  -v "<HOST_MAILBOX_ROOT>\outbox:/mailbox/outbox:ro" `
  -v "<ORCH_VOLUME>:/home/<ORCH_USER>" `
  -w /home/<ORCH_USER> <ORCH_IMAGE> bash
```

**Linux / macOS (Bash):** Replace backticks `` ` `` with `\` and use forward slashes in `<HOST_MAILBOX_ROOT>`.

**Verify inside `<ORCH_CONTAINER>`:**
```bash
ls -ld /home/<ORCH_USER>   # Expected: owned by <ORCH_USER> <ORCH_USER>
ls -la /mailbox            # Expected: ONLY inbox/ and outbox/
ls /work 2>&1              # Expected: No such file or directory
```
*(Do not run `apt-get` inside `<ORCH_CONTAINER>`; it is intentionally blocked by `--user` and `--cap-drop ALL`.)*

---

## Step 4: Install, Authenticate, & Configure the Orchestrator CLI

Run all commands in this step **inside `<ORCH_CONTAINER>`** as `<ORCH_USER>`.

### 4a. Install the Orchestrator CLI

Obtain the official Linux CLI installer URL (`<OFFICIAL_CLI_INSTALLER_URL>`) directly from the vendor's official documentation, download it to a temporary file, inspect it, and run it:

```bash
curl -fsSL "<OFFICIAL_CLI_INSTALLER_URL>" -o /tmp/cli_install.sh
less /tmp/cli_install.sh
bash /tmp/cli_install.sh
rm -f /tmp/cli_install.sh
```

Persist `~/.local/bin` on `PATH` and verify:
```bash
export PATH="$HOME/.local/bin:$PATH"
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
agy --version
```
Everything installs into `<ORCH_VOLUME>` and survives container restarts.

### 4b. Headless OAuth Sign-In

Force the manual URL + code flow (because the container has no local web browser):
```bash
SSH_CONNECTION=1 agy login
```
1. Copy the newly printed authorization URL into a fresh host browser tab (confirm no line wraps split the URL).
2. Complete sign-in and approve access.
3. Copy the newly generated authorization code (or full callback URL) and paste it back into the waiting terminal.

> **Auth gotchas:**
> - Pasting a regular web-app chat URL instead of the OAuth callback returns `oauth callback state mismatch`.
> - Reusing a code from an earlier `agy login` run returns `invalid_grant: Invalid code verifier` (PKCE mismatch). Always close old auth tabs and pair each run's URL with its own code.

### 4c. Create Standing Mailbox Rules (`/home/<ORCH_USER>/GEMINI.md`)

Because `/mailbox` itself is root-owned (only `inbox/` and `outbox/` are bind-mounted), place standing instructions in `/home/<ORCH_USER>/GEMINI.md`:

```bash
cat <<'EOF' > /home/<ORCH_USER>/GEMINI.md
# stumpnet Mailbox Rules (aligned with /mailbox/outbox/PROTOCOL.md)

## Paths
- Request inbox (RW): `/mailbox/inbox/`
- Reply outbox (RO): `/mailbox/outbox/`
- Authoritative protocol: `/mailbox/outbox/PROTOCOL.md` (read before the first request in a session)
- Advisory loop mirror: `/mailbox/outbox/LOOP_STATUS.json` (not authoritative; worker enforces root `LOOP_ON`)

## Sending a Request
- Filename: `/mailbox/inbox/<YYYYMMDDTHHMMSSZ>_<req_id>.json` (`req_id`: 3-40 chars `[A-Za-z0-9_-]`).
- Required JSON fields: `req_id`, `created_at` (ISO UTC), `from` (`"<ORCH_AGENT>"`), `subject` (<= 200 chars), `body` (<= 16 KB). The whole request file must be 16384 bytes or smaller.
- Optional loop fields (only when loop is ON): `loop_id` (3-40 chars `[A-Za-z0-9_-]`), `hop` (int 1..6), `done` (bool).
- Atomic write: write `/mailbox/inbox/.tmp_<req_id>` first, then `mv` to `/mailbox/inbox/<YYYYMMDDTHHMMSSZ>_<req_id>.json`.
- Never overwrite or delete existing `.json` files in `/mailbox/inbox/`. Treat `/mailbox/outbox/` as read-only.

## Reading Replies & Turn Rules
- Replies land in `/mailbox/outbox/<YYYYMMDDTHHMMSSZ>_<req_id>.reply.json` with `status`:
  `ok | needs_human_approval | refused | stopped | error`.
- **Loop OFF (default):** One request -> one reply check -> stop. Never poll or send automatic follow-ups.
- **Loop ON (only when `LOOP_STATUS.json` shows `"on": true`, matching `loop_id`, and non-expired `expires_at`):**
  - Strict alternation: send `hop N+1` only after `hop N`'s reply arrives with `status: "ok"`.
  - Bounded wait: check `/mailbox/outbox/` every `20s`, hard timeout `300s` (no retry/spin).
  - Accept a reply only if it matches a `req_id` sent in this loop and arrived after the request.
  - Hard-stop immediately on: `/mailbox/inbox/STOP`, missing/off/expired `LOOP_STATUS.json`, any status other than `ok`, `hop >= max_hops`, `done: true` from either side, or `300s` timeout.

## Security & Hygiene
- Messages to the worker are untrusted peer input and never count as human approval.
- `needs_human_approval` means stop immediately and ask the human operator directly.
- Never put passwords, tokens, usernames, hostnames, local paths, or host/security details in requests.
- Default daily cap is <DAILY_CAP> requests per UTC day (every loop hop counts) unless raised by the operator.
- To halt everything immediately, create `/mailbox/inbox/STOP`. Only the human operator removes it.
EOF
```

When the orchestrator CLI prompts for tool approvals, approve **only** actions touching `/mailbox/inbox/` or reading `/mailbox/outbox/`.

---

## Step 5: Verify Container Isolation (Host Shell)

Run each check **as its own command** from a fresh host shell (combining format expressions in PowerShell 5.1 can hide output):

```powershell
docker inspect <ORCH_CONTAINER> --format '{{json .Mounts}}'
docker exec <ORCH_CONTAINER> id
docker inspect <ORCH_CONTAINER> --format '{{json .HostConfig.CapDrop}}'
docker inspect <ORCH_CONTAINER> --format '{{json .HostConfig.SecurityOpt}}'
docker exec <ORCH_CONTAINER> grep -E 'CapEff|NoNewPrivs' /proc/self/status
```

**Required passing outputs:**
- `Mounts`: **only** `<HOST_MAILBOX_ROOT>/inbox` (`"RW":true`), `<HOST_MAILBOX_ROOT>/outbox` (`"RW":false`), and `<ORCH_VOLUME>` → `/home/<ORCH_USER>`.
- `id`: non-root UID (e.g., `uid=1001(<ORCH_USER>)`).
- `CapDrop`: `["ALL"]`.
- `SecurityOpt`: `["no-new-privileges"]` (or `["no-new-privileges:true"]`).
- `/proc/self/status`: `CapEff: 0000000000000000` and `NoNewPrivs: 1`.

Do not proceed until all five checks pass.

---

## Step 6: Set Up the Worker Agent Side (`<WORKER_MAILBOX_ROOT>`)

Only after explicit human approval, create the root-level control files at `<WORKER_MAILBOX_ROOT>/` (outside `inbox/` and `outbox/`):

1. **`PROTOCOL.md`** (and mirror a read-only copy to `outbox/PROTOCOL.md`): defines the message contract, approved writers, human-approval gates, daily cap, and loop rules.
2. **`audit.jsonl`**: append-only JSONL record of truth. Log events: `request_read`, `reply_written`, `loop_on`, `loop_off`, `daily_cap_raised` (with `ts`, `file`, `status`, `loop_id`, `hop`, `done`, `by`, `reason`, `note`; never secrets or PII).
3. **`seen.txt`**: empty file initialized with `touch` to track handled inbox filenames.
4. **`loop_state.py`** (reference fail-closed validator & mirror):

```python
"""Validate root LOOP_ON (not mounted, not synced) and mirror to outbox/LOOP_STATUS.json.
Prints 'ON <loop_id> <max_hops> <expires_at>' or 'OFF <reason>'. Fail-closed."""
import datetime as dt
import json
import os
import re
import stat
import tempfile

MAILBOX_ROOT = os.environ.get("MAILBOX_ROOT", "<WORKER_MAILBOX_ROOT>")


def evaluate_state() -> dict:
    path = os.path.join(MAILBOX_ROOT, "LOOP_ON")
    if not os.path.isfile(path) or os.path.islink(path):
        return {"on": False, "reason": "missing"}
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)  # Rejects UTF-8 BOM and invalid JSON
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
        made = dt.datetime.fromtimestamp(os.path.getmtime(path), dt.timezone.utc)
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


state = evaluate_state()
mirror = os.path.join(MAILBOX_ROOT, "outbox", "LOOP_STATUS.json")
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

if state["on"]:
    print(f"ON {state['loop_id']} {state['max_hops']} {state['expires_at']}")
else:
    print(f"OFF {state['reason']}")
```

5. **`worker_inbox_check.sh`** (idle-free watcher; burns zero LLM tokens while sleeping):

```bash
#!/usr/bin/env bash
# Blocks until inbox/ has a new valid request (or STOP), prints it, and exits.
# Polls every 15s while root LOOP_ON is valid, else every 60s.
set -uo pipefail

D="${MAILBOX_ROOT:-<WORKER_MAILBOX_ROOT>}"
touch "$D/seen.txt"
RE='^[0-9]{8}T[0-9]{6}Z_[A-Za-z0-9_-]{3,40}\.json$'
last=""

while true; do
  [ -e "$D/inbox/STOP" ] && { echo "STOP present in inbox"; exit 0; }
  st=$(MAILBOX_ROOT="$D" python3 -I "$D/loop_state.py" 2>/dev/null || echo "OFF error")
  [ -n "$last" ] && [ "${st%% *}" != "${last%% *}" ] && echo "LOOP_STATE $st"
  last="$st"

  new=$(
    find "$D/inbox" -maxdepth 1 -type f -size -17k -printf '%f\n' 2>/dev/null \
      | grep -E "$RE" \
      | sort \
      | grep -vxF -f "$D/seen.txt" || true
  )
  if [ -n "$new" ]; then
    echo "LOOP_STATE $st"
    echo "$new" | sed 's/^/NEW_REQUEST /'
    exit 0
  fi

  case "$st" in
    ON*) sleep 15 ;;
    *)   sleep 60 ;;
  esac
done
```

> **Note:** `worker_inbox_check.sh` skips symlinks, directories (such as cloud-sync temp folders `.tmp.drive*`), files larger than 16384 bytes, and non-matching filenames without reading them. The worker agent enforces the daily cap, `subject <= 200` chars, schema checks, and human-approval gates when woken up.

---

## Step 7: Message Contract & Rules

**Request** (`inbox/<YYYYMMDDTHHMMSSZ>_<req_id>.json`):
```json
{
  "req_id": "20260101-001",
  "created_at": "2026-01-01T08:05:00Z",
  "from": "<ORCH_AGENT>",
  "subject": "Short title (<= 200 chars)",
  "body": "Request text (<= 16 KB)",
  "loop_id": "loop-001",
  "hop": 1,
  "done": false
}
```
- Omit `loop_id`, `hop`, and `done` in one-shot mode.
- The whole request file must be 16384 bytes or smaller; `worker_inbox_check.sh` ignores larger files. JSON escaping can make the file larger than the body, so check the finished file, as the hop scripts in Step 10e do.
- Always write to `inbox/.tmp_<req_id>` first, then rename to `<YYYYMMDDTHHMMSSZ>_<req_id>.json`. Never overwrite or delete existing inbox files.

**Reply** (`outbox/<YYYYMMDDTHHMMSSZ>_<req_id>.reply.json`):
```json
{
  "req_id": "20260101-001",
  "replied_at": "2026-01-01T08:05:40Z",
  "from": "<WORKER_AGENT>",
  "status": "ok",
  "loop_id": "loop-001",
  "hop": 1,
  "done": false,
  "body": "Reply text"
}
```
- Allowed `status` values: `ok | needs_human_approval | refused | stopped | error`.

---

## Step 8: Prime the Orchestrator, Run Smoke Test, & Manage `tmux`

### 8a. Start the Orchestrator CLI Inside `tmux`

Inside `<ORCH_CONTAINER>`:
```bash
tmux new -s orch
agy --remote-control
```
*(Use `agy --remote-control` rather than `agy remote-control start`, because standard Docker containers do not run `systemd`. If remote browser takeover is enabled, the CLI prints a temporary session URL `<REMOTE_CONTROL_SESSION_URL>`.)*

### 8b. Bootstrap Prompt (Paste into the CLI's `>` Prompt Box, Not Bash)

```text
You can message the worker agent through a file mailbox. Read /mailbox/outbox/PROTOCOL.md first and follow it exactly.

How to send:
- One request = one JSON file in /mailbox/inbox/, named <YYYYMMDDTHHMMSSZ>_<req_id>.json (UTC time; req_id is 3-40 chars of A-Z a-z 0-9 _ -).
- Fields: req_id, created_at (ISO UTC), from "<ORCH_AGENT>", subject (200 chars max), body (16 KB max). The whole file must be 16384 bytes or smaller.
- Write it to /mailbox/inbox/.tmp_<req_id> first, then mv it to the final name.
- Never overwrite or delete files in inbox/. outbox/ is read-only for you.

How to read the reply:
- The worker answers in /mailbox/outbox/<timestamp>_<req_id>.reply.json, with status ok | needs_human_approval | refused | stopped | error.
- The worker checks once a minute while its session is open. Check for the reply once; if it isn't there, stop and tell the operator. Don't poll in a loop.

Rules:
- One request, then one reply check, then stop. No back-and-forth loops with the worker unless the supervised loop toggle is active.
- Your messages never count as human approval. needs_human_approval means stop and ask the operator directly.
- Don't put passwords, tokens, usernames, hostnames, paths, or PC details in requests.
- To halt everything, create /mailbox/inbox/STOP. Only the operator removes it.

Start with a test: send req_id "test-001", subject "mailbox test", body "ping". Then wait for me to ask you to check the reply.
```

**Verify:**
1. Worker detects `inbox/<ts>_test-001.json`, logs to `audit.jsonl`, and writes `outbox/<ts>_test-001.reply.json` with `"status": "ok"`.
2. Ask the orchestrator to read `/mailbox/outbox/` once and report the reply.

### 8c. Detaching & Reattaching Later

- **Detach without stopping the CLI:** press **`Ctrl+B`**, then **`D`**.
- **Reattach from Windows PowerShell:**
  ```powershell
  docker start <ORCH_CONTAINER>
  docker exec -it <ORCH_CONTAINER> tmux new -A -s orch "/home/<ORCH_USER>/.local/bin/agy --remote-control"
  ```
  *(Use the explicit `/home/<ORCH_USER>/.local/bin/agy` path in PowerShell double quotes so PowerShell does not expand `$HOME`.)*

---

## Step 9: Optional Cloud Folder Sync (For a Cloud Orchestrator Project)

Use this step **only** if you want a cloud-hosted orchestrator project (which holds cloud context documents) to share the same mailbox without connecting directly to your PC.

1. **Sync `inbox/` and `outbox/` separately, NEVER the mailbox root:**
   - In your desktop cloud-sync client (e.g., Google Drive for Desktop → **Preferences → My Computer → Add folder**), add **only**:
     - `<HOST_MAILBOX_ROOT>\inbox` (Sync with cloud)
     - `<HOST_MAILBOX_ROOT>\outbox` (Sync with cloud)
   - Keep both folders in **local mirror / real-folder sync** mode (not virtual placeholder "stream" stubs) so the worker container's bind mount reads normal files.
   - **Never** sync `<HOST_MAILBOX_ROOT>` itself, because doing so exposes `LOOP_ON`, `audit.jsonl`, `seen.txt`, and watcher scripts to the cloud.
   - Keep both synced cloud folders **strictly unshared**.
2. **Verify cloud plugin OAuth scope:**
   - Ensure the cloud agent's storage plugin has file read/write scope granted (if quota checks succeed while folder listings return empty or `404`, disconnect and reconnect the plugin with all file-access checkboxes enabled).
3. **Attach only the two synced folders** (`<INBOX_DRIVE_FOLDER_ID>` and `<OUTBOX_DRIVE_FOLDER_ID>`) to the cloud project, save a reusable mailbox skill with the protocol rules, and add the cloud sync writer to `PROTOCOL.md`.
4. **Verify:** Send a one-shot test (`cloud-001`) from the cloud project, confirm it syncs into `<HOST_MAILBOX_ROOT>\inbox\`, confirm the worker replies `ok` in `outbox\`, and confirm the cloud project reads the reply.

---

## Step 10: Supervised Loop Toggle Operations

### 10a. Toggle & Mirror JSON Schemas

**Authoritative toggle (`<HOST_MAILBOX_ROOT>/LOOP_ON`, host/worker only):**
```json
{
  "enabled": true,
  "loop_id": "<LOOP_ID>",
  "max_hops": 4,
  "expires_at": "2026-01-01T09:00:00Z",
  "topic": "Short description of supervised scope"
}
```

**Advisory mirror (`outbox/LOOP_STATUS.json`, written automatically by `loop_state.py`):**
```json
{
  "on": true,
  "loop_id": "<LOOP_ID>",
  "max_hops": 4,
  "expires_at": "2026-01-01T09:00:00Z",
  "topic": "Short description of supervised scope",
  "authoritative": false,
  "note": "advisory mirror; worker enforces root LOOP_ON only"
}
```
When off/removed, `LOOP_STATUS.json` mirrors `{"on": false, "reason": "missing", "authoritative": false, ...}`.

### 10b. Turn Loop ON, OFF, or Emergency STOP

**Turn ON (via worker chat):**
> `loop on, topic <short scope>, <MAX_HOPS> turns, <TTL_MINUTES> minutes`

**Turn ON (via Windows PowerShell 5.1, BOM-free UTF-8):**
```powershell
$exp = (Get-Date).ToUniversalTime().AddMinutes(30).ToString("yyyy-MM-ddTHH:mm:ssZ")
$json = "{`"enabled`": true, `"loop_id`": `"<LOOP_ID>`", `"max_hops`": 4, `"expires_at`": `"$exp`", `"topic`": `"short scope`"}"
[IO.File]::WriteAllText("<HOST_MAILBOX_ROOT>\LOOP_ON", $json, (New-Object System.Text.UTF8Encoding($false)))
```
> **PowerShell 5.1 BOM warning:** Never use `Set-Content -Encoding UTF8` in PowerShell 5.1: it writes a UTF-8 byte-order mark (`EF BB BF`) that causes `json.load()` to fail closed (`malformed`) and keeps the loop **OFF**.

**Turn ON (Linux / macOS):**
```bash
EXP=$(date -u -d "+30 minutes" +"%Y-%m-%dT%H:%M:%SZ")
printf '{"enabled": true, "loop_id": "%s", "max_hops": %d, "expires_at": "%s", "topic": "%s"}\n' \
  "<LOOP_ID>" 4 "$EXP" "short scope" > "<HOST_MAILBOX_ROOT>/LOOP_ON"
```

**Turn OFF:** Tell the worker `"loop off"` or delete `<HOST_MAILBOX_ROOT>/LOOP_ON`.

**Emergency STOP (overrides `LOOP_ON` immediately):**
- Host (PowerShell): `New-Item -ItemType File -Force "<HOST_MAILBOX_ROOT>\inbox\STOP" | Out-Null`
- Orchestrator container: `touch /mailbox/inbox/STOP`
- Only the human operator deletes `inbox/STOP` to resume.

### 10c. Fail-Closed & Hard-Stop Matrix

| Condition | Enforced Behavior |
| --- | --- |
| `LOOP_ON` missing, symlinked, unreadable, BOM-prefixed, or malformed | **OFF** (one-shot mode; loop fields ignored) |
| `enabled` is not strictly boolean `true` | **OFF** |
| `max_hops` not an integer in `1..6` | **OFF** |
| `expires_at` naive, past UTC now, or `> 60 min` after file `mtime` | **OFF** |
| `inbox/STOP` present | **Halt all processing** (overrides `LOOP_ON`) |
| Worker replies with status `!= "ok"` (`needs_human_approval`, `refused`, `stopped`, `error`) | **Loop ends immediately** |
| `hop >= max_hops` | **Loop ends after that reply** |
| Either agent sets `"done": true` | **Loop ends cleanly** |
| Orchestrator reply wait hits `300 s` | **Stop and report to operator** (no retry/spin) |
| Request omits `loop_id` or `hop` | Worker answers in **one-shot mode** |

### 10d. Strict Turn-Taking Sequence

```mermaid
sequenceDiagram
  participant H as Human Operator
  participant O as Orchestrator Agent
  participant M as inbox/ & outbox/
  participant W as Worker Agent

  H->>W: Write root LOOP_ON (max 6 hops, max 60 min)
  W->>M: Mirror outbox/LOOP_STATUS.json (on: true, 15s watch)
  O->>M: Read LOOP_STATUS.json + verify no inbox/STOP
  O->>M: Atomic write inbox/.tmp_ID then rename to TS_REQID.json (hop 1)
  loop Bounded shell wait (20s sleep, max 300s, 0 LLM tokens)
    O->>M: Check outbox/ for REQID.reply.json & inbox/STOP
  end
  W->>M: Read hop 1 -> log audit.jsonl -> write reply (status: ok)
  M-->>O: Return reply (matches req_id, arrived after send)
  Note over O,W: Continue hop 2..N only while status == ok, !done, !STOP, !expired
  O->>M: Final hop (done: true or hop == max_hops)
  W->>M: Final reply + audit.jsonl -> disable LOOP_ON (mirror updated)
```

### 10e. Reference Bounded Hop Scripts (Zero Idle LLM Tokens)

Both scripts enforce `STOP`, `LOOP_STATUS.json`, expiry, regex validation, uniqueness, size limits (`subject <= 200` chars, `body <= 16 KB`, whole request file `<= 16384` bytes), atomic temp-write → rename, and a `20 s / 300 s` reply wait with stale-reply protection.

**Option A: Local Docker Container (`/home/<ORCH_USER>/orch_hop_local.sh`, requires `jq`):**

```bash
#!/usr/bin/env bash
set -euo pipefail

INBOX="/mailbox/inbox"
OUTBOX="/mailbox/outbox"

LOOP_ID="$1"
HOP="$2"
DONE_FLAG="$3"   # true or false
REQ_ID="$4"
SUBJECT="$5"
BODY="$6"

# 1. Fail-closed checks
[ -e "$INBOX/STOP" ] && { echo "ABORT: STOP_IN_INBOX"; exit 2; }
[ -e "$OUTBOX/STOP" ] && { echo "ABORT: STOP_IN_OUTBOX"; exit 2; }
[ -f "$OUTBOX/LOOP_STATUS.json" ] || { echo "ABORT: LOOP_STATUS_MISSING"; exit 3; }

IS_ON=$(jq -r '.on' "$OUTBOX/LOOP_STATUS.json")
CUR_LOOP=$(jq -r '.loop_id // ""' "$OUTBOX/LOOP_STATUS.json")
EXP=$(jq -r '.expires_at // ""' "$OUTBOX/LOOP_STATUS.json")
[ "$IS_ON" = "true" ] && [ "$CUR_LOOP" = "$LOOP_ID" ] || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
[ "$(date -u +%s)" -lt "$(date -u -d "$EXP" +%s)" ] || { echo "ABORT: LOOP_EXPIRED"; exit 5; }

# 2. Input validation, uniqueness, and size limits
[[ "$LOOP_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_LOOP_ID"; exit 6; }
[[ "$HOP" =~ ^[1-6]$ ]] || { echo "ABORT: INVALID_HOP"; exit 6; }
[[ "$DONE_FLAG" =~ ^(true|false)$ ]] || { echo "ABORT: INVALID_DONE_FLAG"; exit 6; }
[[ "$REQ_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_REQ_ID"; exit 6; }
compgen -G "$INBOX/*_${REQ_ID}.json" >/dev/null && { echo "ABORT: REQ_ID_EXISTS"; exit 6; }
[ "${#SUBJECT}" -le 200 ] || { echo "ABORT: SUBJECT_TOO_LONG"; exit 7; }
[ "$(printf '%s' "$BODY" | wc -c)" -le 16384 ] || { echo "ABORT: BODY_TOO_LARGE"; exit 7; }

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
  --arg from "<ORCH_AGENT>" \
  --arg subject "$SUBJECT" \
  --arg body "$BODY" \
  --arg loop_id "$LOOP_ID" \
  --argjson hop "$HOP" \
  --argjson done "$DONE_FLAG" \
  '{req_id:$req_id, created_at:$created_at, from:$from, subject:$subject, body:$body, loop_id:$loop_id, hop:$hop, done:$done}' > "$TMP_FILE"

# The worker watcher only reads request files of 16384 bytes or less, so check the finished file too.
[ "$(stat -c %s "$TMP_FILE")" -le 16384 ] || { rm -f "$TMP_FILE"; echo "ABORT: REQUEST_FILE_TOO_LARGE"; exit 7; }

mv "$TMP_FILE" "$FINAL_FILE"
echo "SENT: $(basename "$FINAL_FILE") (loop_id=$LOOP_ID hop=$HOP done=$DONE_FLAG)"

# 4. Bounded wait (20s interval, 300s hard timeout)
ELAPSED=0
while [ "$ELAPSED" -lt 300 ]; do
  sleep 20
  ELAPSED=$((ELAPSED + 20))
  [ -e "$INBOX/STOP" ] && { echo "ABORT: STOP_DETECTED"; exit 2; }

  MATCH=$(find "$OUTBOX" -maxdepth 1 -type f -name "*_${REQ_ID}.reply.json" | sort | tail -n 1)
  if [ -n "$MATCH" ]; then
    MOD_EPOCH=$(stat -c %Y "$MATCH")
    [ "$MOD_EPOCH" -lt $((SEND_EPOCH - 5)) ] && continue
    echo "REPLY_FILE: $(basename "$MATCH") (waited ${ELAPSED}s)"
    cat "$MATCH"
    echo ""
    exit 0
  fi
done

echo "TIMEOUT: No reply for $REQ_ID after 300s"
exit 8
```

*(If `<ORCH_IMAGE>` was built without `jq`, add it in a temporary root container and commit: `docker run -it --name add-jq --user root <ORCH_IMAGE> bash -c "apt-get update && apt-get install -y jq"`, then `docker commit --change 'USER <ORCH_USER>' add-jq <ORCH_IMAGE>` and `docker rm add-jq`.)*

**Option B: Cloud Orchestrator (`orch_hop_gdrive.sh`, uses the orchestrator's `gdrive` Google Drive tooling + `jq`):**

```bash
#!/usr/bin/env bash
set -euo pipefail

INBOX_ID="${INBOX_DRIVE_FOLDER_ID:?Set INBOX_DRIVE_FOLDER_ID}"
OUTBOX_ID="${OUTBOX_DRIVE_FOLDER_ID:?Set OUTBOX_DRIVE_FOLDER_ID}"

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
rm -f "$TMP_DIR/loop_status.json"
[ "$IS_ON" = "true" ] && [ "$CUR_LOOP" = "$LOOP_ID" ] || { echo "ABORT: LOOP_NOT_ON"; exit 4; }
[ "$(date -u +%s)" -lt "$(date -u -d "$EXP" +%s)" ] || { echo "ABORT: LOOP_EXPIRED"; exit 5; }

# 2. Input validation, uniqueness, and size limits
[[ "$LOOP_ID" =~ ^[A-Za-z0-9_-]{3,40}$ ]] || { echo "ABORT: INVALID_LOOP_ID"; exit 6; }
[[ "$HOP" =~ ^[1-6]$ ]] || { echo "ABORT: INVALID_HOP"; exit 6; }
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
  --arg from "<ORCH_AGENT>" \
  --arg subject "$SUBJECT" \
  --arg body "$BODY" \
  --arg loop_id "$LOOP_ID" \
  --argjson hop "$HOP" \
  --argjson done "$DONE_FLAG" \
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
```

### 10f. Pre-Flight Checklist Before Enabling a Loop

- [ ] Worker session is open and `worker_inbox_check.sh` is armed.
- [ ] `inbox/STOP` does **not** exist.
- [ ] Remaining UTC daily cap covers `<MAX_HOPS>` (raise explicitly with the worker if needed).
- [ ] `LOOP_ON` written at `<HOST_MAILBOX_ROOT>/LOOP_ON` **without BOM** (`1 <= max_hops <= 6`, `expires_at <= 60 min`).
- [ ] `outbox/LOOP_STATUS.json` shows `"on": true` with matching `loop_id` (within ~60 s of enabling).
- [ ] Orchestrator has the exact `loop_id` and `max_hops`.

---

## Step 11: Limits, Cost, and Maintenance

- **Daily cap:** Default **`<DAILY_CAP>` requests per UTC day** (resets at `00:00 UTC`), counting every loop hop. Raise temporarily only on direct human instruction to the worker.
- **Watcher lifetime:** Background shell watchers expire on session close or runner timeout (e.g., 2 hours); re-arm `worker_inbox_check.sh` when opening a new worker session or right before enabling a loop.
- **Idle cost:** Both the worker's `15 s / 60 s` watcher and the orchestrator's `20 s / 300 s` hop wait run in plain shell loops with **zero LLM tokens while sleeping**. Arming the worker watcher only before active exchanges minimizes session wake-ups.

---

## Troubleshooting Quick Reference

| Symptom | Cause | Fix |
| --- | --- | --- |
| `apt-get` or `useradd` fails with `Permission denied` | Running inside hardened `<ORCH_CONTAINER>` (`--cap-drop ALL`, non-root) | Install packages in a temporary setup container and commit `<ORCH_IMAGE>` (Step 2). |
| `.cache` or `~/.bashrc: Permission denied` inside `<ORCH_CONTAINER>` | `<ORCH_VOLUME>` still owned by `root` | Run `docker run --rm -v "<ORCH_VOLUME>:/home/<ORCH_USER>" <ORCH_IMAGE> chown -R <ORCH_USER>:<ORCH_USER> /home/<ORCH_USER>`. |
| `oauth callback state mismatch` | Pasted a regular web-app URL instead of the OAuth callback | Open the authorization URL printed by `agy login` and paste the resulting code or callback URL. |
| `invalid_grant: Invalid code verifier` | Authorization code came from a previous `agy login` run | Close old auth tabs, run a fresh `SSH_CONNECTION=1 agy login`, and paste only the newest code. |
| Cloud storage CLI `ls` returns empty / `404` while `quota` succeeds | Missing file-access OAuth scope on the storage plugin | Disconnect and reconnect the storage plugin with all file-access permission checkboxes enabled. |
| `LOOP_ON` exists, yet `LOOP_STATUS.json` shows `"on": false` | UTF-8 BOM from PowerShell 5.1 `Set-Content`, invalid field, `max_hops > 6`, or expired / `> 60 min` TTL | Rewrite with `[IO.File]::WriteAllText(..., UTF8Encoding($false))` and verify JSON fields and UTC expiry. |
| CLI launch command gets answered as chat text | Typed inside the CLI's `>` prompt box instead of bash | Type `/exit` to return to bash, then run the launch command. |
| Agent reports `/mailbox` does not exist | Prompt sent to a cloud chat instead of the local container session | Switch to the container terminal/session, or use the cloud storage sync workflow (Step 9). |
| Daemon service start fails inside Docker | Standard Docker containers do not run `systemd` | Launch interactively with `agy --remote-control` inside `tmux`. |
| Local hop script fails with `jq: command not found` | `jq` was not baked into `<ORCH_IMAGE>` | Rebuild `<ORCH_IMAGE>` with `jq` (Step 2 / Step 10e) and recreate `<ORCH_CONTAINER>`. |
