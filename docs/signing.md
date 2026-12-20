# Signed replies (opt-in)

Signed replies stop anyone who can write to `outbox/` from passing off a fake reply as the worker's. This matters most with cloud sync (Step 9 of the [guide](GUIDE.md)), where whoever controls the synced folder can write files there. Signing is off by default. A setup without key files works exactly as before.

## How it works

- The worker and the orchestrator share one secret key: 32 random bytes written as 64 hex characters.
- When `worker_respond.py` writes a reply and finds `<WORKER_MAILBOX_ROOT>/REPLY_KEY`, it also writes `<reply file>.sig` next to the reply. The stamp file is written first, so it is already there when the reply appears. It holds one line: `hmac-sha256:<hex>`, the HMAC-SHA256 of the reply file's exact bytes. The reply includes its `req_id`, so the stamp also covers which request it answers.
- When `orch_hop_local.sh` or `orch_hop_gdrive.sh` finds the orchestrator's key file, it accepts a reply only if:
  - the stamp file exists and matches the HMAC of the reply's bytes,
  - the reply's `req_id` is the request it sent, and
  - its `loop_id` and `hop`, when present, match too.
- A reply that fails any check is reported once as `IGNORED_UNVERIFIED_REPLY` and skipped, and the script keeps waiting. A fake reply cannot end the wait early or block the real one. If no valid reply arrives in time, the script ends with `TIMEOUT` (exit 8).
- The agents never see or handle the key. Only the scripts read it.

## Turning it on

1. **Create the key** on the host. This uses `openssl`. `python3 -c "import secrets; print(secrets.token_hex(32))"` works too.

   ```bash
   (umask 077; openssl rand -hex 32 > "<HOST_MAILBOX_ROOT>/REPLY_KEY")
   ```
   **Windows Docker Desktop note:** Windows folders bind-mounted into a Linux worker container often report mode `0777`/`0755` and ignore `chmod 600`, which causes `worker_respond.py` to refuse `<WORKER_MAILBOX_ROOT>/REPLY_KEY`. On Windows hosts, store the worker's key on a Linux-native path inside the worker container (for example `(umask 077; mkdir -p ~/.stumpnet && openssl rand -hex 32 > ~/.stumpnet/reply.key)`) and set `STUMPNET_WORKER_REPLY_KEY_FILE="$HOME/.stumpnet/reply.key"` when calling `worker_respond.py`.

2. **Keep it out of `inbox/` and `outbox/`.** By default `worker_respond.py` reads `<WORKER_MAILBOX_ROOT>/REPLY_KEY` (next to `LOOP_ON`, never mounted into the orchestrator container and never synced), or `STUMPNET_WORKER_REPLY_KEY_FILE` when set. Never put it in `inbox/` or `outbox/`. The worker refuses to reply at all if `STUMPNET_WORKER_REPLY_KEY_FILE` is explicitly set to a missing path, or if the key file is a symlink, is not a regular file, is readable by group or others, or does not hold exactly 64 hex characters. A broken key stops replies instead of quietly sending them unsigned.

3. **Give the orchestrator a copy.** It goes in the orchestrator's own home volume, by default `/home/<ORCH_USER>/.stumpnet/reply.key`. Set `STUMPNET_REPLY_KEY_FILE` to use another path (when set explicitly, a missing file fails closed with `ABORT: REPLY_KEY_MISSING`). Pipe the key in, so the file is created by `<ORCH_USER>` with mode 600. A `chown` afterwards would not work, because the container runs with every capability dropped.

   Linux or macOS host:
   ```bash
   docker exec -i <ORCH_CONTAINER> sh -c 'umask 077; mkdir -p ~/.stumpnet && cat > ~/.stumpnet/reply.key' < "<HOST_MAILBOX_ROOT>/REPLY_KEY"
   ```
   Windows PowerShell host (adjust source path if stored in the worker container):
   ```powershell
   Get-Content "<HOST_MAILBOX_ROOT>\REPLY_KEY" | docker exec -i <ORCH_CONTAINER> sh -c 'umask 077; mkdir -p ~/.stumpnet && cat > ~/.stumpnet/reply.key'
   ```
   The hop script refuses to run if this file is a symlink, readable by group or others, or malformed.

4. **Make sure the orchestrator image has `openssl`.** The hop scripts use it to check the stamp. If you built the image without it, add it the same way the guide adds `jq` (Step 10e): install it in a temporary root container and commit the image.

5. **Test it.** Run `bash demo/run_demo.sh --signed` from the repository, or send a one-shot test through the hop script and look for `signature verified` in its output.

## Turning it off or rotating the key

- **Off:** delete the key file on both sides. Deleting only the worker's key makes the orchestrator ignore every reply, because the stamps are missing. Deleting only the orchestrator's copy makes it accept unsigned replies again.
- **Rotate:** write a new key on both sides between loops. Replies stamped with the old key are ignored after the switch.

## Limits

- Signing protects replies read through the hop scripts. An orchestrator agent that reads `outbox/` directly, without the scripts, does not check stamps.
- It does not protect `LOOP_STATUS.json`, which stays advisory. The worker enforces the root `LOOP_ON` either way.
- The orchestrator passes the key to `openssl` as a command-line argument. Inside the locked-down container only the orchestrator's own user can see its processes, but keep that in mind if you reuse the script elsewhere.
- Anyone who has the key can sign replies. Keep both copies out of anything synced, shared or committed.
