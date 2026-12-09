# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

JohnCloud Platform is a self-hosted PaaS for a **single Ubuntu node running rootless Docker**. There is no application source to compile — the repo is a set of independent **Docker Compose stacks** plus the shell glue that renders their config and brings them up.

**Language policy: English is mandatory across the entire repository** — all documentation, README, `docs/`, code comments, and commit messages. Some existing docs (e.g. the README and `docs/`) are still in French; translate them to English when you touch them, and write any new content in English.

## Stacks & orchestration

Each top-level directory with a `docker-compose.yml` is a stack: `core`, `monitoring`, `authentik`, `backup`, `homepage`. A stack directory may also contain `sample.env` (committed template), `.env` (gitignored, real secrets), and optional `setup_before_up.sh` / `setup_after_up.sh` lifecycle hooks.

Four root scripts operate on a stack **directory** (not a name):

```bash
./startstack.sh <stack-dir> [service]   # pull → down → setup_before_up → up -d --force-recreate --remove-orphans → setup_after_up → logs -f [service]
./stopstack.sh  <stack-dir>             # compose down
./psstack.sh    <stack-dir>             # compose ps
./logstack.sh   <stack-dir> [service]   # compose logs -f
```

`startstack.sh` is the canonical deploy path — run it after editing a stack's compose or templates so the `setup_before_up.sh` render step re-runs.

## Config is generated, not committed

`setup_before_up.sh` sources the stack's `.env` and renders `*.template.*` files with `envsubst` into their real counterparts, then copies them under `$JOHNCLOUD_ROOT`. **The rendered outputs are gitignored** (e.g. `core/traefik/*_config.yml` from `*_config.template.yml`, `core/pangolin/config.yml` from `config.template.yml`) — edit the `*.template.*` source, never the rendered file. The host Fail2ban config is the same idea but lands outside the repo: `monitoring/scripts/install-host-security.sh` renders `monitoring/fail2ban/jail.template.local` into `/etc/fail2ban/jail.local`. `$JOHNCLOUD_ROOT` (from `.env`) is the persistent data root **outside the repo**; stacks write all state there.

## Service exposure is label-driven

Services are **not** wired into Traefik by hand. A container declares `pangolin.public-resources.<name>.*` labels (full-domain, protocol, port, `ssl`, `auth.sso-enabled`, `auth.sso-roles[n]`, optional healthcheck/maintenance). **Newt** (core stack) watches the Docker socket, reads these labels, and registers the resource with **Pangolin**, which pushes dynamic config to **Traefik**. `homepage.*` labels feed the dashboard. Adding a service = adding labels to its compose, then `./startstack.sh` its directory. The flows are documented as sequence diagrams in `docs/use-cases/`.

## Request path (core stack = ingress + control plane)

- **Gerbil** is the only container that binds host ports 80/443/51820 — the WireGuard gateway. **Traefik** runs with `network_mode: service:gerbil` (shared network namespace), terminates TLS (Let's Encrypt via ACME), and routes. Changing exposed ports means editing the Gerbil service.
- **Access control** has two mechanisms: the Traefik `badger` plugin middleware (validates sessions against Pangolin's own SSO) and **Authentik** `forwardAuth` (separate identity provider). A resource's `auth.sso-*` labels pick its protection.
- **IP blocking + WAF** is **CrowdSec**: the `crowdsec` engine (core stack) parses the Traefik access log and runs an AppSec/WAF listener; the `crowdsec-bouncer-traefik-plugin` is attached as the global `crowdsec@file` middleware on the `websecure` entrypoint (see `core/traefik/static_config.template.yml` + `dynamic_config.template.yml`), so it screens **every** request ahead of the per-resource badger/Authentik chain. Config lives in `core/crowdsec/` (acquisition, profiles, notification). This replaced the former OWASP Coraza/CRS WAF.
- `docker-socket-proxy` brokers read-only Docker API access; `geoipupdate` maintains the shared MaxMind GeoLite2 DBs; `certdumper` extracts certs from the ACME store.

## Rootless Docker

The platform assumes rootless Docker (`DOCKER_HOST` → `$XDG_RUNTIME_DIR/docker.sock`; README has the host setup). The one component that runs **on the host, not in a container**, is **Fail2ban**: `monitoring/scripts/install-host-security.sh` installs it via apt, renders `monitoring/fail2ban/jail.template.local` into `/etc/fail2ban/jail.local` with `envsubst`, copies the custom filters into `/etc/fail2ban/filter.d/`, and enables the systemd service. It reads the systemd journal (host units, plus container stdout/stderr via the journald log driver) and the Traefik access log. Caveat under rootless Docker: container logs land in the *user* journal, which Fail2ban's systemd backend skips by default (`SYSTEM_ONLY`), so the `docker-apps` jail must opt in with `journalflags = 1` + `journalmatch = _SYSTEMD_USER_UNIT=docker.service` (matches all containers, excludes host sshd) — without it that jail sees no container logs and silently shadows host sshd lines. The former packet-IDS layer (Suricata/Snort) stays **removed** — a packet IDS needs `CAP_NET_RAW` on the uplink (awkward under rootless Docker). **CrowdSec**, by contrast, is re-introduced as a **Traefik bouncer** (not a packet IDS): it runs as an ordinary rootless container reading the Traefik access log, so it sidesteps that objection and restores automated IP blocking (which left with Fail2ban). See the **IP blocking + WAF** bullet under *Request path* and `monitoring/README.md`.

## Monitoring & the detection pipeline

`monitoring` runs **Netdata** (host/container metrics → Netdata Cloud, `network_mode: host`), **VictoriaLogs** (self-hosted log store, `:9428`), and **Vector**. The security chain is: the **CrowdSec** engine (core stack) parses the Traefik JSON access log and the community blocklist, raises bans, and the **Traefik bouncer** middleware enforces them (DROP = HTTP 403) plus runs the AppSec/WAF — this is the detection + blocking layer that replaced the removed Fail2ban/nftables and Coraza. On each ban CrowdSec's `http_to_vector` notification (`core/crowdsec/notifications/http.yaml`, referenced from `core/crowdsec/profiles.yaml`) POSTs the alert to **Vector**'s `http_server` source (`vector:9010`); Vector geo-enriches the offending IP from the shared GeoLite2 City+ASN mmdb (`core`'s `geoipupdate`, mounted read-only) using two `geoip` enrichment tables and writes one geo-tagged event per ban to VictoriaLogs via its native `http` sink. Geo is done in Vector (not CrowdSec) to reuse the shared mmdb and avoid pinning CrowdSec to a mmdb path. VictoriaLogs' built-in UI (vmui) is the query/browse surface, published through Pangolin SSO at `vlogs.$HOST`; events carry `country`/`city`/`asn`/`lat`/`lon`, filterable by geography (a true map panel would need Grafana or the CrowdSec Console, neither deployed). Design rationale and decisions live in `monitoring/README.md`.

> **CLAUDE.md staleness (follow-up).** The former detection pipeline (host **Fail2ban** + a Postgres `security_events`/`geoip_lookup`/`logs` schema on `core-db-1`, `geoip-sync.py`, node-exporter/cadvisor/speedtest/VictoriaTraces/PDC, and the `monitoring/tests/` fail2ban suite) was **deleted** before CrowdSec was re-introduced. References to those below (e.g. the *Config is generated* `install-host-security.sh` line, the `docker-socket-proxy`/`certdumper` mentions under *Request path*, and the *Tests* section) are stale and describe files that no longer exist — treat them as historical until a full CLAUDE.md pass reconciles them.

## Tests

The only automated tests cover the Fail2ban detection + ban pipeline (`monitoring/tests/`):

```bash
cd monitoring
./tests/run.sh            # offline suite — safe, no root, deterministic
sudo ./tests/run.sh --live  # also the invasive end-to-end ban test (needs root + fail2ban up)
```

The offline suite is two scripts: `test_config_sanity.sh` validates the committed jail template, filters, installer, and `sample.env`; `test_filter_regex.sh` runs `fail2ban-regex` over the fixtures in `tests/fixtures/` to assert the `traefik-access`/`docker-apps` filters match malicious lines and ignore benign ones. Both **skip green** (not fail) when `fail2ban-regex`/`fail2ban-client` is absent; install `fail2ban` locally so they actually run. The live test (`tests/live/test_e2e_ban.sh`) is pre-flight-gated (root, running `fail2ban.service`, ≥1 jail), always targets the inert TEST-NET IP `203.0.113.66`, checks both the manual-ban firewall path and an organic ban through a throwaway jail that reuses the committed filter, and cleans up via a trap. Shared assertion helpers live in `tests/lib/assert.sh`. Tests read the **committed** config, not rendered copies.
