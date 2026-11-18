#!/usr/bin/env bash
# -----------------------------------------------------------------------------
#  Generate an HS256 JWT accepted by the gateway (for local testing only).
#  Usage: ./scripts/generate-jwt.sh [subject] [ttl_seconds]
#  Reads JWT_ISSUER and JWT_SECRET from .env
# -----------------------------------------------------------------------------
set -euo pipefail
cd "$(dirname "$0")/.."

# shellcheck disable=SC1091
set -a; [ -f .env ] && . ./.env; set +a
: "${JWT_ISSUER:?JWT_ISSUER is not set}"
: "${JWT_SECRET:?JWT_SECRET is not set}"

SUB="${1:-test-user}"
TTL="${2:-3600}"
NOW=$(date +%s)
EXP=$((NOW + TTL))

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

HEADER=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
PAYLOAD=$(printf '{"iss":"%s","sub":"%s","iat":%d,"exp":%d}' "$JWT_ISSUER" "$SUB" "$NOW" "$EXP" | b64url)
SIGNATURE=$(printf '%s.%s' "$HEADER" "$PAYLOAD" | openssl dgst -sha256 -hmac "$JWT_SECRET" -binary | b64url)

echo "${HEADER}.${PAYLOAD}.${SIGNATURE}"
