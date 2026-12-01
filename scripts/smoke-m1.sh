#!/bin/bash
# M1 smoke test: gateway is up, routes /v1/* to the backend, and is reachable from the host and from a container.
# Usage: ./scripts/smoke-m1.sh   (after `docker compose up -d`)
set -uo pipefail
cd "$(dirname "$0")/.."

API_ID="pleased-poc"
STAGE="poc"
HOST_BASE="http://localhost:4566/_aws/execute-api/$API_ID/$STAGE"
# Containers can't use *.localhost.localstack.cloud (it resolves to themselves); they use host.docker.internal.
CONTAINER_BASE="http://host.docker.internal:4566/_aws/execute-api/$API_ID/$STAGE"

pass=0; fail=0
ok()  { echo "PASS  $1"; pass=$((pass + 1)); }
bad() { echo "FAIL  $1"; echo "      $2"; fail=$((fail + 1)); }

# json <expr> : evaluates a JS expression against JSON on stdin (j = parsed body).
json() { node -e "let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{try{const j=JSON.parse(s);console.log($1)}catch(e){console.log('INVALID_JSON')}})"; }

# 1. LocalStack is up and API Gateway is available
health=$(curl -s --max-time 5 http://localhost:4566/_localstack/health || true)
if echo "$health" | grep -q '"apigateway": *"\(available\|running\)"'; then
  ok "LocalStack health: apigateway available"
else
  bad "LocalStack health: apigateway available" "got: ${health:-no response}"
fi

# 2. The init hook created the API and the stage
if curl -s --max-time 5 "http://localhost:4566/_aws/execute-api/$API_ID/$STAGE/v1/ping" -o /dev/null -w '%{http_code}' | grep -q 200; then
  ok "REST API $API_ID deployed on stage $STAGE"
else
  bad "REST API $API_ID deployed on stage $STAGE" "check: docker compose logs localstack | grep gateway-init"
fi

# 3. GET from the host: path, query and request id reach the backend
out=$(curl -s --max-time 5 -H 'Authorization: Bearer test-token' "$HOST_BASE/v1/ping?probe=1")
got=$(echo "$out" | json "[j.method, j.path, j.query.probe, Boolean(j.headers['x-request-id'])].join(' ')")
if [ "$got" = "GET /v1/ping 1 true" ]; then
  ok "host GET /v1/ping -> backend (path, query, X-Request-Id)"
else
  bad "host GET /v1/ping -> backend (path, query, X-Request-Id)" "got: $got | raw: $out"
fi

# 4. POST with a body passes through unchanged
out=$(curl -s --max-time 5 -X POST -H 'Content-Type: application/json' -d '{"subject":"m1 smoke"}' "$HOST_BASE/v1/tickets")
got=$(echo "$out" | json "[j.method, j.path, j.body].join(' ')")
if [ "$got" = 'POST /v1/tickets {"subject":"m1 smoke"}' ]; then
  ok "host POST /v1/tickets body passthrough"
else
  bad "host POST /v1/tickets body passthrough" "got: $got"
fi

# 5. Nested path (e.g. /v1/tickets/{id}) keeps its full path
out=$(curl -s --max-time 5 "$HOST_BASE/v1/tickets/abc-123")
got=$(echo "$out" | json "j.path")
if [ "$got" = "/v1/tickets/abc-123" ]; then
  ok "nested path /v1/tickets/abc-123 preserved"
else
  bad "nested path /v1/tickets/abc-123 preserved" "got: $got"
fi

# 6. Reachable from inside another container (how Activepieces will call it)
out=$(docker compose exec -T echo-stub node -e "fetch('$CONTAINER_BASE/v1/ping').then(r=>r.text()).then(t=>console.log(t)).catch(e=>console.log('ERR '+e.message))" 2>&1)
got=$(echo "$out" | json "j.path")
if [ "$got" = "/v1/ping" ]; then
  ok "container -> host.docker.internal:4566 -> backend"
else
  bad "container -> host.docker.internal:4566 -> backend" "got: $out"
fi

# 7. Routes outside /v1 never reach the backend (scenario S13)
code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' "$HOST_BASE/admin")
if [ "$code" != "200" ] && [ "$code" != "000" ]; then
  ok "unknown route /admin refused by the gateway ($code)"
else
  bad "unknown route /admin refused by the gateway" "got HTTP $code"
fi

echo
echo "M1 smoke: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
