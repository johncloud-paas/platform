# Monitoring

This stack runs **Netdata** — host + container metrics, streamed to Netdata Cloud (`network_mode: host`) —
and **CrowdSec Manager**, the web UI for the CrowdSec engine of the core stack.

## CrowdSec Manager

**CrowdSec Manager** is available at `https://crowdsec.$HOST` (Pangolin SSO, `Member` role). It
runs in *independent* mode, so it only manages CrowdSec: alerts, decisions, allowlists, scenarios
and hub items. Do not switch it to the full-stack mode. That mode expects the stock Pangolin
installer layout and rewrites Traefik config files in place, and `startstack.sh` would overwrite
those changes when it re-renders the templates. Allowlist changes made in the UI are also
temporary: every deploy rebuilds the `johncloud` allowlist from `CROWDSEC_ALLOWLIST_IPS`.

It finds the engine by its fixed container name `crowdsec` through the Docker socket, so the core
stack must be up. Its own container is named `crowdsec_manager` (stable target for the Pangolin
healthcheck) and its state lives under `$JOHNCLOUD_ROOT/crowdsec_manager`.

## Security (CrowdSec, core stack)

Detection, blocking, and the WAF are the **CrowdSec** engine, which lives in the **`core`** stack (next
to Traefik). This section documents it here for reference; **CrowdSec Manager** (`crowdsec.$HOST`, this
stack) is the browse/admin UI for its alerts and decisions.

- **The engine + bouncer live in `core`, not here.** `core/docker-compose.yml` runs the `crowdsec`
  service; it parses Traefik's JSON access log (`$JOHNCLOUD_ROOT/traefik/logs/access.log`) with the
  `crowdsecurity/traefik` collection and exposes a WAF/AppSec listener (`crowdsec:7422`). The
  **CrowdSec bouncer** Traefik plugin (`github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin`) is
  registered in `core/traefik/static_config.template.yml` and attached as the `crowdsec@file`
  middleware on the `websecure` entrypoint (`core/traefik/dynamic_config.template.yml`), so **every**
  router — including all Pangolin-managed resources — is screened and banned IPs are dropped ahead of
  the per-resource badger/SSO chain. This replaces the former OWASP Coraza/CRS WAF (and the Thyrea UI
  that observed it).

```
client → Traefik [crowdsec@file bouncer] → service                     (core stack)
                 │ access.log (file) → crowdsec engine ── ban ──→ decisions (LAPI)
                 │                         AppSec :7422
```

### Detection vs. blocking

Blocking is **on**: the bouncer enforces CrowdSec decisions (`crowdsecMode: live`) and AppSec blocks WAF
matches (`crowdsecAppsecFailureBlock: true`). To run in observe-only mode while tuning, set
`crowdsecAppsecFailureBlock`/`crowdsecAppsecUnreachableBlock` to `false` and/or scope decisions in
`core/crowdsec/profiles.yaml`, then redeploy core. CrowdSec also pulls the community blocklist (CAPI) by
default, so known-bad IPs are blocked without any local detection.

### The bouncer API key (`CROWDSEC_BOUNCER_KEY`)

This is **not** obtained from CrowdSec — it is a pre-shared secret **you generate**, used by both ends:
the engine auto-registers a bouncer named `traefik` with it on boot (`BOUNCER_KEY_traefik`), and the
Traefik bouncer middleware authenticates to the LAPI with the same value (rendered into the gitignored
`dynamic_config.yml` via `envsubst`). No manual `cscli bouncers add` step.

1. Generate a high-entropy key:
   ```bash
   openssl rand -hex 32
   ```
2. Put it in `core/secrets.env` (in production it comes from Infisical like the other secrets):
   ```bash
   CROWDSEC_BOUNCER_KEY=<the value from step 1>
   ```
3. After deploying, verify the engine registered the bouncer:
   ```bash
   docker exec crowdsec cscli bouncers list   # `traefik` should appear, valid
   ```

> If you prefer CrowdSec to mint the key instead, run `docker exec crowdsec cscli bouncers add
> traefik` once, copy the printed key into `CROWDSEC_BOUNCER_KEY`, and drop the `BOUNCER_KEY_traefik`
> env from the `crowdsec` service. The pre-shared approach above is simpler and idempotent across
> `--force-recreate`.

### Deploy

1. Copy the env template and fill it in (`TRAEFIK_NETWORK` must match the `core` stack):
   ```bash
   cp monitoring/sample.env monitoring/.env
   ```
2. Set `CROWDSEC_BOUNCER_KEY` in `core/secrets.env` (see the section above).
3. Deploy `core` first (it owns the CrowdSec engine, the Traefik logs, and the `traefik-proxy`
   network), then this stack:
   ```bash
   ./startstack.sh core
   ./startstack.sh monitoring
   ```

### Testing the bouncer

Blocking must be tested from the **real client path** (the public internet). Requests originating from a
container on the `traefik-proxy` network are whitelisted (`clientTrustedIPs: 192.168.203.0/24`) and
**bypass the bouncer**, so a curl from a sidecar will never show a block. `crowdsecMode: live` means a
new decision takes effect immediately (per-request LAPI lookup).

**Health checks first** — confirm the plugin ↔ engine link and acquisition:

```bash
docker exec crowdsec cscli bouncers list   # `traefik` present with a recent pull
docker exec crowdsec cscli metrics         # acquisition reading access.log; bouncer call counts
./logstack.sh core traefik                         # bouncer plugin init, no plugin errors
```

**1. Manual ban (quickest, definitive).** Ban your own public IP with a short TTL so you can't lock
yourself out:

```bash
MYIP=$(curl -s https://ifconfig.me)
docker exec crowdsec cscli decisions add --ip "$MYIP" --duration 3m --type ban --reason "test"
docker exec crowdsec cscli decisions list

curl -s -o /dev/null -w '%{http_code}\n' https://dockhand.$HOST/   # -> 403 (bounced)

docker exec crowdsec cscli decisions delete --ip "$MYIP"    # lift early
curl -s -o /dev/null -w '%{http_code}\n' https://dockhand.$HOST/   # -> 200/302 again
```

**2. Organic detection (full chain: access log -> scenario -> decision -> bounce).**

```bash
for i in $(seq 1 30); do curl -s -o /dev/null -A "sqlmap/1.0" "https://dockhand.$HOST/?id=$i'"; done
docker exec crowdsec cscli alerts list      # the alert appears
docker exec crowdsec cscli decisions list   # then a ban on your IP -> subsequent requests 403
```

**3. AppSec / WAF (the Coraza replacement).**

```bash
curl -s -o /dev/null -w '%{http_code}\n' "https://dockhand.$HOST/?x=<script>alert(1)</script>"  # -> 403
docker exec crowdsec cscli metrics          # the 'Appsec' section shows the match
```
