# integration-gateway-api (PoC)

Local stand-in for the **AWS API Gateway + Lambda authorizer** edge of the Pleased Integration Service.
Throwaway proof-of-concept code for [I1-54](https://pleased.atlassian.net/browse/I1-54) (Dec 1–4); it informs the real
build and is not promoted to production.

Design: [RFC-A](https://pleased.atlassian.net/wiki/spaces/PLS/pages/3619094589) (API Orchestrator, authorizer) ·
[RFC: Identity & Access](https://pleased.atlassian.net/wiki/spaces/PLS/pages/3628171266) (tokens, JWKS) ·
[PoC page](https://pleased.atlassian.net/wiki/spaces/PLS/pages/3628367873).

```mermaid
flowchart LR
    C[Client<br/>Zapier test / Activepieces / Postman] -->|Bearer token| GW[API Gateway<br/>LocalStack REST API v1<br/>:4566]
    GW -.->|M2: Lambda authorizer| ID[Identity Service JWKS]
    GW -->|HTTP_PROXY /v1/*<br/>+ X-Request-Id| OR[Orchestrator<br/>M1: echo-stub :8089]
```

## Milestones

| # | What | Status |
|---|---|---|
| M1 | LocalStack up; `ANY /v1/{proxy+}` → backend; reachable from host and containers | Scaffolded |
| M2 | Lambda REQUEST authorizer (Node/TS), test key pair, deny bad tokens | Next |
| M3 | Forward `workspace_id`, scopes, client id as headers; public error shape | |
| M4 | Real Identity Service JWKS; introspection mode behind a switch | |
| M5 | End to end with Orchestrator, `zapier test`, Activepieces | |

## Prerequisites

- Docker Desktop
- A **LocalStack account with a trial or paid licence**. The free Hobby plan forbids commercial use.
- Node 22 (only for the smoke test's JSON checks)

No AWS account and no AWS CLI needed on the host: the init hook runs `awslocal` inside the LocalStack container.

## Run

```bash
export LOCALSTACK_AUTH_TOKEN=...      # or put it in .env (git-ignored), see .env.example
docker compose up -d
docker compose logs -f localstack     # wait for "[gateway-init] ready"
./scripts/smoke-m1.sh
```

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
| `scripts/smoke-m1.sh` | M1 checks |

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

## Pinning

The compose file uses `localstack/localstack:latest` until the first good run. Then pin it:

```bash
docker compose exec localstack localstack --version   # or read the startup banner in the logs
echo "LOCALSTACK_VERSION=<that version>" >> .env
```
