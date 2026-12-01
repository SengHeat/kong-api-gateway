# ERP API Gateway (Kong)

The single entry point for all ERP microservices. It runs [Kong Gateway](https://docs.konghq.com/gateway/latest/) in **DB-less (declarative) mode**, so every route, plugin, and credential lives in version-controlled files and there's no database to manage.

```
                         ┌──────────────────────── erp-network (Docker) ─────────────────────────┐
                         │                                                                        │
 Web / Mobile clients    │   ┌──────────────────┐        /api/v1/{admin,app}/… ─► auth-service         │
 ───────────────────────►│   │   Kong Gateway   │───────►/api/v1/{admin,app}/… ─► organization-service │
   :8000 (HTTP)          │   │                  │                                                  │
   :8443 (HTTPS)         │   │ CORS · JWT ·     │        (more services added later)               │
                         │   │ Rate limit ·     │                                                  │
                         │   │ Request-ID ·     │                                                  │
                         │   │ Prometheus       │                                                  │
                         │   └──────────────────┘                                                  │
                         └────────────────────────────────────────────────────────────────────────┘
```

---

## Table of contents

1. [Folder structure](#1-folder-structure)
2. [Quick start](#2-quick-start)
3. [How it works](#3-how-it-works)
4. [Ports & endpoints](#4-ports--endpoints)
5. [Routing table](#5-routing-table)
6. [Authentication (Keycloak)](#6-authentication-keycloak)
7. [Plugins](#7-plugins)
8. [Connecting a microservice](#8-connecting-a-microservice)
9. [Adding a new service](#9-adding-a-new-service)
10. [Configuration reference (.env)](#10-configuration-reference-env)
11. [Operations](#11-operations)
12. [Production checklist](#12-production-checklist)
13. [Troubleshooting](#13-troubleshooting)

---

## 1. Folder structure

```
api-gateway/
├── docker-compose.yml        # Kong container (+ optional mock upstream)
├── docker-compose.infra.yml  # Shared local infrastructure of all services: MongoDB, RabbitMQ, Redis, MinIO
├── .env.example              # Template for environment variables
├── .env                      # Your local values (git-ignored)
├── Makefile                  # Shortcuts: make up / logs / validate / token ...
├── kong/
│   ├── kong.conf             # Kong runtime settings (listeners, logging, perf)
│   ├── kong.yml              # Declarative config TEMPLATE: services, routes, plugins, consumers
│   ├── docker-entrypoint.sh  # Renders kong.yml with .env values, then starts Kong
│   └── plugins/kong/plugins/
│       ├── error-envelope/    # Custom plugin: Kong errors → services' error envelope
│       └── gateway-identity/  # Custom plugin: x-gateway-key + verified caller headers for the services
└── scripts/
    ├── fetch-keycloak-key.sh # Writes the Keycloak realm public key into .env
    └── get-token.sh          # Gets a test access token from Keycloak
```

| File | What it controls |
|------|------------------|
| `kong/kong.conf` | **How Kong runs**: DB-less mode, listen ports, logs, response headers, worker and buffer tuning. Mounted at `/etc/kong/kong.conf`. |
| `kong/kong.yml` | **What Kong routes**: upstream services, URL paths, global and per-service plugins, Keycloak JWT consumer. |
| `.env` | **Environment-specific values**: upstream URLs, Keycloak issuer + public key, CORS origins, rate limits, ports. |

---

## 2. Quick start

### Prerequisites
- Docker 24+ and Docker Compose v2
- `make`, `curl`, and `openssl` (optional; used by the helpers)

### a) Run with a mock backend (no real services needed)

The fastest way to see the gateway work is to point every service at the bundled echo server:

```bash
cd api-gateway
cp .env.example .env

# Point all upstreams at the mock echo server
sed -i.bak -E 's#^([A-Z]+_SERVICE_URL)=.*#\1=http://mock-upstream:8080#' .env && rm .env.bak

# Keycloak must be running: fetch the realm public key into .env
# (use the URL reachable from your machine; set KEYCLOAK_ISSUER to match tokens)
make keycloak-key KC=http://localhost:8080

make up-mock          # = docker compose --profile mock up -d
make health           # gateway health + Kong readiness
```

Then try it:

```bash
# Public route (no token needed): admin portal login (WEB/DESKTOP devices; mobile uses /api/v1/app/auth/login)
curl -i http://localhost:8000/api/v1/admin/auth/login -H 'content-type: application/json' \
  -d '{"username":"<user>","password":"<password>","device":{"deviceId":"dev-laptop-0001","platform":"WEB"}}'

# Protected route without a token  ->  401 Unauthorized
curl -i http://localhost:8000/api/v1/app/branches

# Protected route with a token     ->  200 (echo of the proxied request)
TOKEN=$(./scripts/get-token.sh alice 'alice-password')
curl -i -H "Authorization: Bearer $TOKEN" http://localhost:8000/api/v1/app/branches
```

The echo response shows what the upstream received: the full path `/api/v1/app/branches` (`strip_path: false`), plus headers such as `X-Request-ID`, `X-Consumer-Username`, and `X-Forwarded-*`.

### b) Run with real services

0. Start the shared infrastructure once (all services use it; data is kept in the `erp-infra_*` volumes):

```bash
make infra-up        # MongoDB rs0 :27018, RabbitMQ :5672 / UI :15672, Redis :6380, MinIO :9002 / console :9003
make infra-ps        # status · make infra-down to stop
```

1. Set the `*_SERVICE_URL` variables in `.env` to your real services (see [§8](#8-connecting-a-microservice)).
2. Set `KEYCLOAK_ISSUER`, `KEYCLOAK_REALM`, and the realm public key (`make keycloak-key`). See [§6](#6-authentication-keycloak).
3. Start it:

```bash
make up         # docker compose up -d
make logs       # follow logs
```

---

## 3. How it works

### DB-less, declarative mode
Kong loads **all** configuration from one YAML file at start-up and keeps it in memory. That gives you:
- **No database.** You don't need Postgres or migrations.
- **GitOps.** Every gateway change goes through a pull request.
- **Read-only Admin API.** You can't change the config at runtime by accident. Edit `kong.yml` and restart instead.

### Template rendering
`kong/kong.yml` holds placeholders so secrets and environment-specific URLs never get committed:

| Placeholder | Rendered as | Example |
|-------------|-------------|---------|
| `${VAR}` | Value of `VAR` | `${AUTH_SERVICE_URL}` → `http://auth-service:3000` |
| `${LIST:VAR}` | Comma-separated values as quoted YAML items | `CORS_ORIGINS=a,b` → `"a", "b"` |

When the container starts, `kong/docker-entrypoint.sh`:
1. reads `/kong/declarative/kong.yml` (the template),
2. replaces the placeholders with environment variables from `.env` (comment lines are left alone),
3. writes the result to `/tmp/kong.yml`, which `kong.conf` points to,
4. hands over to Kong's normal entrypoint.

If a required variable is **missing or empty**, the container exits right away with `missing environment variable: NAME`. Kong never starts with half a config.

### Request lifecycle
```
Client ─► Kong :8000
           1. correlation-id         add or keep X-Request-ID
           2. cors                   answer preflight, add CORS headers
           3. request-size-limiting  reject bodies > 20 MB (413)
           4. jwt  (protected only)  verify signature + exp, else 401
           5. rate-limiting          per IP, per minute, else 429
           6. route match            /api/v1/<svc>/x  ─►  <SERVICE_URL>/x
         ─► Upstream microservice
           7. prometheus             record latency / status / bandwidth
```

---

## 4. Ports & endpoints

| Port | Bound to | Purpose |
|------|----------|---------|
| `8000` | all interfaces | **Proxy (HTTP)**: clients call this |
| `8443` | all interfaces | **Proxy (HTTPS)**: self-signed cert by default |
| `8001` | `127.0.0.1` | Admin API (read-only in DB-less mode) |
| `8444` | `127.0.0.1` | Admin API over HTTPS |
| `8002` | `127.0.0.1` | Kong Manager (web UI): http://localhost:8002 |
| `8100` | `127.0.0.1` | Status API and Prometheus metrics |

Useful endpoints:

| URL | Description |
|-----|-------------|
| `GET http://localhost:8000/health` | Gateway health for load balancers. Returns `{"status":"UP"}` |
| `GET http://localhost:8100/status` | Kong node status (connections, memory) |
| `GET http://localhost:8100/status/ready` | Readiness probe (200 once config is loaded) |
| `GET http://localhost:8100/metrics` | Prometheus scrape endpoint |
| `GET http://localhost:8001/services` | List the loaded services |
| `GET http://localhost:8001/routes` | List the loaded routes |

---

## 5. Routing table

Every ERP service serves the full `/api/v1/...` paths itself, so all routes use `strip_path: false` and list the service's exact path prefixes.

| Public path | Upstream (env var) | Auth | Rate limit |
|-------------|--------------------|------|------------|
| `/health` | (answered by Kong) | none | global |
| `/api/v1/admin/auth/*`, `/api/v1/app/auth/*` | `AUTH_SERVICE_URL` | **public** (login, refresh, logout) | `AUTH_RATE_LIMIT_PER_MINUTE` (default 30/min) |
| `/api/v1/admin/users/*`, `/api/v1/admin/roles/*`, `/api/v1/admin/permissions/*`, `/api/v1/admin/me/*`, `/api/v1/app/me/*` | `AUTH_SERVICE_URL` | JWT (+ permission checks in the service) | global |
| `/api/v1/admin/companies/*` (companies and everything nested: branches, departments, positions, work-locations, holidays, policies), `/api/v1/app/{company,branches,departments,positions,work-locations,holidays,policies}/*` | `ORGANIZATION_SERVICE_URL` | JWT (+ permission checks in the service) | global |
| `/api/v1/app/notifications/*`, `/api/v1/admin/notifications/*`, `/api/v1/{app,admin}/me/notification-preferences`, `/api/v1/admin/companies/{companyId}/{notification-templates,notifications}/*` (regex route) | `NOTIFICATION_SERVICE_URL` | JWT (+ permission checks in the service) | global |
| `/api/v1/admin/audit-logs/*`, `/api/v1/admin/login-history/*` | `AUDIT_LOG_SERVICE_URL` | JWT (+ permission checks in the service) | global |
| `/api/v1/admin/companies/{companyId}/{shifts,work-schedules,rosters,shift-assignments,attendance,attendance-days,time-logs,corrections,disputes,leave-types,leave-balances,leaves,workflow-definitions,workflow-instances,approvals,delegations,monthly-summaries}/*` (regex routes, win over the organization prefix), `/api/v1/app/{schedule,attendance,leave-types,leave-balances,leaves,approvals,requests,delegations}/*` | `ATTENDANCE_SERVICE_URL` | JWT (+ permission checks in the service) | global |

**Example:** `GET /api/v1/admin/companies/<id>/branches?status=ACTIVE` is forwarded unchanged to `GET http://organization-service:3000/api/v1/admin/companies/<id>/branches?status=ACTIVE`.

### API docs (Swagger) through Kong

Development only. Each service's Swagger UI (`SWAGGER_ENABLED=true`) is published without a token:

| Service | Swagger UI | OpenAPI JSON (Postman import) |
|---|---|---|
| auth-service | `http://<host>:8000/docs/auth/docs` | `http://<host>:8000/docs/auth/docs-json` |
| organization-service | `http://<host>:8000/docs/organization/docs` | `http://<host>:8000/docs/organization/docs-json` |
| attendance-service | `http://<host>:8000/docs/attendance/docs` | `http://<host>:8000/docs/attendance/docs-json` |
| notification-service | `http://<host>:8000/docs/notification/docs` | `http://<host>:8000/docs/notification/docs-json` |

`<host>` is `localhost`, or your Mac's Wi-Fi IP (`ipconfig getifaddr en0`) for other devices on the network.

- **Filter by route group:** use the **"Select a definition"** dropdown in the top bar: *All*, *Admin (/admin)*, *App (/app)*, *Internal (/internal)*. Each group's spec is also served on its own at `…/docs/admin.json`, `…/docs/app.json` and `…/docs/internal.json` (e.g. to import only the mobile API into Postman).
- **"Try it out" goes through Kong**, because the spec has no `servers` and Swagger UI uses the page's origin. Click **Authorize** and paste an access token from `POST /api/v1/admin/auth/login`.
- `/api/v1/internal/...` endpoints are listed but answer 404 through Kong, by design.
- The docs routes (services `*-docs`, `*-docs-json` in `kong.yml`) only forward to `<service>/api/docs*`, so they can't reach any API path. **Remove them in production.**

> After changing `.env`, run `docker compose up -d --force-recreate kong`. `make restart` re-renders `kong.yml` but keeps the container's old environment.

### Route groups: `/admin` and `/app`

Every service exposes its endpoints in two groups under `/api/v1`:

| Prefix | For | Example |
|---|---|---|
| `/api/v1/admin/...` | Admin web portal (back office) | `/api/v1/admin/users`, `/api/v1/admin/companies` |
| `/api/v1/app/...` | Mobile app | `/api/v1/app/auth/login`, `/api/v1/app/me/sessions` |

Several services share these prefixes, so each Kong route lists its service's **exact** paths (e.g. `/api/v1/admin/users`), never the bare `/api/v1/admin`.

A third group, **`/api/v1/internal/...`**, is service-to-service only (e.g. employee-service → `POST /api/v1/internal/users` on hr-auth-service). **Never add a Kong route for it.** Services call each other directly on `erp-network` with Keycloak client-credentials tokens, and through the gateway these paths return `404`.

Default upstream timeouts: connect 5 s, read 60 s, write 60 s, with 2 retries.

---

## 6. Authentication (Keycloak)

**Keycloak** issues the tokens. The **auth-service** is a NestJS facade over Keycloak (login, refresh, logout, users, RBAC). Kong validates Keycloak access tokens **at the edge**, so protected services only receive requests that are already authenticated.

### Flow
```
1. Client ── POST /api/v1/admin/auth/login (portal) | /api/v1/app/auth/login (mobile) ──► Kong ──► auth-service ──► Keycloak
2. Keycloak issues an access token signed RS256 with the realm key,
   "iss" = <keycloak-url>/realms/<realm>
3. Client ── GET /api/v1/app/branches (Authorization: Bearer <token>) ──► Kong
4. Kong: finds the credential whose key == token.iss (KEYCLOAK_ISSUER),
   verifies the RS256 signature with the realm public key and checks "exp"
5. Valid   ─► forwarded to organization-service with X-Consumer-* headers
   Invalid ─► 401 {"message":"Unauthorized"} / {"message":"Invalid signature"}
```

Kong never calls Keycloak per request. It only needs the realm **public key**, so Keycloak being down doesn't break validation of tokens that were already issued.

### Gateway settings (`.env`)

| Variable | Example | Notes |
|----------|---------|-------|
| `KEYCLOAK_URL` | `http://keycloak:8080` | Keycloak base URL, used by the helper scripts |
| `KEYCLOAK_REALM` | `erp` | Realm name |
| `KEYCLOAK_ISSUER` | `http://localhost:8080/realms/erp` | Must equal the token `iss` **exactly** (scheme, host, port, realm) |
| `KEYCLOAK_REALM_PUBLIC_KEY` | `MIIBIjANBgkqh...` | Realm RS256 public key, one-line base64 |
| `KEYCLOAK_CLIENT_ID` / `KEYCLOAK_CLIENT_SECRET` | `erp-web` | Only used by `get-token.sh` |
| `GATEWAY_SHARED_KEY` | `openssl rand -base64 32` | Sent as `x-gateway-key` by `gateway-identity`; **must equal** `GATEWAY_SHARED_KEY` in auth-service and every service |

Get the public key automatically:
```bash
make keycloak-key KC=http://localhost:8080   # writes KEYCLOAK_REALM_PUBLIC_KEY into .env
make restart
```
or copy it by hand: Keycloak admin console → *Realm settings* → *Keys* → `RS256` → *Public key*.

> **Issuer gotcha:** Keycloak builds `iss` from the hostname the client used to reach it (unless `KC_HOSTNAME` is set). A token fetched via `http://localhost:8080` has a different `iss` than one fetched via `http://keycloak:8080`. Set `KC_HOSTNAME` in Keycloak so every token has the same issuer, and put that value in `KEYCLOAK_ISSUER`.

> **Key rotation:** if you rotate or replace the realm RS256 key in Keycloak, run `make keycloak-key && make restart`. Otherwise new tokens fail with `Invalid signature`. (Kong OSS `jwt` doesn't read JWKS; automatic JWKS rotation needs the Enterprise `openid-connect` plugin.)

### What protected services receive
The custom **`gateway-identity`** plugin (global, runs after `jwt`) first **removes** any `x-gateway-key`, `x-user-sub`, `x-session-id`, `x-client-id` the client sent, then adds:

| Header | Value | When |
|--------|-------|------|
| `x-gateway-key` | `GATEWAY_SHARED_KEY` | every proxied request — services (`@erp/auth-client` v2) refuse requests without it (401 `GATEWAY_REQUIRED`) |
| `x-user-sub` | token `sub` (Keycloak user id) | routes with `jwt`, after the token is verified |
| `x-session-id` | token `sid` | same |
| `x-client-id` | token `azp` | same |
| `X-Request-ID` | correlation id (`correlation-id` plugin) | every request |

Services never verify or decode the token: they take the identity from these headers and the user's permissions from the principal directory in Redis (written by auth-service). This is only safe if the services are **not reachable except through Kong** (see [§12](#12-production-checklist)) — the shared key is the second line of defence.

### Test token
```bash
./scripts/get-token.sh alice 'alice-password'     # password grant against Keycloak
make token U=alice P='alice-password'
```
The client (`KEYCLOAK_CLIENT_ID`) needs **Direct access grants** enabled. The script uses the host part of `KEYCLOAK_ISSUER` so the token's `iss` matches.

### Token location
Kong only accepts tokens from the `Authorization: Bearer <token>` header. Query-string (`?jwt=`) and cookie tokens are disabled on purpose so tokens don't end up in access logs.

---

## 7. Plugins

### Global (every request)

| Plugin | Configuration | Why |
|--------|---------------|-----|
| `correlation-id` | Header `X-Request-ID`, `uuid#counter`, echoed to client | Trace a request across services and logs |
| `cors` | Origins from `CORS_ORIGINS`, credentials on, max-age 1h | Browser front-ends |
| `rate-limiting` | `RATE_LIMIT_PER_MINUTE` per client IP, `local` policy | Basic abuse protection |
| `request-size-limiting` | 20 MB | Reject oversized uploads early |
| `prometheus` | Status codes, latency, bandwidth, upstream health | Monitoring at `:8100/metrics` |
| `gateway-identity` (custom) | `shared_key` = `GATEWAY_SHARED_KEY` | Strips client-sent identity headers; adds `x-gateway-key` + the verified caller (`x-user-sub` / `x-session-id` / `x-client-id`) — see §6 |
| `error-envelope` (custom) | none | Gives Kong's own errors the services' error format (see below) |

### Error format: `error-envelope` (custom plugin)

Kong answers some requests itself: `jwt` returns 401, rate limiting 429, an unknown path 404, an unreachable upstream 502/503/504. By default those bodies are only `{"message":"Unauthorized"}`. The custom plugin in `kong/plugins/kong/plugins/error-envelope/` rewrites them into **the same envelope the ERP services return**, so clients handle a single format:

```json
{ "success": false, "statusCode": 401, "message": "Access token is missing",
  "error": { "code": "TOKEN_INVALID" }, "path": "/api/v1/admin/users", "timestamp": "2026-11-18T03:34:01.417Z" }
```

| Kong error | `statusCode` | `error.code` | `message` |
|---|---|---|---|
| No token | 401 | `TOKEN_INVALID` | Access token is missing |
| Bad signature / malformed token / unknown issuer | 401 | `TOKEN_INVALID` | Access token is invalid |
| Expired token | 401 | `TOKEN_EXPIRED` | Access token has expired |
| Unknown path | 404 | `NOT_FOUND` | Route not found |
| Body larger than 20 MB | 413 | `PAYLOAD_TOO_LARGE` | (Kong's message) |
| Rate limit | 429 | `RATE_LIMITED` | API rate limit exceeded (`Retry-After` and `X-RateLimit-*` headers kept) |
| Upstream unreachable / no healthy target | 502 / 503 | `SERVICE_UNAVAILABLE` | Service is unavailable |
| Upstream timeout | 504 | `GATEWAY_TIMEOUT` | Service did not respond in time |

These match the services' own codes: the 401 codes and messages are the same as the services' `AuthenticationGuard`. **Responses that come from a service are never modified** (`kong.response.get_source() == "service"`), and neither are successful responses. Kong loads the custom plugins through `plugins = bundled,error-envelope,gateway-identity` and `lua_package_path` in `kong.conf`, with `./kong/plugins` mounted at `/opt/kong-plugins`.

### Per service

| Service | Plugin | Notes |
|---------|--------|-------|
| auth-service | `rate-limiting` | Stricter limit (`AUTH_RATE_LIMIT_PER_MINUTE`) against brute-force login |
| All others | `jwt` | `key_claim_name: iss`, verifies `exp`, header-only |
| `/health` route | `request-termination` | Kong answers directly with 200 |

Rate-limit responses carry `X-RateLimit-Limit-Minute` and `X-RateLimit-Remaining-Minute`. Once a client goes over the limit, Kong returns `429 Too Many Requests`.

> **Note:** the `local` rate-limit policy counts per Kong node. If you run several Kong replicas, either divide the limits by the replica count or switch to `policy: redis` (see [§12](#12-production-checklist)).

---

## 8. Connecting a microservice

Kong must be able to reach each upstream URL. There are two common setups.

### Option A: service runs in Docker (recommended)
The gateway creates a shared network called **`erp-network`**. The services have no compose file of their own; run the service's image on that network (the container name becomes the hostname):

```bash
docker build --ssh default -t erp-inventory-service .
docker run -d --name inventory-service --network erp-network --env-file .env erp-inventory-service
```

Then in the gateway `.env`:
```env
INVENTORY_SERVICE_URL=http://inventory-service:8000
```

> Start the gateway first (it creates `erp-network`), or create the network once yourself with `docker network create erp-network`.

### Option B: service runs directly on your machine
For example, `php artisan serve --port=8003` or `npm run dev`:

```env
INVENTORY_SERVICE_URL=http://host.docker.internal:8003
```

`host.docker.internal` works on macOS, Windows, and Linux (via `extra_hosts` in the compose file).

After changing `.env`, run `make restart`.

---

## 9. Adding a new service

Example: a **manufacturing-service**.

**1. Add an env var** to `.env.example` **and** `.env`:
```env
MANUFACTURING_SERVICE_URL=http://manufacturing-service:8000
```

**2. Add the service** under `services:` in `kong/kong.yml`:
```yaml
  - name: manufacturing-service
    url: ${MANUFACTURING_SERVICE_URL}
    connect_timeout: 5000
    read_timeout: 60000
    write_timeout: 60000
    retries: 2
    tags: [erp, protected]
    routes:
      - name: manufacturing-route
        paths: [/api/v1/manufacturing]
        strip_path: true
    plugins:
      - name: jwt
        config:
          key_claim_name: iss
          claims_to_verify: [exp]
          header_names: [authorization]
          uri_param_names: []
          cookie_names: []
          secret_is_base64: false
          run_on_preflight: false
```
Leave out the `jwt` plugin if the service should be public.

**3. Validate and apply:**
```bash
make validate     # renders + `kong config parse`
make restart
```

### Load balancing across several instances
Replace the service `url` with an **upstream** that has targets:

```yaml
upstreams:
  - name: inventory-upstream
    algorithm: round-robin
    healthchecks:
      active:
        http_path: /health
        healthy:   { interval: 10, successes: 2 }
        unhealthy: { interval: 5, http_failures: 3, tcp_failures: 3, timeouts: 3 }
    targets:
      - target: inventory-service-1:8000
      - target: inventory-service-2:8000

services:
  - name: inventory-service
    host: inventory-upstream     # points at the upstream name
    port: 8000
    protocol: http
    ...
```

---

## 10. Configuration reference (.env)

| Variable | Default | Description |
|----------|---------|-------------|
| `KONG_IMAGE` | `kong:3.9` | Kong Docker image |
| `KONG_LOG_LEVEL` | `notice` | `debug`, `info`, `notice`, `warn`, `error` |
| `KONG_PROXY_PORT` / `KONG_PROXY_SSL_PORT` | `8000` / `8443` | Public proxy ports on the host |
| `KONG_ADMIN_PORT` / `KONG_ADMIN_SSL_PORT` | `8001` / `8444` | Admin API (localhost only) |
| `KONG_MANAGER_PORT` | `8002` | Kong Manager UI (localhost only) |
| `KONG_STATUS_PORT` | `8100` | Status + metrics (localhost only) |
| `KEYCLOAK_URL` | `http://keycloak:8080` | Keycloak base URL (helper scripts) |
| `KEYCLOAK_REALM` | `erp` | Keycloak realm |
| `KEYCLOAK_ISSUER` | `http://localhost:8080/realms/erp` | Expected `iss` claim (must match exactly) |
| `KEYCLOAK_REALM_PUBLIC_KEY` | (empty) | **Required.** Realm RS256 public key, `make keycloak-key` |
| `KEYCLOAK_CLIENT_ID` / `KEYCLOAK_CLIENT_SECRET` | `erp-web` / (empty) | Used by `get-token.sh` only |
| `CORS_ORIGINS` | `http://localhost:3000,http://localhost:5173` | Comma-separated allowed origins |
| `RATE_LIMIT_PER_MINUTE` | `300` | Global limit per client IP |
| `AUTH_RATE_LIMIT_PER_MINUTE` | `30` | Limit for `/api/v1/admin/auth/*` and `/api/v1/app/auth/*` |
| `*_SERVICE_URL` | `http://<name>-service:8000` | Upstream base URLs |

You can override any `kong.conf` property with an env var named `KONG_<PROPERTY>`, for example `KONG_NGINX_WORKER_PROCESSES=4`.

---

## 11. Operations

| Task | Command |
|------|---------|
| Start | `make up` (or `make up-mock`) |
| Stop | `make down` |
| Apply config changes | `make restart` |
| Validate config | `make validate` |
| Logs | `make logs` |
| Status | `make ps` / `make health` |
| Inspect loaded config | `curl -s localhost:8001/services \| jq` |
| Dump rendered config | `docker compose exec kong cat /tmp/kong.yml` |

Run `make help` to list every shortcut.

**Logs:** access logs go to stdout and errors to stderr, so `docker compose logs` or any Docker log driver (Loki, ELK, CloudWatch) picks them up.

**Metrics:** point Prometheus at `http://<gateway-host>:8100/metrics`. The official Kong Grafana dashboard is ID **7424**.

---

## 12. Production checklist

- [ ] **Fixed Keycloak hostname** (`KC_HOSTNAME`) so `iss` is stable, and `KEYCLOAK_ISSUER` set to it (https in production).
- [ ] **Key rotation procedure**: after rotating the realm key, run `make keycloak-key` and restart Kong.
- [ ] **Real TLS certificate** on 8443. Add a `certificates:` + `snis:` section to `kong.yml`, or terminate TLS at a load balancer in front of Kong.
- [ ] **Exact `CORS_ORIGINS`** set to your production front-end domains only.
- [ ] **Upstreams not publicly reachable.** Services should only `expose` ports on `erp-network`, never publish them. Otherwise clients can bypass JWT checks.
- [ ] **Admin API, Manager, and status ports stay private**: localhost or an internal network only, behind a firewall or VPN.
- [ ] **Real client IP behind a load balancer.** Set `trusted_ips`, `real_ip_header`, and `real_ip_recursive` in `kong.conf`, or every client will share one rate-limit bucket.
- [ ] **Multiple Kong replicas.** Use `policy: redis` for `rate-limiting` (with `redis.host` etc.) so limits are shared.
- [ ] **Pin the image** to an exact version (e.g. `kong:3.9.1`) instead of a floating tag.
- [ ] **Monitoring.** Scrape `/metrics` and alert on 5xx rate and upstream health.

---

## 13. Troubleshooting

| Symptom | Likely cause / fix |
|---------|--------------------|
| Container exits with `missing environment variable: X` | Add `X` to `.env` (compare with `.env.example`). |
| `make validate` reports a schema error | Typo in `kong/kong.yml`. The message names the entity and field. |
| Container exits with `KEYCLOAK_REALM_PUBLIC_KEY is not valid base64` / missing | Run `make keycloak-key` (or paste the realm RS256 public key into `.env`). |
| `401 Unauthorized` / `No credentials found for given 'iss'` | The token's `iss` doesn't equal `KEYCLOAK_ISSUER` (often `localhost` vs. Docker hostname), or the `Authorization: Bearer` header is missing. Decode the token and compare. |
| `401 Invalid signature` | `KEYCLOAK_REALM_PUBLIC_KEY` is from another realm or an old (rotated) key. Re-run `make keycloak-key` and restart. |
| `401 token expired` | The `exp` claim is in the past. Get a new token. |
| `502 Bad Gateway` / `name resolution failed` | Kong can't reach the upstream. Check that the service is on `erp-network`, or use `host.docker.internal`, and confirm the port. |
| `503 failure to get a peer from the ring-balancer` | All upstream targets are unhealthy (when using `upstreams`). |
| `504 Gateway Timeout` | The upstream is slower than `read_timeout` (60 s). Raise it for that service. |
| `429 Too Many Requests` | Rate limit hit. Adjust `RATE_LIMIT_PER_MINUTE` or `AUTH_RATE_LIMIT_PER_MINUTE`. |
| CORS error in the browser | The front-end origin isn't listed in `CORS_ORIGINS` (scheme + host + port must match exactly). |
| Changes to `kong.yml` don't apply | Run `make restart`. DB-less config only loads at start-up. |
| `404 no Route matched` | The path doesn't start with a configured prefix. See [§5](#5-routing-table). |
# kong-api-gateway
