# integration-gateway-api (PoC)

Local stand-in for the **AWS API Gateway + Lambda authorizer** edge of the Pleased Integration Service.
Throwaway proof-of-concept code for [I1-54](https://pleased.atlassian.net/browse/I1-54) (Dec 1–4); it informs the real
build and is not promoted to production.

Design: [RFC-A](https://pleased.atlassian.net/wiki/spaces/PLS/pages/3619094589) (API Orchestrator, authorizer) ·
[RFC: Identity & Access](https://pleased.atlassian.net/wiki/spaces/PLS/pages/3628171266) (tokens, JWKS) ·
[PoC page](https://pleased.atlassian.net/wiki/spaces/PLS/pages/3628367873).

```mermaid
flowchart LR
    C[Client<br/>Zapier test / Activepieces / Postman] -->|POST /oauth2/token<br/>no authorizer| GW
    C -->|Bearer plsk_... or JWT| GW[API Gateway<br/>LocalStack REST API v1<br/>:4566]
    GW -->|/oauth2/token only| ID[pleased-identity :9000]
    GW -->|Lambda authorizer:<br/>API key → /credentials/validate<br/>JWT → cached JWKS| ID
    GW -->|HTTP_PROXY /v1/*<br/>+ X-Workspace-Id, X-Scopes, ...| OR[Orchestrator<br/>echo-stub :8089]
```

## Docs

| File | What |
|---|---|
| [docs/how-forwarding-works.md](docs/how-forwarding-works.md) | One request from client to Orchestrator, step by step (`{proxy+}`, authorizer, headers) |
| [docs/openapi-public.yaml](docs/openapi-public.yaml) | Public API as a client sees it through the gateway (OpenAPI 3) |
| [postman/](postman/) | Postman collection + local environment for every scenario; `curls.md` has the same calls |

## Milestones

| # | What | Status |
|---|---|---|
| M1 | LocalStack up; `ANY /v1/{proxy+}` → backend; reachable from host and containers | Done |
| M2 | Lambda REQUEST authorizer (Node 22) validating API keys with `pleased-identity` | Done (needs a trial/paid LocalStack licence) |
| M3 | Forward `workspace_id`, scopes, client application id as headers (done in M2); public error shape | Partly |
| M4 | OAuth client credentials: `POST /oauth2/token` route to `pleased-identity`; the authorizer verifies JWT access tokens with its JWKS and keeps API keys on introspection | Done |
| M5 | End to end with Orchestrator, `zapier test`, Activepieces | |
| M6 | User sign-in ("Connect with Pleased"): authorization code + PKCE on `pleased-identity`, login checked by local pleased-core, `postman` partner client; code and refresh exchanged through the gateway; same authorizer | Done |

## Prerequisites

- Docker Desktop
- A **LocalStack account with a trial or paid licence**. The free Hobby plan forbids commercial use.
- Node 22 (only for the smoke test's JSON checks)

No AWS account and no AWS CLI needed on the host: the init hook runs `awslocal` inside the LocalStack container.

## Run

```bash
export LOCALSTACK_AUTH_TOKEN=...      # or put it in .env (git-ignored), see .env.example
# in ../pleased-identity: mvn spring-boot:run | tee target/identity.log
docker compose up -d
docker compose logs -f localstack     # wait for "[gateway-init] ready"
./scripts/smoke-m2.sh                 # pass/fail, API keys
./scripts/smoke-m4.sh                 # pass/fail, OAuth token + JWT end to end (28 checks)
./scripts/smoke-spoofing.sh           # pass/fail, client-sent X-Workspace-Id / X-Scopes / ... never reach the backend
./scripts/smoke-scopes.sh             # pass/fail, scope catalogue + each scope opens only its routes
./scripts/smoke-m6.sh                 # pass/fail, admin signs in (auth code + PKCE), token via the gateway, refresh
./scripts/walkthrough-m2.sh           # narrated: API keys, every hop of every call
./scripts/walkthrough-m3.sh           # narrated: OAuth token + JWT (asks you to stop/start pleased-identity for M, L)
```

For scenario K (expired JWT) start `pleased-identity` with `IDENTITY_ACCESS_TOKEN_TTL=PT10S`.

`smoke-m1.sh` expects no authentication: run it with `GATEWAY_AUTH=none docker compose up -d --force-recreate`.

### What the walkthrough shows

For each scenario (no key, wrong scheme, made-up key, valid key, revoked key):

| Hop | Shown from |
|---|---|
| 1. Request the client sent (key masked) | the script |
| 2. Lambda authorizer decision and run time | LocalStack CloudWatch Logs, `/aws/lambda/pleased-poc-authorizer` |
| 3. `pleased-identity` request and validate lines | `../pleased-identity/target/identity.log` if you `tee` it (or set `IDENTITY_LOG`) |
| 4. Gateway answer | HTTP status and body |
| 5. What the backend received | echo stub: path, query, `X-Workspace-Id`, `X-Client-Application-Id`, `X-Credential-Type`, `X-Scopes`, `X-Request-Id` |

Two things it makes visible: with no `Authorization` header API Gateway answers 401 without running the authorizer,
and the raw `Authorization` header is passed through to the backend (open question: strip it at the gateway?).

Call it yourself:

```bash
curl -s http://localhost:4566/_aws/execute-api/pleased-poc/poc/v1/ping | jq
```

| From | Base URL |
|---|---|
| Your laptop (Postman, `zapier test`) | `http://localhost:4566/_aws/execute-api/pleased-poc/poc` |
| Another container (Activepieces) | `http://host.docker.internal:4566/_aws/execute-api/pleased-poc/poc` |

The `*.execute-api.localhost.localstack.cloud` hostname resolves to `127.0.0.1`, so it works on the laptop but **not
inside a container**. Use the paths above.

## Point it at the real Orchestrator

```bash
ORCHESTRATOR_URL=http://host.docker.internal:8081 docker compose up -d --force-recreate localstack
```

The gateway is rebuilt on every LocalStack start (no persistence), so changing `ORCHESTRATOR_URL` only needs a restart.

## Layout

| Path | What |
|---|---|
| `docker-compose.yml` | LocalStack + echo stub |
| `gateway/init/10-create-gateway.sh` | Creates REST API `pleased-poc`, `/v1/{proxy+}`, stage `poc` |
| `echo-stub/server.js` | Stand-in Orchestrator: echoes method, path, query, headers, body |
| `gateway/authorizer/index.mjs` | Lambda REQUEST authorizer: `plsk_` key → `pleased-identity` validate; JWT → verified locally (RS256, `kid` → JWKS cached up to `JWKS_MAX_AGE_SECONDS`, `iss`, `aud`, `exp`/`nbf` ± `CLOCK_SKEW_SECONDS`, `workspace_id`) → Allow + context |
| `scripts/smoke-m1.sh` | M1 checks (routing, no auth) |
| `scripts/smoke-m2.sh` | M2 checks (authorizer, context headers, revoke) |
| `scripts/smoke-m4.sh` | M4 end-to-end checks: token endpoint via the gateway, JWT claims, forwarded headers, forged/tampered JWTs, revoke |
| `scripts/smoke-m6.sh` | M6: a pleased-core admin (`local.admin@local.dev`, local pleased-core on :8080) signs in on `pleased-identity` (browser pages on :9000, not through the gateway), code and refresh token exchanged through the gateway, scopes enforced. In Postman: folder 6, Authorization tab → Get New Access Token |
| `scripts/smoke-scopes.sh` | Scopes: Identity rejects scopes outside `ticket.read`, `ticket.create`, `webhook.manage`; the authorizer allows only the method + path each scope opens (`ROUTES_BY_SCOPE`), other routes get the gateway's 403. `GET /v1/me` is open to any credential with a scope (`ROUTES_FOR_ANY_SCOPE`). Works with echo-stub or the real Orchestrator |
| `scripts/smoke-spoofing.sh` | Header spoofing: client-sent identity headers are overwritten by the authorizer's values; a credential with no scopes gets 403 (an empty context value would let the client's header through) |
| `scripts/walkthrough-m2.sh` | Narrated walkthrough, API keys (A–E) and Identity failures (F) |
| `scripts/walkthrough-m3.sh` | Narrated walkthrough, OAuth/JWT: token (G, I), calls (H), tampering (J), outage (M), key rotation (L), expiry (K) |

## Ports

| Service | Port |
|---|---|
| pleased-core | 8080 |
| Orchestrator (tbc with Chris/Brian) | 8081 |
| echo-stub | 8089 |
| Identity Service (tbc with Joshua) | 9000 |
| LocalStack | 4566 |

## LocalStack behaviour to know

From the [LocalStack API Gateway docs](https://docs.localstack.cloud/aws/services/apigateway/):

- Lambda authorizer results are **never cached** (`authorizerResultTtlInSeconds` is ignored). Cache timing is proven on AWS only.
- REST usage plans **do** enforce throttle and quota, in memory, and more strictly than AWS.
- Resource policies are stored, not evaluated. VPC Link integrations call the URI directly.

Seen in this PoC (LocalStack 2026.11, Dec 2):

- An authorizer's `methodArn` carries the resource's method (`ANY`), not the request's (`GET`). Use `event.httpMethod`
  and `event.path` instead.
- Only the first statement's effect of the authorizer policy counts; resources are not matched. So the authorizer puts
  an explicit `Deny` for the current route first when no scope opens it. On AWS that order makes no difference.

## Pinning

The compose file uses `localstack/localstack:latest` until the first good run. Then pin it:

```bash
docker compose exec localstack localstack --version   # or read the startup banner in the logs
echo "LOCALSTACK_VERSION=<that version>" >> .env
```
