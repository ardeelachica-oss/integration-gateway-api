#!/bin/bash
# M2 smoke test: gateway -> Lambda authorizer -> pleased-identity validate -> backend with context headers.
# Needs: pleased-identity on :9000, then `docker compose up -d` here (GATEWAY_AUTH=lambda, the default).
set -uo pipefail
cd "$(dirname "$0")/.."

GW="http://localhost:4566/_aws/execute-api/pleased-poc/poc/v1"
ID="${IDENTITY_HOST_URL:-http://localhost:9000}/api/v1/i"
IKEY="${IDENTITY_INTERNAL_KEY:-poc-internal-key-change-me}"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1 (expected $3, got $2)"; fail=$((fail+1)); fi; }
field() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(eval("j"+process.argv[1]))}catch(e){console.log("INVALID_JSON")}})' "$1"; }
identity() { curl -s -H "X-Internal-Key: $IKEY" -H 'Content-Type: application/json' "$@"; }
status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

app_id=$(identity -X POST -d '{"workspaceId":"pleased-tech-team","name":"zapier-m2"}' "$ID/client-applications" | field .id)
issued=$(identity -X POST -d '{"scopes":["ticket.read","ticket.create"]}' "$ID/client-applications/$app_id/credentials")
key=$(echo "$issued" | field .credential); key_id=$(echo "$issued" | field .credentialId)
[ "${key:0:5}" = "plsk_" ] || { echo "Could not issue a key from pleased-identity at $ID: $issued"; exit 1; }

check "no Authorization header -> 401" "$(status "$GW/tickets")" 401
check "not a Bearer credential -> 401" "$(status -H 'Authorization: Basic abc' "$GW/tickets")" 401
check "unknown key -> 401" "$(status -H 'Authorization: Bearer plsk_00000000000000000000000000000000_nope' "$GW/tickets")" 401
check "tampered key -> 401" "$(status -H "Authorization: Bearer ${key}x" "$GW/tickets")" 401

out=$(curl -s -H "Authorization: Bearer $key" "$GW/tickets?probe=1")
check "valid key -> reaches backend" "$(echo "$out" | field .path)" /v1/tickets
check "X-Workspace-Id forwarded" "$(echo "$out" | field '.headers["x-workspace-id"]')" pleased-tech-team
check "X-Client-Application-Id forwarded" "$(echo "$out" | field '.headers["x-client-application-id"]')" "$app_id"
check "X-Scopes forwarded" "$(echo "$out" | field '.headers["x-scopes"].split(" ").sort().join(" ")')" "ticket.create ticket.read"
check "X-Credential-Type forwarded" "$(echo "$out" | field '.headers["x-credential-type"]')" API_KEY
check "X-Request-Id still forwarded" "$(echo "$out" | field '.headers["x-request-id"] ? true : false')" true

check "revoke key in identity -> 204" "$(status -H "X-Internal-Key: $IKEY" -X DELETE "$ID/credentials/$key_id")" 204
check "revoked key -> 401 (no authorizer cache in LocalStack)" "$(status -H "Authorization: Bearer $key" "$GW/tickets")" 401

echo; echo "M2 smoke: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
