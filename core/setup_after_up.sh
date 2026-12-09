#!/bin/bash
#
# setup_after_up.sh — post-deploy reconciliation for the core stack.
#
# Reconcile the CrowdSec `traefik` bouncer registration with the current
# pre-shared key on every deploy.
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
# The key is read from the running container's own BOUNCER_KEY_traefik env var
# (which compose populated from CROWDSEC_BOUNCER_KEY at `up` time, and which is
# the same value the Traefik plugin renders). Doing it in-container keeps the
# secret off the host process list.
set -euo pipefail

log() {
  printf '\033[1;36m[setup_after_up core %s]\033[0m %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

BOUNCER_NAME="traefik"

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

# Confirm the container actually carries the pre-shared key before touching the
# registration, so we never delete a working bouncer and fail to re-add it.
if ! docker exec "$CID" sh -c '[ -n "${BOUNCER_KEY_traefik:-}" ]'; then
  log "BOUNCER_KEY_traefik not set in the crowdsec container — skipping reconcile"
  exit 0
fi

log "Reconciling '$BOUNCER_NAME' bouncer key with the deployed CROWDSEC_BOUNCER_KEY"
# Delete (ignore 'not found') then re-add with the current key, all in-container
# so the secret never appears in the host process list.
docker exec "$CID" sh -c '
  set -e
  cscli bouncers delete '"$BOUNCER_NAME"' >/dev/null 2>&1 || true
  cscli bouncers add '"$BOUNCER_NAME"' --key "$BOUNCER_KEY_traefik" >/dev/null
'
log "Bouncer '$BOUNCER_NAME' re-registered with the current key"
