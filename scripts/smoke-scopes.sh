#!/bin/bash
# Scope checks: Identity rejects scopes outside its catalogue; the authorizer only opens the routes a credential's
# scopes allow (see ROUTES_BY_SCOPE in gateway/authorizer/index.mjs), for API keys and JWTs alike.
# Needs: pleased-identity on :9000, then `docker compose up -d` here (GATEWAY_AUTH=lambda). Creates throwaway keys.
set -uo pipefail
cd "$(dirname "$0")/.."

GW_ROOT="http://localhost:4566/_aws/execute-api/pleased-poc/poc"
ID="${IDENTITY_HOST_URL:-http://localhost:9000}/api/v1/i"
IKEY="${IDENTITY_INTERNAL_KEY:-poc-internal-key-change-me}"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1 (expected $3, got $2)"; fail=$((fail+1)); fi; }
field() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(eval("j"+process.argv[1]))}catch(e){console.log("INVALID_JSON")}})' "$1"; }
identity() { curl -s -H "X-Internal-Key: $IKEY" -H 'Content-Type: application/json' "$@"; }
key_with() { identity -X POST -d "{\"scopes\":$1}" "$ID/client-applications/$app_id/credentials" | field .credential; }
# gate <credential> <METHOD> <path> [body] -> "blocked" (the gateway's 403), "unauthenticated" (gateway 401) or
# "passed" (reached the backend, whatever it answered: echo-stub or the real Orchestrator)
gate() {
  local out; out=$(curl -s -w '\n%{http_code}' -X "$2" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    ${4:+-d "$4"} "$GW_ROOT$3")
  if echo "$out" | grep -q '"Message":"User is not authorized'; then echo blocked
  elif [ "$(echo "$out" | tail -1)" = 401 ]; then echo unauthenticated
  else echo passed; fi
}

app_id=$(identity -X POST -d '{"workspaceId":"pleased-tech-team","name":"scope-check"}' "$ID/client-applications" | field .id)

echo "-- Identity: scope catalogue"
check "unknown scope -> 400" \
  "$(identity -o /dev/null -w '%{http_code}' -X POST -d '{"scopes":["ticket.read","admin"]}' "$ID/client-applications/$app_id/credentials")" 400
check "catalogue scopes -> 201" \
  "$(identity -o /dev/null -w '%{http_code}' -X POST -d '{"scopes":["ticket.read","ticket.create","webhook.manage"]}' "$ID/client-applications/$app_id/credentials")" 201

read_key=$(key_with '["ticket.read"]')
create_key=$(key_with '["ticket.create"]')
webhook_key=$(key_with '["webhook.manage"]')
both_key=$(key_with '["ticket.read","ticket.create"]')
[ "${read_key:0:5}" = "plsk_" ] || { echo "Could not issue keys from $ID"; exit 1; }

echo "-- API key, ticket.read only"
check "GET /v1/tickets -> passes" "$(gate "$read_key" GET /v1/tickets)" passed
check "GET /v1/tickets/abc-123 -> passes" "$(gate "$read_key" GET /v1/tickets/abc-123)" passed
check "POST /v1/tickets -> blocked" "$(gate "$read_key" POST /v1/tickets '{"subject":"x"}')" blocked
check "DELETE /v1/tickets/abc-123 -> blocked (no scope opens it)" "$(gate "$read_key" DELETE /v1/tickets/abc-123)" blocked
check "GET /v1/ping -> blocked (route in no scope)" "$(gate "$read_key" GET /v1/ping)" blocked
check "GET /v1/me -> passes (any scope)" "$(gate "$read_key" GET /v1/me)" passed

echo "-- API key, ticket.create only"
check "POST /v1/tickets -> passes" "$(gate "$create_key" POST /v1/tickets '{"subject":"x"}')" passed
check "GET /v1/tickets -> blocked" "$(gate "$create_key" GET /v1/tickets)" blocked
check "GET /v1/me -> passes (any scope)" "$(gate "$create_key" GET /v1/me)" passed
check "POST /v1/me -> blocked" "$(gate "$create_key" POST /v1/me '{}')" blocked

echo "-- API key, webhook.manage only"
check "GET /v1/webhooks -> passes" "$(gate "$webhook_key" GET /v1/webhooks)" passed
check "DELETE /v1/webhooks/wh-1 -> passes" "$(gate "$webhook_key" DELETE /v1/webhooks/wh-1)" passed
check "GET /v1/tickets -> blocked" "$(gate "$webhook_key" GET /v1/tickets)" blocked

echo "-- API key, ticket.read + ticket.create"
check "GET /v1/tickets -> passes" "$(gate "$both_key" GET /v1/tickets)" passed
check "POST /v1/tickets -> passes" "$(gate "$both_key" POST /v1/tickets '{"subject":"x"}')" passed

echo "-- JWT, ticket.read only"
client=$(identity -X POST -d '{"type":"OAUTH_CLIENT_SECRET","scopes":["ticket.read","ticket.create"]}' "$ID/client-applications/$app_id/credentials")
client_id=$(echo "$client" | field .credentialId); client_secret=$(echo "$client" | field .credential)
jwt=$(curl -s -u "$client_id:$client_secret" -d grant_type=client_credentials -d scope=ticket.read "$GW_ROOT/oauth2/token" | field '.access_token ?? ""')
check "GET /v1/tickets -> passes" "$(gate "$jwt" GET /v1/tickets)" passed
check "POST /v1/tickets -> blocked" "$(gate "$jwt" POST /v1/tickets '{"subject":"x"}')" blocked

echo; echo "Scope smoke: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
