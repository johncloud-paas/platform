# Core stack — first setup

The core stack is the platform's ingress and control plane: Gerbil (WireGuard gateway, host
ports 80/443/51820), Traefik, Pangolin + Newt, Postgres, GeoIP updates and the **CrowdSec**
engine, which is the platform's single ban source (Traefik access log + host sshd log). Its web
UI, **CrowdSec Manager** (`crowdsec.$HOST`), runs in the `monitoring` stack.

This tutorial assumes rootless Docker and the `traefik-proxy` network are already set up (see
the root `README.md`).

## 0. Set up Infisical

Stack secrets are not stored in the repo: `startstack.sh` (and `logstack.sh`) fetch them from
[Infisical](https://infisical.com) at deploy time with:

```bash
infisical export --env=<env> --path=/<stack-dir> --format=dotenv-export
```

So `./startstack.sh core prod` reads every secret in folder **`/core`** of environment
**`prod`**. One-time setup on the host:

1. **Install the CLI** (see the [official install guide](https://infisical.com/docs/cli/overview)
   for other platforms). On Ubuntu/Debian:

   ```bash
   curl -1sLf 'https://artifacts-cli.infisical.com/setup.deb.sh' | sudo -E bash
   sudo apt-get update && sudo apt-get install -y infisical
   infisical --version
   ```

2. **Create a project** in the Infisical web UI (Infisical Cloud or your self-hosted
   instance). Its environments (e.g. `prod`, `dev`) are what you pass as the second argument
   of `startstack.sh`; use the environment **slug**.

3. **Log in** from the host:

   ```bash
   infisical login                                          # Infisical Cloud
   infisical login --domain https://<your-infisical>/api    # self-hosted instance
   ```

   On a headless server, choose the interactive (email/password) login rather than the
   browser one.

4. **Link the repository** to the project, from the repository root:

   ```bash
   infisical init
   ```

   Select your project. This writes the project link file at the repository root; it is
   gitignored, keep it out of git.

5. **Create one folder per stack**, named after the stack directory (`/core`, `/monitoring`,
   `/authentik`, `/backup`, …), and add the stack's secrets to it. The keys each stack expects
   are listed (without values) in its `secrets.env`. Use the web UI, or the CLI:

   ```bash
   infisical secrets folders create --env=prod --path=/ --name=core
   infisical secrets set --env=prod --path=/core PANGOLIN_SERVER_SECRET="$(openssl rand -hex 32)"
   ```

6. **Check** that the secrets are readable:

   ```bash
   infisical export --env=prod --path=/core --format=dotenv
   ```

> If the folder is missing or empty, `startstack.sh` only logs it and **continues without
> injected secrets**. A typo in the environment slug or folder name therefore shows up as
> missing/empty variables in the containers, not as a deploy error.

## 1. Configure

**Non-secret settings** — copy the template and fill it in:

```bash
cp core/sample.env core/.env
$EDITOR core/.env
```

Set at least `JOHNCLOUD_ROOT`, `HOST`, `TZ`, `TRAEFIK_NETWORK`, the email settings, and
`CROWDSEC_ALLOWLIST_IPS`: your own public IP(s)/CIDRs. CrowdSec bans last **1 year** and the
host firewall bouncer blocks them on **every port, SSH included**, so this allowlist is your
safety net against locking yourself out.

**Secrets** — `startstack.sh` loads them from Infisical, folder `/core` of the environment you
pass (e.g. `prod`; see step 0). Create every key listed in `core/secrets.env`. Generate the random ones
with `openssl rand -hex 32`:

| Secret | Value |
| --- | --- |
| `PANGOLIN_SERVER_SECRET`, `CORE_DB_PASSWORD`, `DOCKHAND_DB_PASSWORD`, `PANGOLIN_DB_PASSWORD` | random |
| `CROWDSEC_BOUNCER_KEY` (Traefik bouncer), `CROWDSEC_FIREWALL_BOUNCER_KEY` (host bouncer) | random |
| `GEOIPUPDATE_ACCOUNT_ID`, `GEOIPUPDATE_LICENSE_KEY` | your MaxMind account |
| `EMAIL_PASSWORD` | your SMTP password |
| `NEWT_ID`, `NEWT_SECRET` | `placeholder` for now — see step 3 |

## 2. Deploy

From the repository root:

```bash
./startstack.sh core prod
```

This pulls the images, recreates the containers, renders the config, then runs
`core/setup_after_up.sh`, which registers both CrowdSec bouncers (`traefik`, `firewall`) with
their keys and builds the `johncloud` allowlist. Re-run the same command after any change to
the compose file, the templates or the secrets. Ctrl-C only stops the log tail.

## 3. Initialise Pangolin and Newt

1. Open `https://pangolin.$HOST` and complete the initial admin setup. If it asks for a setup
   token, find it with `docker logs core-pangolin-1 2>&1 | grep -i token`.
2. Create a **site** of type Newt. Copy its ID and secret into the Infisical secrets
   `NEWT_ID` / `NEWT_SECRET`.
3. Redeploy: `./startstack.sh core prod`. Newt then registers every container carrying
   `pangolin.public-resources.*` labels.

## 4. Check CrowdSec

```bash
docker exec crowdsec cscli bouncers list               # traefik + firewall
docker exec crowdsec cscli allowlists inspect johncloud # your IPs
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/v1/decisions   # 403 = LAPI up (no key)
```

The engine container is named `crowdsec` (fixed `container_name`, needed by CrowdSec Manager in the
`monitoring` stack), not `core-crowdsec-1`.

## 5. Enable the host firewall (one time, replaces Fail2ban)

Until now CrowdSec bans are only enforced by Traefik (HTTP 403). This step installs the
**host nftables bouncer**, so CrowdSec bans are dropped on every port, and retires Fail2ban:

```bash
sudo core/scripts/migrate-fail2ban-to-crowdsec.sh
```

Run it as your normal user through `sudo` (it drives your rootless Docker as `$SUDO_USER`). It:

1. **Checks** that the crowdsec container is up and that the LAPI on `127.0.0.1:8080`
   accepts the firewall bouncer key.
2. **Imports Fail2ban's bans** (all jails) into CrowdSec as 1-year bans, and saves the list
   to `/var/backups/fail2ban-bans-<date>.txt`. Skipped if Fail2ban isn't running.
3. **Adds you to the `adm` group** so the container can read `/var/log/auth.log`.
4. **Installs `crowdsec-firewall-bouncer-nftables`** (adding the CrowdSec apt repo if
   needed), writes `/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml` from
   `core/crowdsec/firewall-bouncer.template.yaml`, starts it, and waits for the `ip crowdsec`
   nftables table. If the allowlist is empty it asks for confirmation first.
5. **Removes Fail2ban**, only once step 4 has succeeded.

It is safe to re-run: completed steps are skipped. On a fresh host without Fail2ban, it just
installs the host bouncer.

**Then, if the script says so** (first time you were added to `adm`), log out and back in and
restart rootless Docker so containers pick up the new group:

```bash
systemctl --user restart docker
./startstack.sh core prod      # and restart your other stacks too
```

## 6. Verify

```bash
docker exec crowdsec head -1 /var/log/host/auth.log    # container reads the SSH log
docker exec crowdsec cscli metrics show acquisition     # auth.log lines are parsed
systemctl status crowdsec-firewall-bouncer                     # active (running)

# End-to-end, with an inert TEST-NET address:
docker exec crowdsec cscli decisions add -i 203.0.113.66 -d 5m
sudo nft list table ip crowdsec | grep 203.0.113.66            # appears within ~10s
docker exec crowdsec cscli decisions delete -i 203.0.113.66
```

To unban someone: `docker exec crowdsec cscli decisions delete -i <ip>`. The host
firewall drops the IP from its set within ~10s.
