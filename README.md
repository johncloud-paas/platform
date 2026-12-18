# JohnCloud Platform

## Platform architecture

![Core architecture](docs/platform-architecture.png)

> Editable source: [`docs/platform-architecture.drawio`](docs/platform-architecture.drawio) —
> open with [diagrams.net](https://app.diagrams.net), the VS Code *Draw.io Integration* extension,
> or draw.io desktop. Re-export `platform-architecture.png` from there after editing.

The diagram is read around a central block, **CORE · INGRESS + CONTROL PLANE**, which
groups the ingress and the control plane.

**Ingress.** Clients (browsers, WireGuard peers) reach the platform over `HTTPS·WG` on
**Gerbil**, the gateway (ports `:80`, `:443`, `:51820/udp`, WireGuard tunnel). Gerbil
shares its network namespace (`SHARED NETNS`) with **Traefik**, the reverse proxy (HTTP
provider, ACME + certdumper), which terminates TLS and routes the traffic.

**Control plane.** **Pangolin** (`resources` API + dashboard) provides the configuration to
Traefik (`CONFIG`). Its site agent **Newt** establishes the WireGuard tunnel and watches
the stacks' Docker labels.

**Label-driven configuration.** The example stack **whoami** (`WHOAMI · EXAMPLE STACK`,
docker-compose) illustrates the mechanism: the `traefik/whoami` container carries no
hard-coded route, only `pangolin.public-resources.*` labels (domain `$HOST`, port `80`,
`ssl=true`, healthcheck, maintenance page). Newt reads these `DOCKER LABELS` (dashed arrow
from whoami), `REGISTER`s the resource with Pangolin, which then pushes the configuration to
Traefik. The public request then follows the end-to-end route highlighted in orange
(Gerbil → Traefik → whoami). Adding a service therefore comes down to declaring these labels
on its stack.

**Access control (`badger` middleware).** Traefik loads the `badger` plugin
(`github.com/fosrl/badger`), applied as middleware on the Pangolin routers and on the
exposed resources. On every request, `badger` queries Pangolin (`VERIFY`) to validate the
session and permissions: an unauthenticated request is redirected to the SSO login page, an
authorized request continues to the backend. It is what distinguishes public resources from
protected resources declared via the labels.

**Other destinations.** Traefik also serves:

- **Pocket ID** (*SSO · Identity*, `pocketid` · `:1411`, PostgreSQL on `core-db`) — passkey
  OIDC identity provider published at `auth.$HOST`. Apps federate to it directly over OIDC
  (e.g. Homepage), and Traefik wires it in as the `oidc-auth` forward-auth middleware
  (`FORWARD-AUTH`, the `traefik-oidc-auth` plugin) for resources protected directly by
  Pocket ID SSO.
- **Backup** (*DB · Files*, `databasus` · `duplicati`) — backup of databases and files.

**Observability & security.** **Netdata** collects host/container metrics (→ Netdata Cloud).
Security is **CrowdSec** (core stack), the single ban source: the engine parses the Traefik
access log and the host sshd log (`/var/log/auth.log`) and runs an AppSec/WAF. Two bouncers enforce
its 1-year bans: the **Traefik bouncer** middleware (HTTP 403 on every request) and the host
**nftables firewall bouncer** (drops banned IPs on every port, SSH included; installed by
`core/scripts/migrate-fail2ban-to-crowdsec.sh`). **CrowdSec Manager**
(`crowdsec.$HOST`, Pangolin SSO, monitoring stack) is the web UI for CrowdSec alerts, decisions and allowlists. This replaced the
former host Fail2ban and Suricata.

The legend distinguishes the *focal / example* (orange), *service*, *ingress* and *stack
(docker-compose)* blocks, as well as the arrow types: example route (orange), http / config
(solid blue) and observation (dashed blue).

## Getting started

Set up a new host in this order:

1. **Host prerequisites** — rootless Docker and the `traefik-proxy` network: see
   [Setting up rootless Docker](#setting-up-rootless-docker) below.
2. **Core stack** — follow the step-by-step tutorial in [`core/README.md`](core/README.md):
   Infisical (secrets), configuration, deployment, Pangolin/Newt initialisation, CrowdSec and
   the host firewall bouncer.
3. **Other stacks** — once core is up, deploy `monitoring`, `pocketid`, `backup` and
   `homepage` the same way: fill in the stack's `.env` from its `sample.env`, create its
   secrets in Infisical (folder `/<stack>`), then `./startstack.sh <stack> <env>`.

## Use cases

The platform's reference scenarios are described as sequence diagrams in the
[`docs/use-cases/`](docs/use-cases/) folder:

- [Add a new service](docs/use-cases/new-service.md) — registering a stack with Pangolin and
  the automatic configuration of Traefik.
- [Access an unprotected service](docs/use-cases/access-unprotected-service.md) — the path of a
  request to a public resource.
- [Access a service protected by Pocket ID SSO](docs/use-cases/access-pocketid_sso-service.md) —
  access control via the Pocket ID `oidc-auth` forward-auth middleware.
- [Access a service protected by Pangolin SSO](docs/use-cases/access-pangolin_sso-service.md) —
  access control via the Pangolin `badger` middleware.

## Setting up rootless Docker

**Stop the rootful daemon**:

```bash
sudo systemctl disable docker.service docker.socket
sudo systemctl stop docker.service docker.socket
```

Install the `slirp4netns` package on the host (required by the `slirp4netns` port driver configured below):

```bash
sudo apt install slirp4netns
```

Install rootless mode:

```bash
dockerd-rootless-setuptool.sh install
systemctl --user enable docker
systemctl --user start docker
```

**Configure the user Docker service**

Edit the user Docker service (`~/.config/systemd/user/docker.service`) and add the following two environment variables under its `[Service]` section:

```ini
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=slirp4netns
Environment=DOCKER_MIN_API_VERSION=1.24
```

`DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=slirp4netns` selects the `slirp4netns` port driver so published ports preserve the real client source IP (needed for CrowdSec bans and GeoIP), and `DOCKER_MIN_API_VERSION=1.24` lowers the minimum accepted Docker API version for older clients. Then reload and restart the service:

```bash
systemctl --user daemon-reload
systemctl --user restart docker
```

Then verify that rootless mode is working:

```bash
systemctl --user status docker
docker info | grep -i rootless
docker run --rm hello-world
```

If `docker info` does not show `rootless`, your client is still using the rootful socket: double-check the `DOCKER_HOST` variable.

In rootless mode, the daemon cannot open ports below 1024 by default. You therefore need to allow this binding once, with root privileges.

**Lower the unprivileged ports threshold via sysctl**

This method applies system-wide:

```bash
sudo sysctl net.ipv4.ip_unprivileged_port_start=80
echo 'net.ipv4.ip_unprivileged_port_start=80' | sudo tee /etc/sysctl.d/99-unprivileged-ports.conf
```

With the value `80`, ports 80 and 443 become accessible to all users. This option is broader than the previous one, since it concerns every process on the machine.

**Verification**

```bash
docker ps
ss -tlnp | grep -E ':(80|443)\b'
curl -I http://localhost
```

If the container fails to start with "permission denied" or "bind: permission denied", first check that the daemon in use is indeed the rootless one (`docker info | grep -i rootless`) and that `DOCKER_HOST` points to `$XDG_RUNTIME_DIR/docker.sock`.

**Docker network creation**

```bash
docker network create -d bridge --subnet=192.168.203.0/24 traefik-proxy
```

**Next:** set up Infisical and deploy the core stack — see [`core/README.md`](core/README.md).
