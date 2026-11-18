#!/usr/bin/env bash
# -----------------------------------------------------------------------------
#  Fetch the Keycloak realm RS256 public key and store it in .env as
#  KEYCLOAK_REALM_PUBLIC_KEY. Also prints the realm issuer for comparison.
#  Usage: ./scripts/fetch-keycloak-key.sh [keycloak_url]
#    keycloak_url defaults to KEYCLOAK_URL from .env. Use a URL reachable from
#    THIS machine (e.g. http://localhost:8080), not the Docker hostname.
# -----------------------------------------------------------------------------
set -euo pipefail
cd "$(dirname "$0")/.."

# shellcheck disable=SC1091
set -a; [ -f .env ] && . ./.env; set +a
: "${KEYCLOAK_REALM:?KEYCLOAK_REALM is not set}"
URL="${1:-${KEYCLOAK_URL:?KEYCLOAK_URL is not set}}"

JSON=$(curl -fsS "${URL%/}/realms/${KEYCLOAK_REALM}")
KEY=$(printf '%s' "$JSON" | sed -n 's/.*"public_key":"\([^"]*\)".*/\1/p')
[ -n "$KEY" ] || { echo "No public_key in realm response from $URL" >&2; exit 1; }

if grep -q '^KEYCLOAK_REALM_PUBLIC_KEY=' .env; then
  tmp=$(mktemp); sed "s#^KEYCLOAK_REALM_PUBLIC_KEY=.*#KEYCLOAK_REALM_PUBLIC_KEY=${KEY}#" .env > "$tmp" && mv "$tmp" .env
else
  echo "KEYCLOAK_REALM_PUBLIC_KEY=${KEY}" >> .env
fi
echo "KEYCLOAK_REALM_PUBLIC_KEY written to .env"

ISS=$(curl -fsS "${URL%/}/realms/${KEYCLOAK_REALM}/.well-known/openid-configuration" \
  | sed -n 's/.*"issuer":"\([^"]*\)".*/\1/p')
echo "Realm issuer (via $URL): $ISS"
[ "$ISS" = "${KEYCLOAK_ISSUER:-}" ] || echo "WARNING: KEYCLOAK_ISSUER in .env is '${KEYCLOAK_ISSUER:-}'. It must equal the 'iss' of the tokens clients receive." >&2
echo "Restart Kong to apply: make restart"
