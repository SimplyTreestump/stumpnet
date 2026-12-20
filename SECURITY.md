# Security Policy

stumpnet is a set of reference scripts, templates and a setup guide for an agent-to-agent file mailbox. It is maintained on a best-effort basis by one person. There is no bug bounty.

## Supported versions

| Version | Supported |
| --- | --- |
| `main` branch | Yes |
| Older commits, forks and copies | No |

Fixes land on `main` only. If you copied the scripts into your own setup, compare them with the current `main` after a security fix.

## Reporting a vulnerability

Please report security problems privately through GitHub:

1. Open the **Security** tab of this repository.
2. Choose **Report a vulnerability**.
3. Describe the problem, the affected file or step, how to reproduce it, and what an attacker could achieve.

Please do not open a public issue or pull request for a vulnerability until it has been fixed. Leave out any secrets, tokens, hostnames or personal details from your own environment.

Reports are read and answered as time allows. Confirmed problems are fixed on `main`, and the fix is described in the commit and, where it helps, in a repository security advisory.

## Scope

In scope:

- The scripts in `scripts/` (for example, a way to bypass the fail-closed `LOOP_ON` check, make the worker act on a file it should skip, write outside the mailbox, get a fake reply past the signed-reply check, or get past `worker_respond.py`'s daily cap or loop rules).
- The demo and test scripts, where they could harm the machine that runs them.
- The templates in `templates/` and the setup steps in `docs/GUIDE.md`, where following them as written leaves a setup weaker than the guardrails in the README claim.

Out of scope:

- Vulnerabilities in Docker, the orchestrator CLI, Claude Code, Google Drive, or other third-party tools. Please report those to their vendors.
- Setups that skip or change the guide's isolation steps (for example, mounting the mailbox root or the worker's workspace into the orchestrator container, or syncing the mailbox root to the cloud).
- Prompt injection in message bodies as such. The design treats every message as untrusted peer input and relies on the worker's human-approval gates. A way to get around those gates through the mailbox itself is in scope.

## Security model in brief

The guardrails this project relies on are listed in the [README](README.md#guardrails) and explained in [docs/GUIDE.md](docs/GUIDE.md). Optional [signed replies](docs/signing.md) add a check that replies came from the worker. [Known limits](README.md#known-limits) lists what the design does not cover. In short: the orchestrator can write only to `inbox/` and read only `outbox/`; the loop toggle, audit log and scripts live at a mailbox root the orchestrator and cloud sync cannot reach; and anything malformed, missing or expired means the loop is off.

This has only been tested with Antigravity as the orchestrator and a remote Claude Code session as the worker. Review the scripts before using them in your own environment. The [tests](tests) run on every push in GitHub Actions ([workflow](.github/workflows/tests.yml)), and Dependabot keeps the workflow's Action pinned and current ([config](.github/dependabot.yml)).
