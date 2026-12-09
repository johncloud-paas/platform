# Monitoring

This stack carries two independent observability concerns:

1. **Netdata** — host + container metrics, streamed to Netdata Cloud (`network_mode: host`).
2. **Security event monitoring** — the self-hosted plane for CrowdSec detections/bans: `victorialogs`
   and `vector`, on the shared `traefik-proxy` network.

## Security event monitoring (CrowdSec → VictoriaLogs)

Detection, blocking, and the WAF are the **CrowdSec** engine, which lives in the **`core`** stack (next
to Traefik). This stack is the read-only monitoring plane that geolocates and stores what CrowdSec bans.

- **The engine + bouncer live in `core`, not here.** `core/docker-compose.yml` runs the `crowdsec`
  service; it parses Traefik's JSON access log (`$JOHNCLOUD_ROOT/traefik/logs/access.log`) with the
  `crowdsecurity/traefik` collection and exposes a WAF/AppSec listener (`crowdsec:7422`). The
  **CrowdSec bouncer** Traefik plugin (`github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin`) is
  registered in `core/traefik/static_config.template.yml` and attached as the `crowdsec@file`
  middleware on the `websecure` entrypoint (`core/traefik/dynamic_config.template.yml`), so **every**
  router — including all Pangolin-managed resources — is screened and banned IPs are dropped ahead of
  the per-resource badger/SSO chain. This replaces the former OWASP Coraza/CRS WAF (and the Thyrea UI
  that observed it).
- **This stack is the geo dashboard.** On each ban CrowdSec's `http_to_vector` notification
  (`core/crowdsec/notifications/http.yaml`) POSTs the alert to `vector:9010`. `vector` geo-enriches the
  offending IP from the shared GeoLite2 DBs (city → country/lat-lon, ASN → network) and writes one event
  to `victorialogs`. VictoriaLogs' built-in UI (vmui) is the query/browse surface.

```
client → Traefik [crowdsec@file bouncer] → service                     (core stack)
                 │ access.log (file) → crowdsec engine ── ban ──┐
                 │                         AppSec :7422          │ POST /9010
                 └──────────────────────────────────────────────┤→ vector → victorialogs   (this stack)
                                                                       (geo-enrich IP)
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
   docker exec core-crowdsec-1 cscli bouncers list   # `traefik` should appear, valid
   ```

> If you prefer CrowdSec to mint the key instead, run `docker exec core-crowdsec-1 cscli bouncers add
> traefik` once, copy the printed key into `CROWDSEC_BOUNCER_KEY`, and drop the `BOUNCER_KEY_traefik`
> env from the `crowdsec` service. The pre-shared approach above is simpler and idempotent across
> `--force-recreate`.

### Deploy

1. Copy the env template and fill it in (`HOST`/`TRAEFIK_NETWORK` must match the `core` stack):
   ```bash
   cp monitoring/sample.env monitoring/.env
   ```
2. Set `CROWDSEC_BOUNCER_KEY` in `core/secrets.env` (see the section above).
3. Deploy `core` first (it owns the CrowdSec engine, the Traefik logs, the GeoLite2 database, and the
   `traefik-proxy` network), then this stack:
   ```bash
   ./startstack.sh core
   ./startstack.sh monitoring
   ```

The security dashboard is VictoriaLogs' vmui, published at `https://vlogs.$HOST/select/vmui/` behind
Pangolin SSO. Query geolocalised bans, e.g. `decision:ban | stats by (country)` or
`job:crowdsec scenario:*http-probing*`.

### Testing the bouncer

Blocking must be tested from the **real client path** (the public internet). Requests originating from a
container on the `traefik-proxy` network are whitelisted (`clientTrustedIPs: 192.168.203.0/24`) and
**bypass the bouncer**, so a curl from a sidecar will never show a block. `crowdsecMode: live` means a
new decision takes effect immediately (per-request LAPI lookup).

**Health checks first** — confirm the plugin ↔ engine link and acquisition:

```bash
docker exec core-crowdsec-1 cscli bouncers list   # `traefik` present with a recent pull
docker exec core-crowdsec-1 cscli metrics         # acquisition reading access.log; bouncer call counts
./logstack.sh core traefik                         # bouncer plugin init, no plugin errors
```

**1. Manual ban (quickest, definitive).** Ban your own public IP with a short TTL so you can't lock
yourself out:

```bash
MYIP=$(curl -s https://ifconfig.me)
docker exec core-crowdsec-1 cscli decisions add --ip "$MYIP" --duration 3m --type ban --reason "test"
docker exec core-crowdsec-1 cscli decisions list

curl -s -o /dev/null -w '%{http_code}\n' https://dockhand.$HOST/   # -> 403 (bounced)

docker exec core-crowdsec-1 cscli decisions delete --ip "$MYIP"    # lift early
curl -s -o /dev/null -w '%{http_code}\n' https://dockhand.$HOST/   # -> 200/302 again
```

**2. Organic detection (full chain: access log -> scenario -> decision -> bounce).**

```bash
for i in $(seq 1 30); do curl -s -o /dev/null -A "sqlmap/1.0" "https://dockhand.$HOST/?id=$i'"; done
docker exec core-crowdsec-1 cscli alerts list      # the alert appears
docker exec core-crowdsec-1 cscli decisions list   # then a ban on your IP -> subsequent requests 403
```

**3. AppSec / WAF (the Coraza replacement).**

```bash
curl -s -o /dev/null -w '%{http_code}\n' "https://dockhand.$HOST/?x=<script>alert(1)</script>"  # -> 403
docker exec core-crowdsec-1 cscli metrics          # the 'Appsec' section shows the match
```

**4. Confirm the geo event reached monitoring.** After any ban:

```bash
./logstack.sh monitoring vector                     # shows the inbound POST from CrowdSec
# then query vmui at https://vlogs.$HOST/select/vmui/  ->  job:crowdsec
```

### Notes

- `vector/vector.yaml` receives CrowdSec alerts on an `http_server` source and ships one geo-enriched
  event per ban to VictoriaLogs. GeoIP is done here (not in CrowdSec) to reuse the shared mmdb Vector
  already mounts and avoid pinning CrowdSec to a specific mmdb path.
- GeoIP enrichment reuses the shared `GeoLite2-City.mmdb` / `GeoLite2-ASN.mmdb` that core's `geoipupdate`
  maintains under `$JOHNCLOUD_ROOT/traefik/GeoLite2`; this stack runs no `geoipupdate` of its own.
- VictoriaLogs here is dedicated to security events. vmui filters and aggregates by the geo fields
  (`country`, `city`, `asn`, `lat`/`lon`); a true world-map panel would need Grafana or the CrowdSec
  Console (not deployed) — the events are geo-tagged either way, so a map can be added later without
  changing the pipeline.
