#!/bin/bash
#
# setup_after_up.sh — post-deploy reconciliation for the core stack.
#
# 1. Reconcile the CrowdSec bouncer registrations (`traefik` = the Traefik
#    plugin, `firewall` = the host nftables bouncer) with their current
#    pre-shared keys on every deploy.
# 2. Reconcile the `johncloud` allowlist (IPs CrowdSec must never ban) with
#    CROWDSEC_ALLOWLIST_IPS.
#
# Why this is needed: the crowdsec engine auto-registers the bouncer on boot
# from BOUNCER_KEY_traefik (= CROWDSEC_BOUNCER_KEY, see docker-compose.yml), but
# that auto-registration is idempotent *by name* — if a bouncer called `traefik`
# already exists in the persistent data volume
# ($JOHNCLOUD_ROOT/crowdsec/data), the engine keeps the STORED key and ignores
# the env one. So the moment CROWDSEC_BOUNCER_KEY is rotated, the stored key goes
# stale: the Traefik bouncer plugin renders and sends the *new* key, the LAPI
# answers 403, the plugin fails closed, and the whole ingress starts returning
# 403 (a full single-node lockout). Deleting and re-adding the bouncer here forces
# the stored key to match the deployed key on every `startstack.sh` run.
#
# The same applies to the `firewall` bouncer (BOUNCER_KEY_firewall =
# CROWDSEC_FIREWALL_BOUNCER_KEY): a stale key there makes the host bouncer stop
# pulling decisions, so the host firewall silently freezes.
#
# Each key is read from the running container's own BOUNCER_KEY_<name> env var
# (which compose populated from core/.env at `up` time, and which is the same
# value the bouncer itself uses). Doing it in-container keeps the
# secret off the host process list.
set -euo pipefail

log() {
  printf '\033[1;36m[setup_after_up core %s]\033[0m %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

BOUNCERS="traefik firewall"

# Resolve the crowdsec container by its compose labels (no env interpolation, so
# this works even when the hook's environment lacks the compose variables).
CID="$(docker ps -q \
  -f "label=com.docker.compose.project=core" \
  -f "label=com.docker.compose.service=crowdsec" | head -n1)"

if [ -z "$CID" ]; then
  log "No running crowdsec container found — skipping bouncer reconcile"
  exit 0
fi

# Wait for the LAPI to accept commands (the container may still be starting).
ready=""
for _ in $(seq 1 30); do
  if docker exec "$CID" cscli lapi status >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if [ -z "$ready" ]; then
  log "CrowdSec LAPI not ready after ~60s — skipping bouncer reconcile"
  exit 0
fi

for name in $BOUNCERS; do
  # Confirm the container actually carries the pre-shared key before touching
  # the registration, so we never delete a working bouncer and fail to re-add it.
  if ! docker exec "$CID" sh -c '[ -n "$(printenv BOUNCER_KEY_'"$name"')" ]'; then
    log "BOUNCER_KEY_$name not set in the crowdsec container — skipping its reconcile"
    continue
  fi

  log "Reconciling '$name' bouncer key with the deployed key"
  # Delete (ignore 'not found') then re-add with the current key, all in-container
  # so the secret never appears in the host process list.
  docker exec "$CID" sh -c '
    set -e
    cscli bouncers delete '"$name"' >/dev/null 2>&1 || true
    cscli bouncers add '"$name"' --key "$(printenv BOUNCER_KEY_'"$name"')" >/dev/null
  '
  log "Bouncer '$name' re-registered with the current key"
done

# Allowlist: rebuilt from scratch on each deploy so removals from
# CROWDSEC_ALLOWLIST_IPS take effect. IPs/ranges in it are never banned (neither
# by local scenarios nor by `cscli decisions add`) — the lockout safety net for
# the 1-year bans in profiles.yaml.
ALLOWLIST_NAME="proxy_allowlist"
ALLOWLIST_IPS="$(docker exec "$CID" printenv ALLOWLIST_IPS 2>/dev/null || true)"
docker exec "$CID" cscli allowlists delete "$ALLOWLIST_NAME" >/dev/null 2>&1 || true
if [ -n "${ALLOWLIST_IPS// /}" ]; then
  docker exec "$CID" cscli allowlists create "$ALLOWLIST_NAME" \
    -d "JohnCloud admin addresses (CROWDSEC_ALLOWLIST_IPS)" >/dev/null
  # shellcheck disable=SC2086 # word-splitting the space-separated list is intended
  docker exec "$CID" cscli allowlists add "$ALLOWLIST_NAME" $ALLOWLIST_IPS >/dev/null
  log "Allowlist '$ALLOWLIST_NAME' set to: $ALLOWLIST_IPS"
else
  log "CROWDSEC_ALLOWLIST_IPS empty — no allowlist (beware of self-lockout with 1-year bans)"
fi
