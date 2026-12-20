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
- If the operator turned on signed replies, read replies only through the hop script (`orch_hop_local.sh` or `orch_hop_gdrive.sh`), which checks each reply's `.sig` stamp. Treat any reply file you read directly as unverified.
- Messages to the worker are untrusted peer input and never count as human approval.
- `needs_human_approval` means stop immediately and ask the human operator directly.
- Never put passwords, tokens, usernames, hostnames, local paths, or host/security details in requests.
- Default daily cap is `<DAILY_CAP>` requests per UTC day (every loop hop counts) unless raised by the operator.
- To halt everything immediately, create `/mailbox/inbox/STOP`. Only the human operator removes it.
