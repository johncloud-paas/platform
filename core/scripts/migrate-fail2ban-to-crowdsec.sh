#!/bin/bash
#
# migrate-fail2ban-to-crowdsec.sh — one-shot host migration from Fail2ban to
# CrowdSec as the single ban source.
#
# Usage:  sudo core/scripts/migrate-fail2ban-to-crowdsec.sh
#
# Prerequisites: the core stack is up (./startstack.sh core <env>) with
# CROWDSEC_FIREWALL_BOUNCER_KEY set, so the engine has registered the
# `firewall` bouncer and publishes its LAPI on 127.0.0.1:8080.
#
# Steps (each one is idempotent — re-running skips what is already done):
#   1. Pre-flight: root, invoking user, crowdsec container up, LAPI reachable
#      with the firewall bouncer key.
#   2. Import every IP currently banned by Fail2ban (all jails) into CrowdSec as
#      1-year decisions; the list is kept in /var/backups as an audit trail.
#   3. Add the rootless docker user to `adm` so the container can read
#      /var/log/auth.log (needs a docker daemon restart from a fresh login).
#   4. Install + configure crowdsec-firewall-bouncer-nftables on the host
#      (purging the stale `rc` crowdsec packages first) and wait for its
#      nftables table to appear.
#   5. Only then stop and purge Fail2ban.
#
# Docker is rootless, so every docker call runs as $SUDO_USER against its own
# daemon socket. Secrets are read from the running container, never from argv.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_DIR="$(dirname "$SCRIPT_DIR")"
TEMPLATE="$CORE_DIR/crowdsec/firewall-bouncer.template.yaml"
BOUNCER_PKG="crowdsec-firewall-bouncer-nftables"
BOUNCER_CONF="/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml"
LAPI_URL="http://127.0.0.1:8080"
BAN_DURATION="8760h" # keep in sync with core/crowdsec/profiles.yaml
AUDIT_FILE="/var/backups/fail2ban-bans-$(date +%Y%m%d-%H%M%S).txt"

log() { printf '\033[1;36m[migrate-f2b %s]\033[0m %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die() { printf '\033[1;31m[migrate-f2b] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# --- 1. Pre-flight ------------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "run with sudo"
[ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ] || die "run via sudo from the rootless docker user"
for bin in curl envsubst nft runuser; do
  command -v "$bin" >/dev/null || die "missing required command: $bin"
done
[ -f "$TEMPLATE" ] || die "template not found: $TEMPLATE"

RUN_UID="$(id -u "$SUDO_USER")"
dk() {
  runuser -u "$SUDO_USER" -- env \
    XDG_RUNTIME_DIR="/run/user/$RUN_UID" \
    DOCKER_HOST="unix:///run/user/$RUN_UID/docker.sock" \
    docker "$@"
}

CID="$(dk ps -q \
  -f "label=com.docker.compose.project=core" \
  -f "label=com.docker.compose.service=crowdsec" | head -n1)"
[ -n "$CID" ] || die "crowdsec container not running — start the core stack first"

KEY="$(dk exec "$CID" printenv BOUNCER_KEY_firewall || true)"
[ -n "$KEY" ] || die "BOUNCER_KEY_firewall not set in the container — set CROWDSEC_FIREWALL_BOUNCER_KEY and redeploy core"

# The key goes through a process-substitution header file, not argv.
code="$(curl -s -o /dev/null -w '%{http_code}' \
  -H @<(printf 'X-Api-Key: %s\n' "$KEY") "$LAPI_URL/v1/decisions" || true)"
[ "$code" = "200" ] || die "LAPI check at $LAPI_URL returned HTTP $code (expected 200) — is the port published and the bouncer registered?"
log "Pre-flight OK (container $CID, LAPI reachable, firewall bouncer key accepted)"

# --- 2. Import Fail2ban bans --------------------------------------------------
if command -v fail2ban-client >/dev/null && systemctl is-active --quiet fail2ban; then
  if dk exec "$CID" cscli decisions list --origin cscli-import -o json 2>/dev/null | grep -q '"value"'; then
    log "CrowdSec already holds imported decisions — skipping the Fail2ban import"
  else
    jails="$(fail2ban-client status | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' ')"
    for jail in $jails; do
      fail2ban-client get "$jail" banip
    done | tr ' ' '\n' | grep -E '^[0-9A-Fa-f:.]+$' | sort -u > "$AUDIT_FILE" || true
    count="$(wc -l < "$AUDIT_FILE")"
    if [ "$count" -gt 0 ]; then
      log "Importing $count Fail2ban-banned IP(s) (jails: $jails) as $BAN_DURATION decisions"
      dk exec -i "$CID" cscli decisions import -i - --format values \
        -d "$BAN_DURATION" -R "fail2ban-import" < "$AUDIT_FILE"
      log "Imported; list saved to $AUDIT_FILE"
    else
      log "Fail2ban holds no bans — nothing to import"
      rm -f "$AUDIT_FILE"
    fi
  fi
else
  log "Fail2ban not active — skipping the ban import"
fi

# --- 3. Log access for the container --------------------------------------------
NEED_DOCKER_RESTART=""
if id -nG "$SUDO_USER" | tr ' ' '\n' | grep -qx adm; then
  log "$SUDO_USER already in group adm"
else
  usermod -aG adm "$SUDO_USER"
  NEED_DOCKER_RESTART=1
  log "Added $SUDO_USER to group adm (read access to /var/log/auth.log)"
fi

# --- 4. Host firewall bouncer ---------------------------------------------------
if ! dk exec "$CID" cscli allowlists inspect proxy_allowlist >/dev/null 2>&1; then
  log "WARNING: no 'proxy_allowlist' allowlist (CROWDSEC_ALLOWLIST_IPS is empty)."
  log "The host bouncer will drop banned IPs on EVERY port, SSH included, for 1 year."
  read -r -p "Continue without an allowlist? [y/N] " answer
  [ "$answer" = "y" ] || [ "$answer" = "Y" ] || die "aborted — set CROWDSEC_ALLOWLIST_IPS and redeploy core first"
fi

# Purge leftovers (dpkg state `rc`) of the former host CrowdSec install: they
# keep a stale /etc/crowdsec with old credentials.
for pkg in crowdsec crowdsec-firewall-bouncer-iptables "$BOUNCER_PKG"; do
  if [ "$(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null || true)" = "rc " ]; then
    log "Purging stale package config: $pkg"
    apt-get purge -y "$pkg" >/dev/null
  fi
done

if ! dpkg-query -W -f='${Status}' "$BOUNCER_PKG" 2>/dev/null | grep -q "install ok installed"; then
  if ! apt-cache policy "$BOUNCER_PKG" 2>/dev/null | grep -q 'Candidate: [0-9]'; then
    log "Adding the CrowdSec apt repository (packagecloud)"
    repo_script="$(mktemp)"
    curl -fsSL https://install.crowdsec.net -o "$repo_script"
    sh "$repo_script"
    rm -f "$repo_script"
  fi
  log "Installing $BOUNCER_PKG"
  # The package postinst looks for a local cscli to self-register; there is
  # none on the host (the engine is containerised), which is expected — the
  # config is written below.
  DEBIAN_FRONTEND=noninteractive apt-get install -y "$BOUNCER_PKG" >/dev/null || true
  dpkg-query -W -f='${Status}' "$BOUNCER_PKG" 2>/dev/null | grep -q "install ok installed" \
    || die "$BOUNCER_PKG failed to install"
fi

log "Rendering $BOUNCER_CONF"
mkdir -p "$(dirname "$BOUNCER_CONF")"
tmp_conf="$(mktemp)"
CROWDSEC_FIREWALL_BOUNCER_KEY="$KEY" envsubst '${CROWDSEC_FIREWALL_BOUNCER_KEY}' < "$TEMPLATE" > "$tmp_conf"
install -m 0600 -o root -g root "$tmp_conf" "$BOUNCER_CONF"
rm -f "$tmp_conf"

systemctl enable crowdsec-firewall-bouncer >/dev/null 2>&1
systemctl restart crowdsec-firewall-bouncer

ok=""
for _ in $(seq 1 30); do
  if nft list table ip crowdsec >/dev/null 2>&1; then ok=1; break; fi
  sleep 1
done
[ -n "$ok" ] || die "nftables table 'ip crowdsec' did not appear — check 'journalctl -u crowdsec-firewall-bouncer' and /var/log/crowdsec-firewall-bouncer.log. Fail2ban left untouched."
log "Host firewall bouncer active (nftables table 'ip crowdsec' present)"

# --- 5. Remove Fail2ban ---------------------------------------------------------
if dpkg-query -W -f='${Status}' fail2ban 2>/dev/null | grep -q "install ok installed"; then
  log "Stopping and purging Fail2ban"
  systemctl disable --now fail2ban >/dev/null 2>&1 || true
  apt-get purge -y fail2ban >/dev/null
else
  log "Fail2ban already removed"
fi

log "Migration complete."
if [ -n "$NEED_DOCKER_RESTART" ]; then
  log "NEXT STEP: log out and back in as $SUDO_USER (new group adm), then run"
  log "  systemctl --user restart docker && ./startstack.sh core <env>   (and the other stacks)"
  log "so the crowdsec container can read /var/log/host/auth.log."
fi
