#!/bin/bash
#
# stopstack.sh — stop a stack with secrets injected from Infisical.
#
# Usage: ./stopstack.sh <stack-dir> <infisical-env> [service]
#   <stack-dir>       subfolder containing the stack's docker-compose.yml
#   <infisical-env>   Infisical environment slug (e.g. prod, dev)
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "Usage: $0 <stack-dir> <infisical-env>" >&2
  exit 1
fi

# Timestamped, colorized step logging on stderr.
log() {
  printf '\033[1;36m[stopstack %s]\033[0m %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

STACK_DIR_ARG="$1"
INFISICAL_ENV="$2"
SERVICE="${3:-}"

SERVICE_DIR="$(readlink -f "$STACK_DIR_ARG")"
if [ ! -f "$SERVICE_DIR/docker-compose.yml" ]; then
  echo "Error: no docker-compose.yml in $SERVICE_DIR" >&2
  exit 1
fi

# Infisical secret path is the stack's folder name under the project root.
INFISICAL_PATH="/$(basename "$SERVICE_DIR")"

log "Stack: $(basename "$SERVICE_DIR") ($SERVICE_DIR)"
log "Infisical env: $INFISICAL_ENV"

# Pull this stack's secrets from Infisical once and load them into the
# environment, so every docker compose call below inherits them without
# re-contacting Infisical.
log "Loading secrets from Infisical"
_INFISICAL_STDERR="$(mktemp)"
if SECRETS="$(infisical export --env="$INFISICAL_ENV" --path="$INFISICAL_PATH" --format=dotenv-export 2>"$_INFISICAL_STDERR")"; then
  if [ -z "$SECRETS" ]; then
    log "No secrets found in Infisical for path $INFISICAL_PATH (env: $INFISICAL_ENV) — continuing without injected secrets"
  else
    eval "$SECRETS"
  fi
elif grep -qE "404|was not found" "$_INFISICAL_STDERR"; then
  log "No secrets folder found in Infisical for path $INFISICAL_PATH (env: $INFISICAL_ENV) — continuing without injected secrets"
else
  cat "$_INFISICAL_STDERR" >&2
  rm -f "$_INFISICAL_STDERR"
  exit 1
fi
rm -f "$_INFISICAL_STDERR"
unset SECRETS

(
  cd "$SERVICE_DIR" &&

  log "Stopping containers" &&
  docker compose down
)
