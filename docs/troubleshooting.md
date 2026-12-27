# stumpnet Troubleshooting

Symptoms, causes and fixes for the setup in [GUIDE.md](GUIDE.md), then for the scripts in [`scripts/`](../scripts) and [signed replies](signing.md). For script settings and known limits, see the [README](../README.md#known-limits). To report a security problem, see [SECURITY.md](../SECURITY.md).

## Setup and operation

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

## Notes on the reference scripts

| Symptom | Cause | Fix |
| --- | --- | --- |
| A hop script stops with `ABORT: REQUEST_FILE_TOO_LARGE` | The finished request file (body plus JSON fields and escaping) would be over 16384 bytes. `worker_inbox_check.sh` only reads files of 16384 bytes or less (`find -size -17k`), so a larger one would be skipped without a word. | Shorten the body. Quotes, backslashes and control characters take extra bytes once escaped. |
| A request written by hand or by another tool is never picked up | The file is over 16384 bytes, or its name does not match `<YYYYMMDDTHHMMSSZ>_<req_id>.json`. The watcher skips such files without reading them. | Keep the whole file within 16384 bytes and use the exact name format. |
| A hop script prints `IGNORED_UNVERIFIED_REPLY` and then `TIMEOUT` | Signed replies are on at the orchestrator, but the reply's `.sig` stamp is missing or wrong: the worker has no `REPLY_KEY`, the two keys differ, the reply was changed, or it names another request. | Check that both key files hold the same 64 hex characters ([signing.md](signing.md)). To turn signing off, delete both key files. |
| A hop script stops with `ABORT: REPLY_KEY_...`, `ABORT: REPLY_PUBKEY_...`, `ABORT: OPENSSL_MISSING`, or `ABORT: BASE64_MISSING` | The orchestrator's signing key file is a symlink, has unsafe permissions (`chmod 600` for HMAC `reply.key`; no group/other write such as `chmod 644` for Ed25519 `reply.pub.pem`), is malformed, or `openssl`/`base64` is missing. | Recreate the key file as described in [signing.md](signing.md), and ensure `openssl` (plus `base64` for Ed25519) is installed in the orchestrator image. |
| A hop script stops with `ABORT: SIGNING_REQUIRED` or `ABORT: AMBIGUOUS_SIGNING_CONFIG` | `STUMPNET_REQUIRE_SIGNED=1` is set with no signing key configured, or both Ed25519 and legacy HMAC key files are present at the same time. | Configure exactly one signing scheme (Ed25519 recommended) or unset `STUMPNET_REQUIRE_SIGNED` for unsigned local testing. |
| `worker_respond.py reply` exits with a `REPLY_KEY` or `REPLY_SIGNING_KEY.pem` message and writes nothing | The worker's key file is a symlink, not a regular file, readable by group or others (common on Windows Docker bind mounts where `chmod 600` has no effect), malformed, both schemes are configured, `STUMPNET_REQUIRE_SIGNED=1` with no key, or the explicit env override points to a missing file. | Fix permissions with `chmod 600` or recreate the key; on Windows Docker bind mounts, store the private key on a Linux path inside the worker container and set `STUMPNET_WORKER_SIGNING_KEY_FILE` (or `STUMPNET_WORKER_REPLY_KEY_FILE` for legacy HMAC) ([signing.md](signing.md)). |
| `worker_inbox_check.sh` prints `OFF error` as the loop state | `loop_state.py` could not run or crashed, for example because `outbox/` is missing or not writable for the mirror. | Confirm `python3` is on `PATH` in the worker container and that `<WORKER_MAILBOX_ROOT>/outbox` exists and is writable by the worker. |
| `demo/run_demo.sh` or a test stops with `Missing jq` or `command not found` | The demo and tests need Linux (or WSL) with `python3`, `jq` and GNU coreutils, plus `openssl` for signing. | Install the missing tool and run again. |
| `find: unknown predicate -printf` or `date: illegal option -- d` | The scripts use GNU `find`, `date` and `stat` (Linux containers). | Run them inside Linux containers as the guide describes, not directly on macOS. |
