# Hardening examples (optional reference templates)

Stumpnet controls **communication** between an orchestrator agent and a worker
agent. It does not by itself control what a worker agent can execute on its
host or inside its container. These generic reference templates illustrate the
independent execution, privilege, and egress controls recommended alongside
stumpnet:

| File | Layer | Purpose |
| --- | --- | --- |
| `guard.example.py` | Execution hook (Layer B) | Sample `PreToolUse` guard blocking high-risk shell patterns (`pkill`/`killall`, `docker`, `su`/`sudo`, `git push`, piped downloads, reading sensitive key paths, writes outside `<WORK_DIR>`). |
| `managed-settings.example.json` | Managed settings (Layer B) | Root-owned managed-settings template disabling non-essential telemetry/error reporting and wiring `guard.example.py` as a `PreToolUse` hook. |
| `squid.example.conf` | Egress proxy (Layer C) | Minimal allowlist Squid proxy configuration for an `--internal` Docker network. Uses `/var/log/squid/access.log` because the `ubuntu/squid` worker process runs as `proxy` and cannot open `/dev/stdout`. |

## Layer A: container isolation and resource limits

Run both the orchestrator and worker in separate containers with explicit
limits, dropped capabilities, and read-only mounts wherever possible:

```bash
docker run -dit --name <WORKER_CONTAINER> \
  --user <WORKER_USER> --workdir <WORK_DIR> \
  --security-opt no-new-privileges:true \
  --cap-drop ALL \
  --pids-limit 4096 \
  --memory 32g \
  --cpus 16 \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid,size=1g \
  --network <INTERNAL_NETWORK> \
  -e HTTPS_PROXY=http://<PROXY_CONTAINER>:3128 \
  -e HTTP_PROXY=http://<PROXY_CONTAINER>:3128 \
  -v "<HOST_WORK_DIR>:<WORK_DIR>" \
  -v "<WORKER_VOLUME>:/home/<WORKER_USER>" \
  <PINNED_IMAGE_DIGEST> bash
```

Note: omit `--read-only` only if your worker toolchain requires writing
outside mounted volumes and `/tmp`. Pin container images by digest
(`image@sha256:...`) and never mount the Docker socket.

## Layer B: root-owned execution guard

Install `guard.example.py` and `managed-settings.example.json` under a
root-owned directory inside the container so the unprivileged agent user
cannot modify or disable them (for example `/etc/agent-guard/` or your agent
tool's managed-settings directory):

```bash
docker exec -u root <WORKER_CONTAINER> sh -c \
  'mkdir -p /etc/claude-code && cp <WORK_DIR>/guard.py <WORK_DIR>/managed-settings.json /etc/claude-code/ && chown -R root:root /etc/claude-code && chmod 755 /etc/claude-code && chmod 644 /etc/claude-code/*'
```

Adapt the denied paths, allowed domains, and work directory (`GUARD_WORK_DIR`,
default `/work`) to match your environment. Note: a hook guards against
accidental mistakes and simple prompt-injection slips; it is **not** a
substitute for container isolation, least-privilege OS permissions, and network
egress controls.

## Layer C: egress allowlist proxy

Create an internal Docker network so the worker has no direct outbound route,
and attach a pinned Squid proxy container that reaches only allowlisted hosts:

```bash
docker network create --internal <INTERNAL_NETWORK>
docker run -d --name <PROXY_CONTAINER> --restart unless-stopped \
  -v "<HOST_SQUID_CONF>:/etc/squid/squid.conf:ro" \
  ubuntu/squid:latest
docker network connect <INTERNAL_NETWORK> <PROXY_CONTAINER>
```

Verify from inside the worker container:
1. An allowlisted HTTPS host responds through the proxy (`200`).
2. A non-allowlisted host is denied by the proxy (`403`).
3. Direct egress bypassing the proxy (`curl --noproxy '*' ...`) fails.

## Externalized audit logging

Store `audit.jsonl` outside the worker's writable mailbox root when possible by
setting `STUMPNET_AUDIT_LOG` to a dedicated append-only path or forwarding the
JSONL stream to an external log collector.
