# Access a service protected by Pocket ID SSO

This scenario describes the path of a public request to a **resource protected by Pocket ID
SSO**. Compared to the unprotected service, an identity-verification step is inserted:
Traefik runs the `oidc-auth` forward-auth middleware (the `traefik-oidc-auth` plugin, an
OIDC client of **Pocket ID**) before letting the request reach the backend.

```mermaid
sequenceDiagram
  autonumber
  Internet->>HostFirewall: Allows traffic
  HostFirewall->>Gerbil: Pass https traffic
  Gerbil->>Traefik: Pass https traffic and terminate WG
  Traefik->>PocketID: Check SSO through oidc-auth MW
  PocketID->>Traefik: Permission status
  Traefik->>whoami: Terminate SSL and pass clear traffic to service
  whoami->>Traefik: Service response
  Traefik->>Gerbil: Service response
  Gerbil->>Internet: Service response
```

## Step-by-step walkthrough

1. **Internet → HostFirewall — `Allows traffic`.** The client's request arrives on the machine.
   The host nftables firewall, fed by the **CrowdSec firewall bouncer**, drops it if the source
   IP address is banned by CrowdSec; otherwise the traffic goes through.

2. **HostFirewall → Gerbil — `Pass https traffic and terminate WG`.** The HTTPS traffic reaches
   **Gerbil**, the ingress gateway, which terminates the WireGuard tunnel and forwards the
   traffic.

3. **Gerbil → Traefik — `Pass traffic`.** Gerbil hands the traffic to **Traefik** (reverse
   proxy) via the shared network namespace.

4. **Traefik → Pocket ID — `Check SSO through oidc-auth MW`.** Since the resource is protected,
   Traefik applies the **`oidc-auth`** forward-auth middleware (`oidc-auth@file`, the
   `traefik-oidc-auth` plugin). Acting as an OIDC client of **Pocket ID** (`auth.$HOST`), it
   checks for a valid session: if none exists it starts the OIDC authorization-code flow and
   redirects the browser to the Pocket ID login page (passkey sign-in), then handles the
   `/oidc/callback` return.

5. **Pocket ID → Traefik — `Permission status`.** Pocket ID returns the authentication result:
   - an **unauthenticated** request → redirect to the Pocket ID login page;
   - an **authenticated** request → the middleware establishes its session cookie and Traefik
     continues to the backend (next step).

6. **Traefik → whoami — `Terminate SSL and pass clear traffic to service`.** Once access is
   validated, Traefik terminates TLS and forwards the request in clear to the `whoami`
   backend container.

7. **whoami → Traefik — `Service response`.** The service processes the request and returns
   its response to Traefik.

8. **Traefik → Gerbil — `Service response`.** Traefik re-encrypts the response and forwards
   it to Gerbil.

9. **Gerbil → Internet — `Service response`.** Gerbil returns the response to the
   authenticated client.

## Wiring the middleware

The middleware is defined in `core/traefik/oidc-auth.template.yaml` and rendered (envsubst)
by `core/scripts/configure-core.sh` into `$JOHNCLOUD_ROOT/traefik/conf.d/rules/oidc-auth.yml`,
so Traefik's file provider loads it as `oidc-auth@file`. The `traefik-oidc-auth` plugin is
declared in `core/traefik/static_config.template.yml` under `experimental.plugins`.

To protect a resource with it:

1. In **Pocket ID** (`auth.$HOST`), create an OIDC client with the callback URL
   `https://<protected-domain>/oidc/callback` and grant the allowed users/groups access.
2. Put its credentials in the core stack secrets as `POCKETID_CLIENT_ID` /
   `POCKETID_CLIENT_SECRET`, then redeploy core (`./startstack.sh core`) so the middleware is
   re-rendered.
3. Reference `oidc-auth@file` as a middleware on the resource's router.
