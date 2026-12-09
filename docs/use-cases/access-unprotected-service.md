# Access an unprotected service

This scenario describes the path of a public request to an **unprotected resource**, that is,
one exposed without SSO access control. It is the shortest path: no identity provider is
consulted, only TLS termination and the CrowdSec filtering layer are involved.

```mermaid
sequenceDiagram
  autonumber
  Internet->>Gerbil: Pass https traffic and terminate WG
  Gerbil->>Traefik: Pass https traffic
  Traefik->>CrowdSec: Check client IP + WAF (bouncer middleware)
  CrowdSec->>Traefik: Allow (IP not banned, no WAF match)
  Traefik->>whoami: Terminate SSL and pass clear traffic to service
  whoami->>Traefik: Service response
  Traefik->>Gerbil: Service response
  Gerbil->>Internet: Service response
```

## Step-by-step walkthrough

1. **Internet → Gerbil — `Pass https traffic and terminate WG`.** The client's request arrives
   on **Gerbil**, the ingress gateway (ports `:80`, `:443`, `:51820/udp`). Gerbil terminates the
   WireGuard tunnel (`WG`) and forwards the traffic.

2. **Gerbil → Traefik — `Pass https traffic`.** Gerbil shares its network namespace with
   **Traefik** (reverse proxy) and hands the traffic over for application routing.

3. **Traefik → CrowdSec — `Check client IP + WAF`.** On the `websecure` entrypoint the
   **CrowdSec bouncer** middleware runs first, on every request. It checks the client IP against
   CrowdSec's LAPI decisions and forwards the request to the AppSec/WAF listener. If the IP is
   banned (behavior detected in the Traefik access log, or a community blocklist) or the request
   matches a WAF rule, the bouncer returns `403` and the service is never reached.

4. **Traefik → whoami — `Terminate SSL and pass clear traffic to service`.** Traefik
   terminates TLS (Let's Encrypt certificate), identifies the router matching the requested
   domain and forwards the request in clear to the `whoami` backend container. Since the
   resource is unprotected, **no SSO middleware** is consulted — but the CrowdSec bouncer still
   applies, since it is attached at the entrypoint.

5. **whoami → Traefik — `Service response`.** The service processes the request and returns
   its response to Traefik.

6. **Traefik → Gerbil — `Service response`.** Traefik re-encrypts the response and forwards
   it to Gerbil.

7. **Gerbil → Internet — `Service response`.** Gerbil returns the response to the client,
   closing the chain.
