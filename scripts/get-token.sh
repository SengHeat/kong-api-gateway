#!/usr/bin/env bash
# -----------------------------------------------------------------------------
#  Get a test access token from Keycloak (password grant). Local testing only.
#  Usage: ./scripts/get-token.sh <username> <password> [keycloak_url]
#  The client (KEYCLOAK_CLIENT_ID) needs "Direct access grants" enabled.
#  Use the same Keycloak URL your clients use, so "iss" matches KEYCLOAK_ISSUER.
# -----------------------------------------------------------------------------
set -euo pipefail
cd "$(dirname "$0")/.."

# shellcheck disable=SC1091
set -a; [ -f .env ] && . ./.env; set +a
: "${KEYCLOAK_REALM:?KEYCLOAK_REALM is not set}"
: "${KEYCLOAK_CLIENT_ID:?KEYCLOAK_CLIENT_ID is not set}"
USERNAME="${1:?usage: get-token.sh <username> <password> [keycloak_url]}"
PASSWORD="${2:?usage: get-token.sh <username> <password> [keycloak_url]}"
URL="${3:-${KEYCLOAK_ISSUER%/realms/*}}"

ARGS=(-d grant_type=password -d "client_id=${KEYCLOAK_CLIENT_ID}" \
      --data-urlencode "username=${USERNAME}" --data-urlencode "password=${PASSWORD}")
[ -n "${KEYCLOAK_CLIENT_SECRET:-}" ] && ARGS+=(--data-urlencode "client_secret=${KEYCLOAK_CLIENT_SECRET}")

curl -fsS "${URL%/}/realms/${KEYCLOAK_REALM}/protocol/openid-connect/token" "${ARGS[@]}" \
  | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p'
