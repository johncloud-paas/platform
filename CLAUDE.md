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

`setup_before_up.sh` sources the stack's `.env` and renders `*.template.*` files with `envsubst` into their real counterparts, then copies them under `$JOHNCLOUD_ROOT`. **The rendered outputs are gitignored** (e.g. `core/traefik/*_config.yml` from `*_config.template.yml`, `core/pangolin/config.yml` from `config.template.yml`) — edit the `*.template.*` source, never the rendered file. The host CrowdSec firewall bouncer config is the same idea but lands outside the repo: `core/scripts/migrate-fail2ban-to-crowdsec.sh` renders `core/crowdsec/firewall-bouncer.template.yaml` into `/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml`. `$JOHNCLOUD_ROOT` (from `.env`) is the persistent data root **outside the repo**; stacks write all state there.

## Service exposure is label-driven

Services are **not** wired into Traefik by hand. A container declares `pangolin.public-resources.<name>.*` labels (full-domain, protocol, port, `ssl`, `auth.sso-enabled`, `auth.sso-roles[n]`, optional healthcheck/maintenance). **Newt** (core stack) watches the Docker socket, reads these labels, and registers the resource with **Pangolin**, which pushes dynamic config to **Traefik**. `homepage.*` labels feed the dashboard. Adding a service = adding labels to its compose, then `./startstack.sh` its directory. The flows are documented as sequence diagrams in `docs/use-cases/`.

## Request path (core stack = ingress + control plane)

- **Gerbil** is the only container that binds host ports 80/443/51820 — the WireGuard gateway. **Traefik** runs with `network_mode: service:gerbil` (shared network namespace), terminates TLS (Let's Encrypt via ACME), and routes. Changing exposed ports means editing the Gerbil service.
- **Access control** has two mechanisms: the Traefik `badger` plugin middleware (validates sessions against Pangolin's own SSO) and **Authentik** `forwardAuth` (separate identity provider). A resource's `auth.sso-*` labels pick its protection.
- **IP blocking + WAF** is **CrowdSec**, the platform's single ban source: the `crowdsec` engine (core stack) parses the Traefik access log and the host sshd log (`/var/log` mounted read-only at `/var/log/host`), and runs an AppSec/WAF listener. Two bouncers enforce its decisions. The `crowdsec-bouncer-traefik-plugin` is attached as the global `crowdsec@file` middleware on the `websecure` entrypoint (see `core/traefik/static_config.template.yml` + `dynamic_config.template.yml`), so it screens **every** request ahead of the per-resource badger/Authentik chain. The host **firewall bouncer** (`crowdsec-firewall-bouncer-nftables`, root systemd daemon) polls the LAPI on `127.0.0.1:8080` every 10s and mirrors bans into its own nftables sets (`ip crowdsec` / `ip6 crowdsec6`, `input` hook, priority −10), dropping banned IPs on every port. Bans last 8760h (≈ permanent); `CROWDSEC_ALLOWLIST_IPS` feeds the `johncloud` allowlist (lockout safety). `core/setup_after_up.sh` re-registers both bouncers (`traefik`, `firewall`) from their keys and rebuilds the allowlist on every deploy. Config lives in `core/crowdsec/` (acquisition, profiles, notification, firewall-bouncer template). This replaced the former OWASP Coraza/CRS WAF and host Fail2ban. The engine has a fixed `container_name: crowdsec` (so `docker exec crowdsec cscli …`, not `core-crowdsec-1`) because **CrowdSec Manager** (`crowdsec_manager` service, `hhftechnology/crowdsec-manager:independent`, Docker socket mounted, state under `$JOHNCLOUD_ROOT/crowdsec_manager`) finds it by name. It is a web UI for alerts, decisions, allowlists, scenarios and hub items, published through Pangolin SSO at `crowdsec.$HOST`. It runs in *independent* (CrowdSec-only) mode on purpose: the full-stack mode expects the stock Pangolin installer layout (`/root/config`, a container named `traefik`, `traefik_config.yml`) and edits Traefik config in place, which conflicts with the template render step. Allowlist edits made in the UI are wiped on redeploy, because `setup_after_up.sh` rebuilds the `johncloud` allowlist from `CROWDSEC_ALLOWLIST_IPS`.
- `docker-socket-proxy` brokers read-only Docker API access; `geoipupdate` maintains the shared MaxMind GeoLite2 DBs; `certdumper` extracts certs from the ACME store.

## Rootless Docker

The platform assumes rootless Docker (`DOCKER_HOST` → `$XDG_RUNTIME_DIR/docker.sock`; README has the host setup). The one component that runs **on the host, not in a container**, is the **CrowdSec firewall bouncer** (`crowdsec-firewall-bouncer-nftables`, systemd, root). It is installed once by `sudo core/scripts/migrate-fail2ban-to-crowdsec.sh`, which also imported the former Fail2ban bans into CrowdSec, added the docker user to `adm` (so the rootless container can read `/var/log/auth.log`; needs a rootless dockerd restart from a fresh login), and purged **Fail2ban** — CrowdSec is now the single ban source, there is nothing to keep in sync. Rootless Docker installs no host DNAT rules, so client traffic for 22/80/443/51820 terminates on host sockets and the bouncer's `input` hook sees the real client IPs. The packet-IDS layer (Suricata/Snort) stays **removed** — it needs `CAP_NET_RAW` on the uplink (awkward under rootless Docker); CrowdSec is log-based and sidesteps that. See the **IP blocking + WAF** bullet under *Request path* and `monitoring/README.md`.

## Monitoring & the detection pipeline

`monitoring` runs **Netdata** (host/container metrics → Netdata Cloud, `network_mode: host`), **VictoriaLogs** (self-hosted log store, `:9428`), and **Vector**. The security chain is: the **CrowdSec** engine (core stack) parses the Traefik JSON access log and the host sshd log, pulls the community blocklist, raises bans, and two bouncers enforce them: the **Traefik bouncer** middleware (HTTP 403, plus the AppSec/WAF) and the host **nftables firewall bouncer** (all ports) — this is the detection + blocking layer that replaced the removed host Fail2ban and Coraza. On each ban CrowdSec's `http_to_vector` notification (`core/crowdsec/notifications/http.yaml`, referenced from `core/crowdsec/profiles.yaml`) POSTs the alert to **Vector**'s `http_server` source (`vector:9010`); Vector geo-enriches the offending IP from the shared GeoLite2 City+ASN mmdb (`core`'s `geoipupdate`, mounted read-only) using two `geoip` enrichment tables and writes one geo-tagged event per ban to VictoriaLogs via its native `http` sink. Geo is done in Vector (not CrowdSec) to reuse the shared mmdb and avoid pinning CrowdSec to a mmdb path. VictoriaLogs' built-in UI (vmui) is the query/browse surface, published through Pangolin SSO at `vlogs.$HOST`; events carry `country`/`city`/`asn`/`lat`/`lon`, filterable by geography (a true map panel would need Grafana or the CrowdSec Console, neither deployed). Design rationale and decisions live in `monitoring/README.md`.

> **CLAUDE.md staleness (follow-up).** The former detection pipeline (host **Fail2ban** + a Postgres `security_events`/`geoip_lookup`/`logs` schema on `core-db-1`, `geoip-sync.py`, node-exporter/cadvisor/speedtest/VictoriaTraces/PDC, and the `monitoring/tests/` fail2ban suite) was **deleted** before CrowdSec was re-introduced. References to those in this file (e.g. the `docker-socket-proxy`/`certdumper` mentions under *Request path*) are stale and describe files that no longer exist — treat them as historical until a full CLAUDE.md pass reconciles them.

## Tests

There are no automated tests (the former `monitoring/tests/` Fail2ban suite was deleted with Fail2ban). Verify the ban path by hand: `docker exec crowdsec cscli decisions add -i 203.0.113.66 -d 5m` (inert TEST-NET IP) must appear in `sudo nft list table ip crowdsec` within ~10s, and disappear after `cscli decisions delete -i 203.0.113.66`.
