# Monitoring

This stack carries two independent observability concerns:

1. **Netdata** — host + container metrics, streamed to Netdata Cloud (`network_mode: host`).
2. **WAF observability (Thyrea)** — a dashboard for the Web Application Firewall: `victorialogs`,
   `vector`, and the `engine` UI, on the shared `traefik-proxy` network.

## WAF observability

The firewall is the **OWASP Coraza** engine driven by the **OWASP Core Rule Set (CRS v4)**, running as
a Traefik WASM plugin. The three services here are the read-only monitoring plane on top of it.

- **The WAF middleware lives in the `core` stack, not here.** `core/traefik/static_config.template.yml`
  registers the Coraza plugin (`github.com/jcchavezs/coraza-http-wasm-traefik`) and attaches the
  `coraza@file` middleware to the `websecure` entrypoint, so **every** router — including all
  Pangolin-managed resources — is screened without touching Pangolin's per-resource badger/SSO chain.
  `core/traefik/dynamic_config.template.yml` defines the `coraza` middleware and its CRS directives.
- **This stack is the dashboard.** Coraza rule matches surface in Traefik's application log (stdout) and
  every request is recorded in Traefik's JSON access log (`$JOHNCLOUD_ROOT/traefik/logs/access.log`).
  `vector` correlates the two into one `AuditEvent` per request (joined on `client-ip | request-uri`) and
  writes it to `victorialogs`. The `engine` container serves a web UI that queries VictoriaLogs.

```
client → Traefik [Coraza WAF] → service          (core stack)
                 │ app log (stdout) ─┐
                 │ access log (file) ─┤→ vector → victorialogs → engine UI   (this stack)
```

### Detection vs. blocking

Coraza ships in **DetectionOnly** mode: matches are logged and shown in the UI, but requests are **never
blocked**. Run it in front of live traffic, watch the dashboard, tune out false positives, then enforce.
In this mode a CRS match surfaces in the UI as **`detected`** (amber) — "would block, but didn't" — not
`block`. Only when Coraza is actually enforcing does a match become `block` (red).

To enforce, edit `core/traefik/dynamic_config.template.yml`, change the last Coraza directive from
`SecRuleEngine DetectionOnly` to `SecRuleEngine On`, then redeploy core: `./startstack.sh core`.

> **Keep the two mode switches in sync.** `SecRuleEngine` in the core stack is the *real* enforcement
> switch; `THYREA_WAF_MODE` in `monitoring/.env` is a monitoring-side mirror that tells Vector/the UI
> whether to label matches `detected` vs `block`. When you flip `SecRuleEngine` to `On`, set
> `THYREA_WAF_MODE=On` too (and vice versa), or the dashboard verdict will disagree with reality.

### Deploy

1. Copy the env template and fill it in (`HOST`/`TRAEFIK_NETWORK` must match the `core` stack):
   ```bash
   cp monitoring/sample.env monitoring/.env
   ```
2. Build the engine image. Its Dockerfile copies the sibling `thyrea-contract` module, so the build
   context must be the parent of the thyrea-engine checkout:
   ```bash
   cd /home/yann/repos/thyrea
   docker build -t johncloud/thyrea-engine:local -f thyrea-engine/Dockerfile .
   ```
   (Override the tag with `THYREA_ENGINE_IMAGE` in `.env` if you publish it elsewhere.)
3. Deploy `core` first (it owns the Traefik logs, the GeoLite2 database, and the `traefik-proxy` network),
   then this stack:
   ```bash
   ./startstack.sh core
   ./startstack.sh monitoring
   ```

The UI is published at `https://thyrea.$HOST`, behind Pangolin SSO (the engine has no auth of its own).

### Notes

- `vector/vector.yaml` is adapted from `thyrea-engine/deploy/vector/vector.yaml`: the Coraza stream is read
  from the `core-traefik-1` container's stdout (`docker_logs`) while the access stream is read from the
  shared access-log file, and the access filter matches the `websecure` entrypoint. See the comments in the
  file.
- GeoIP enrichment reuses the shared `GeoLite2-City.mmdb` that core's `geoipupdate` maintains under
  `$JOHNCLOUD_ROOT/traefik/GeoLite2`; this stack runs no `geoipupdate` of its own.
- VictoriaLogs here is dedicated to the WAF dashboard.
