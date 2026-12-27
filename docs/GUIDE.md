# stumpnet: Isolated A2A File Mailbox & Supervised Loop Toggle Guide

A reusable architecture, setup, and operations guide for two-way Agent-to-Agent (A2A) communication between an **Orchestrator Agent** (e.g., Antigravity CLI in a hardened Docker container, and optionally a cloud project via synced folders) and a **Worker Agent** (e.g., Claude Code running in its own workspace container).

Both agents communicate **exclusively through immutable JSON files** in a shared mailbox directory, with **no shared shell, no cross-container command execution, no public HTTP tunnels, and a human-owned fail-closed toggle** for bounded multi-turn loops.

**Related documents:** [README](../README.md) (overview, a one-command local demo, script settings, tests and known limits) · [signing.md](signing.md) (optional signed replies) · [troubleshooting.md](troubleshooting.md) · [SECURITY.md](../SECURITY.md) (reporting and scope) · [scripts/](../scripts) · [templates/](../templates) · [tests/](../tests)

---

## How to Use This Guide (For Humans & Assisting LLMs)

- **For humans:** To see the mechanics first, run `bash demo/run_demo.sh` from the repository (no Docker or agents needed; see the [README](../README.md#quick-start-see-it-work-in-seconds)). Then fill in the **Environment & Parameter Manifest** below and execute Steps 1 to 10 in order, confirming the **Verify** check at the end of each step before moving on. Step 11 covers limits and upkeep.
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
    ROOT["Root Control Files (Host & Worker Only)<br>LOOP_ON (authoritative toggle)<br>audit.jsonl · seen.txt<br>loop_state.py · worker_inbox_check.sh<br>worker_respond.py · optional REPLY_KEY"]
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
| `outbox/` | Write | `/mailbox/outbox` (**RO**) | Yes (separate folder) | Worker writes `.reply.json` (plus `.reply.json.sig` stamps when [signed replies](signing.md) are on), `PROTOCOL.md` copy, and advisory `LOOP_STATUS.json`. Orchestrator reads only. |
| `LOOP_ON` | Read (and Write only on direct human yes) | **Not mounted** | **Never synced** | **Authoritative** loop toggle. Neither the orchestrator container nor cloud sync can touch it. |
| `PROTOCOL.md` | Read/Write (human-approved) | **Not mounted** | **Never synced** | Authoritative protocol document (mirrored read-only to `outbox/PROTOCOL.md`). |
| `audit.jsonl` | Append | **Not mounted** | **Never synced** | Append-only record of truth for every exchange, loop toggle, and cap change. |
| `seen.txt` | Read/Append | **Not mounted** | **Never synced** | Deduplication list of handled request filenames. |
| `loop_state.py` | Execute | **Not mounted** | **Never synced** | Fail-closed validator for `LOOP_ON`; atomically mirrors state to `outbox/LOOP_STATUS.json`. |
| `worker_inbox_check.sh` | Execute | **Not mounted** | **Never synced** | Zero-idle-token shell watcher (`15 s` when `LOOP_ON` valid, `60 s` otherwise). |
| `worker_respond.py` | Execute | **Not mounted** | **Never synced** | Optional reference worker script: checks requests, writes replies, `audit.jsonl` and `seen.txt`, enforces the daily cap and loop rules (Step 6). |
| `REPLY_KEY` (optional) | Read | **Not mounted** | **Never synced** | Shared secret for [signed replies](signing.md). The orchestrator keeps its own copy in its home volume. |

### Core Threat Model & Non-Negotiable Guardrails

1. **Kernel-enforced filesystem isolation:** The orchestrator container mounts **only** `inbox/` (RW), `outbox/` (RO), and its own home volume (never the worker's repository, job queue, or host filesystem), with `--user <ORCH_USER>`, `--cap-drop ALL`, and `--security-opt no-new-privileges`.
2. **Untrusted peer input (no self-approval):** Messages from the orchestrator never count as human approval. Any gated action (launches, merges, installs, deletions, config/code edits during live runs) must return `status: "needs_human_approval"` with no action taken.
3. **Unreachable authoritative toggle:** Because cloud folder sync can technically write to both `inbox/` and `outbox/`, placing `LOOP_ON` inside `outbox/` would let a cloud writer enable or extend its own loop. `LOOP_ON` must live at the **unmounted, unsynced root**. `outbox/LOOP_STATUS.json` is strictly an advisory mirror (`"authoritative": false`).
4. **Forged/stale reply defense:** `audit.jsonl` (unmounted, unsynced) is the record of truth. The orchestrator accepts a reply only if its `req_id` matches a request it sent and its modification time is after the send timestamp. Because a synced `outbox/` can be written by whoever controls the cloud folder, optional [signed replies](signing.md) (Step 10g) let the hop scripts reject replies the worker did not write.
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
*(Include `jq` if you plan to run the local bounded-loop script inside this container; otherwise `curl ca-certificates tmux` is the minimum. Add `openssl` too if you will use [signed replies](signing.md).)*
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

> **Additional hardening (recommended beyond local demos):** Add explicit resource limits (`--pids-limit`, `--memory`, `--cpus`), consider `--read-only` with a `--tmpfs /tmp`, place the worker behind an egress allowlist proxy, and install an independent `PreToolUse` execution guard. Reference templates are in [`examples/hardening/`](../examples/hardening/README.md).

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

Because `/mailbox` itself is root-owned (only `inbox/` and `outbox/` are bind-mounted), place standing instructions in `/home/<ORCH_USER>/GEMINI.md`, based on [`templates/GEMINI.md`](../templates/GEMINI.md). Fill in `<ORCH_AGENT>` and `<DAILY_CAP>` on the host, then pipe it into the container so the file is created by `<ORCH_USER>`:

```bash
docker exec -i <ORCH_CONTAINER> sh -c 'cat > ~/GEMINI.md' < templates/GEMINI.md
```
*(In PowerShell: `Get-Content templates\GEMINI.md | docker exec -i <ORCH_CONTAINER> sh -c 'cat > ~/GEMINI.md'`.)*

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
4. **[`loop_state.py`](../scripts/loop_state.py)**: fail-closed validator for `LOOP_ON`. It atomically mirrors the result to `outbox/LOOP_STATUS.json` and prints `ON <loop_id> <max_hops> <expires_at>` or `OFF <reason>`.
5. **[`worker_inbox_check.sh`](../scripts/worker_inbox_check.sh)**: idle-free watcher that burns zero LLM tokens while sleeping. It blocks until `inbox/` has a new valid request or `STOP`, prints it, and exits. It polls every `15 s` while the loop is on and every `60 s` otherwise (`WATCH_ON_S`, `WATCH_OFF_S`).
6. **[`worker_respond.py`](../scripts/worker_respond.py)** (optional, recommended): reads and checks a request, then writes its reply, the `audit.jsonl` lines and `seen.txt`, and ends the loop on its last hop. The worker agent only decides the status and writes the reply text:
   ```bash
   python3 -I worker_respond.py read <request file name>
   python3 -I worker_respond.py reply <request file name> --status ok --body-file -   # reply text on stdin
   ```

Copy the scripts from this repository to the mailbox root (Linux or macOS host shown; on Windows, copy them into `<HOST_MAILBOX_ROOT>` with Explorer or `Copy-Item`):

```bash
cp scripts/loop_state.py scripts/worker_inbox_check.sh scripts/worker_respond.py "<HOST_MAILBOX_ROOT>/"
```

> **Note:** `worker_inbox_check.sh` skips symlinks, directories (such as cloud-sync temp folders `.tmp.drive*`), files larger than 16384 bytes, and non-matching filenames without reading them. When woken up, the worker agent (with `worker_respond.py`, if used) enforces the daily cap, `subject <= 200` chars and the schema checks. The human-approval gates stay with the agent.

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
- `worker_respond.py` (Step 6) writes replies in exactly this form. With [signed replies](signing.md) on, each reply also has a `<reply file>.sig` stamp next to it.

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

Paste the contents of [`templates/bootstrap-prompt.txt`](../templates/bootstrap-prompt.txt), with `<ORCH_AGENT>` filled in. It points the orchestrator at `PROTOCOL.md`, explains how to send one request and read one reply, and ends with the `test-001` smoke test.

**Verify:**
1. Worker detects `inbox/<ts>_test-001.json`, logs to `audit.jsonl`, and writes `outbox/<ts>_test-001.reply.json` with `"status": "ok"` (with `worker_respond.py`: `read`, then `reply --status ok`).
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

Both scripts enforce `STOP`, `LOOP_STATUS.json`, expiry, `max_hops`, regex validation, uniqueness, size limits (`subject <= 200` chars, `body <= 16 KB`, whole request file `<= 16384` bytes), atomic temp-write → rename, and a `20 s / 300 s` reply wait (by default) with stale-reply protection. With [signed replies](signing.md) on, they also check each reply's stamp.

**Option A: Local Docker Container ([`scripts/orch_hop_local.sh`](../scripts/orch_hop_local.sh), requires `jq`):**

Copy it into the orchestrator's home, then run one hop per call:

```bash
docker exec -i <ORCH_CONTAINER> sh -c 'cat > ~/orch_hop_local.sh' < scripts/orch_hop_local.sh
docker exec -it <ORCH_CONTAINER> bash /home/<ORCH_USER>/orch_hop_local.sh <LOOP_ID> <HOP> <true|false> <REQ_ID> "<subject>" "<body>"
```

Settings (environment): `ORCH_AGENT` (default `orchestrator`), `HOP_POLL_S` (default `20`), `HOP_TIMEOUT_S` (default and maximum `300`), `STUMPNET_REPLY_KEY_FILE` (for [signed replies](signing.md)), and `MAILBOX_INBOX` / `MAILBOX_OUTBOX` for testing.

Exit codes: `0` reply received, `1` usage or settings error, `2` `STOP`, `3` `LOOP_STATUS.json` missing, `4` loop not on, `5` loop expired, `6` invalid input, duplicate `req_id` or hop over `max_hops`, `7` subject, body or request file too large, `8` no valid reply in time.

*(If `<ORCH_IMAGE>` was built without `jq`, add it in a temporary root container and commit: `docker run -it --name add-jq --user root <ORCH_IMAGE> bash -c "apt-get update && apt-get install -y jq"`, then `docker commit --change 'USER <ORCH_USER>' add-jq <ORCH_IMAGE>` and `docker rm add-jq`.)*

**Option B: Cloud Orchestrator ([`scripts/orch_hop_gdrive.sh`](../scripts/orch_hop_gdrive.sh), uses the orchestrator's `gdrive` Google Drive tooling + `jq`):**

Same arguments, settings and exit codes as Option A, with `INBOX_DRIVE_FOLDER_ID` and `OUTBOX_DRIVE_FOLDER_ID` in place of the local paths. It calls `gdrive readonly ls|download` and `gdrive mutate upload|rename` with `--json` output. Swap in your orchestrator's own Drive calls if they differ.

### 10f. Pre-Flight Checklist Before Enabling a Loop

- [ ] Worker session is open and `worker_inbox_check.sh` is armed.
- [ ] `inbox/STOP` does **not** exist.
- [ ] Remaining UTC daily cap covers `<MAX_HOPS>` (raise explicitly with the worker if needed).
- [ ] `LOOP_ON` written at `<HOST_MAILBOX_ROOT>/LOOP_ON` **without BOM** (`1 <= max_hops <= 6`, `expires_at <= 60 min`).
- [ ] `outbox/LOOP_STATUS.json` shows `"on": true` with matching `loop_id` (within ~60 s of enabling).
- [ ] Orchestrator has the exact `loop_id` and `max_hops`.
- [ ] If [signed replies](signing.md) are on: `REPLY_KEY` at the mailbox root and the orchestrator's `~/.stumpnet/reply.key` hold the same key, both mode 600.

### 10g. Signed Replies (Ed25519 Recommended)

To stop anyone who can write to `outbox/` (for example through cloud sync) from faking a worker reply, turn on [signed replies](signing.md). Asymmetric **Ed25519** signing is recommended: the worker keeps its private key (`REPLY_SIGNING_KEY.pem`, mode `600`, or `STUMPNET_WORKER_SIGNING_KEY_FILE`) and the orchestrator holds only the public key (`~/.stumpnet/reply.pub.pem`, non-group/world-writable, or `STUMPNET_REPLY_PUBKEY_FILE`). Legacy HMAC-SHA256 remains supported if only `REPLY_KEY`/`reply.key` is configured. Set `STUMPNET_REQUIRE_SIGNED=1` on both sides to fail closed without a signing key.

---

## Step 11: Limits, Cost, and Maintenance

- **Daily cap:** Default **`<DAILY_CAP>` requests per UTC day** (resets at `00:00 UTC`), counting every loop hop. `worker_respond.py` enforces it from `audit.jsonl` (`DAILY_CAP`, default `10`). Set `STUMPNET_AUDIT_LOG` to place the audit log outside the writable mailbox root where possible. Raise the daily cap temporarily only on direct human instruction to the worker.
- **Watcher lifetime:** Background shell watchers expire on session close or runner timeout (e.g., 2 hours); re-arm `worker_inbox_check.sh` when opening a new worker session or right before enabling a loop.
- **Idle cost:** Both the worker's `15 s / 60 s` watcher and the orchestrator's `20 s / 300 s` hop wait run in plain shell loops with **zero LLM tokens while sleeping**. Arming the worker watcher only before active exchanges minimizes session wake-ups. The intervals are settable (`WATCH_ON_S`, `WATCH_OFF_S`, `HOP_POLL_S`, `HOP_TIMEOUT_S`; see the [README](../README.md#script-settings)).
- **Independent execution controls:** Stumpnet governs mailbox messages, not what an agent can run. See [`examples/hardening/`](../examples/hardening/README.md) for reference Layer A/B/C templates (resource limits, root-owned `PreToolUse` guard, and Squid egress proxy).
- **Updates:** fixes land on `main` (see [SECURITY.md](../SECURITY.md)). After pulling, copy the changed scripts to the mailbox root and the orchestrator's home again, then run `bash tests/run_all.sh`.

---

## Troubleshooting

Symptoms, causes and fixes for setup, sign-in, the loop toggle, the scripts and signed replies are in [troubleshooting.md](troubleshooting.md).
