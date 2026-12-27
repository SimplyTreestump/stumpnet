# Signed replies (Ed25519 recommended, HMAC-SHA256 legacy)

Signed replies stop anyone who can write to `outbox/` from passing off a fake reply as the worker's. This matters most with cloud sync (Step 9 of the [guide](GUIDE.md)), where whoever controls the synced folder can write files there.

Two modes are supported (mutually exclusive — configuring both fails closed):

- **Ed25519 (recommended):** asymmetric signatures. The worker holds the private key (`REPLY_SIGNING_KEY.pem`, mode `600`); the orchestrator holds only the public key (`reply.pub.pem`, non-group/world-writable, typically mode `644`). Even a compromised orchestrator cannot forge a worker reply.
- **HMAC-SHA256 (legacy):** symmetric shared secret (`REPLY_KEY` / `reply.key`, mode `600`). Kept for backward compatibility; prefer Ed25519 for new setups.

Signing stays off by default for backward compatibility unless a key is present or `STUMPNET_REQUIRE_SIGNED=1` is set (which fails closed on both worker and orchestrator if no key is configured).

## How verification works

- When `worker_respond.py` writes a reply with signing enabled, it writes `<reply file>.sig` atomically **before** writing `<reply file>`. The stamp covers the reply file's exact bytes (including `req_id`, `loop_id`, and `hop`).
  - Ed25519 format: `ed25519:<base64>` (64-byte raw signature encoded on one line).
  - Legacy HMAC format: `hmac-sha256:<64 hex>`.
- When `orch_hop_local.sh` or `orch_hop_gdrive.sh` verifies a reply, it accepts it only if:
  - the `.sig` sidecar exists (regular file, not a symlink) and matches the configured scheme and key over the reply's exact bytes,
  - the reply's `req_id` matches the request sent, and
  - its `loop_id` and `hop`, when present, match too.
- A reply that fails any check is reported once as `IGNORED_UNVERIFIED_REPLY` and skipped while waiting continues. If no valid reply arrives in time, the hop exits `8` (`TIMEOUT`).
- The agents never see or handle the private key; only the scripts read it.

## Turning on Ed25519 (recommended)

1. **Generate an Ed25519 keypair** on a Linux-native path accessible to the worker (keep the private key out of `inbox/`, `outbox/`, and Windows bind mounts that ignore `chmod 600`):

   ```bash
   (umask 077; mkdir -p ~/.stumpnet && openssl genpkey -algorithm ED25519 -out ~/.stumpnet/reply_signing_key.pem)
   openssl pkey -in ~/.stumpnet/reply_signing_key.pem -pubout -out /tmp/reply.pub.pem
   chmod 644 /tmp/reply.pub.pem
   ```

   On the worker side, either place the private key at `<WORKER_MAILBOX_ROOT>/REPLY_SIGNING_KEY.pem` (mode `600`) or set `STUMPNET_WORKER_SIGNING_KEY_FILE="$HOME/.stumpnet/reply_signing_key.pem"`.

2. **Copy only the public key** into the orchestrator container's home volume (default `~/.stumpnet/reply.pub.pem`, or set `STUMPNET_REPLY_PUBKEY_FILE`):

   ```bash
   docker exec -i <ORCH_CONTAINER> sh -c 'umask 022; mkdir -p ~/.stumpnet && cat > ~/.stumpnet/reply.pub.pem' < /tmp/reply.pub.pem
   rm -f /tmp/reply.pub.pem
   ```

   The hop scripts refuse to run if the public key is a symlink, not a regular file, writable by group or others, larger than 4096 bytes, malformed, or not an Ed25519 key.

3. **Require signatures (fail-closed):** set `STUMPNET_REQUIRE_SIGNED=1` on both worker and orchestrator so neither side can silently downgrade to unsigned replies if a key file disappears (`ABORT: SIGNING_REQUIRED` on the hop scripts; non-zero exit on `worker_respond.py`).

4. **Make sure `openssl` and `base64` are installed** in the orchestrator image (and `openssl` on the worker side).

5. **Test it:** run `bash demo/run_demo.sh --ed25519` from the repository and confirm both hops print `signature verified`.

## Legacy HMAC-SHA256

1. Create a 32-byte hex secret on a private Linux path (`(umask 077; openssl rand -hex 32 > REPLY_KEY)`).
2. On the worker, use `<WORKER_MAILBOX_ROOT>/REPLY_KEY` or `STUMPNET_WORKER_REPLY_KEY_FILE`. On Windows Docker bind mounts that ignore `chmod 600`, store the key on a Linux-native path inside the container and pass `STUMPNET_WORKER_REPLY_KEY_FILE`.
3. Copy the same secret to `<ORCH_HOME>/.stumpnet/reply.key` (mode `600`) or pass `STUMPNET_REPLY_KEY_FILE`.
4. Test with `bash demo/run_demo.sh --signed`.

Do **not** configure both Ed25519 and HMAC keys at the same time: both `worker_respond.py` and the hop scripts refuse with an ambiguity error (`ABORT: AMBIGUOUS_SIGNING_CONFIG` on hop scripts).

## Rotating or disabling

- **Rotate Ed25519:** generate a new keypair between loops, install the new private key on the worker, and replace `reply.pub.pem` on the orchestrator. Replies signed with the old key are ignored after rotation.
- **Disable:** remove the key files on both sides and unset `STUMPNET_REQUIRE_SIGNED`. Deleting only the worker's key causes the orchestrator to ignore every reply; deleting only the orchestrator's key while `STUMPNET_REQUIRE_SIGNED=1` causes immediate abort.

## Limits

- Signing protects replies read through the hop scripts. An orchestrator agent that reads `outbox/` directly without the scripts does not verify signatures.
- It does not protect `LOOP_STATUS.json`, which stays advisory. The worker enforces the root `LOOP_ON` either way.
- With legacy HMAC, the orchestrator passes the hex key to `openssl` on the command line; Ed25519 avoids sharing a signing secret at all.
- Never put private keys in `inbox/`, `outbox/`, synced folders, or version control.
