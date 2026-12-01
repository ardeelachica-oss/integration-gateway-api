#!/bin/bash
# Header-spoofing check: client-sent X-Workspace-Id, X-Client-Application-Id, X-Credential-Type, X-Scopes and
# X-Request-Id must never reach the backend; the authorizer's values (or a 403) win.
# Needs: pleased-identity on :9000, then `docker compose up -d` here (GATEWAY_AUTH=lambda). Creates throwaway keys.
set -uo pipefail
cd "$(dirname "$0")/.."

GW_ROOT="http://localhost:4566/_aws/execute-api/pleased-poc/poc"
API="$GW_ROOT/v1/tickets"
ID="${IDENTITY_HOST_URL:-http://localhost:9000}/api/v1/i"
IKEY="${IDENTITY_INTERNAL_KEY:-poc-internal-key-change-me}"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1 (expected '$3', got '$2')"; fail=$((fail+1)); fi; }
field() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);const v=eval("j"+process.argv[1]);console.log(v===undefined?"<absent>":v)}catch(e){console.log("INVALID_JSON")}})' "$1"; }
identity() { curl -s -H "X-Internal-Key: $IKEY" -H 'Content-Type: application/json' "$@"; }
token() { curl -s -u "$1:$2" -d grant_type=client_credentials ${3:+--data-urlencode "scope=$3"} "$GW_ROOT/oauth2/token" | field '.access_token ?? ""'; }

spoof=(-H 'X-Workspace-Id: evil-tenant' -H 'X-Client-Application-Id: evil-app' -H 'X-Credential-Type: ADMIN'
       -H 'X-Scopes: admin ticket.delete' -H 'X-Request-Id: client-chosen-id')
spoof_lower=(-H 'x-workspace-id: evil-tenant' -H 'x-client-application-id: evil-app' -H 'x-credential-type: ADMIN'
             -H 'x-scopes: admin ticket.delete' -H 'x-request-id: client-chosen-id')

# expect_authorizer <label> <echo-json> <app_id> <credential_type> <scopes>
expect_authorizer() {
  check "$1: X-Workspace-Id" "$(echo "$2" | field '.headers["x-workspace-id"]')" pleased-tech-team
  check "$1: X-Client-Application-Id" "$(echo "$2" | field '.headers["x-client-application-id"]')" "$3"
  check "$1: X-Credential-Type" "$(echo "$2" | field '.headers["x-credential-type"]')" "$4"
  check "$1: X-Scopes" "$(echo "$2" | field '.headers["x-scopes"]')" "$5"
  check "$1: X-Request-Id is the gateway's" \
    "$(echo "$2" | field '.headers["x-request-id"]?.includes("client-chosen") ? "client value" : "gateway value"')" "gateway value"
}

app_id=$(identity -X POST -d '{"workspaceId":"pleased-tech-team","name":"spoof-check"}' "$ID/client-applications" | field .id)
key=$(identity -X POST -d '{"scopes":["ticket.read"]}' "$ID/client-applications/$app_id/credentials" | field .credential)
key_noscope=$(identity -X POST -d '{"scopes":[]}' "$ID/client-applications/$app_id/credentials" | field .credential)
client=$(identity -X POST -d '{"type":"OAUTH_CLIENT_SECRET","scopes":["ticket.read"]}' "$ID/client-applications/$app_id/credentials")
client_id=$(echo "$client" | field .credentialId); client_secret=$(echo "$client" | field .credential)
jwt=$(token "$client_id" "$client_secret" ticket.read)
jwt_noscope=$(token "$client_id" "$client_secret")
[ "${key:0:5}" = "plsk_" ] && [ -n "$jwt" ] || { echo "Setup failed: key=$key jwt=$jwt"; exit 1; }

echo "-- A. API key + spoofed headers"
expect_authorizer "A" "$(curl -s -H "Authorization: Bearer $key" "${spoof[@]}" "$API")" "$app_id" API_KEY ticket.read

echo "-- B. API key + spoofed headers, lower-case names"
expect_authorizer "B" "$(curl -s -H "Authorization: Bearer $key" "${spoof_lower[@]}" "$API")" "$app_id" API_KEY ticket.read

echo "-- C. JWT + spoofed headers"
expect_authorizer "C" "$(curl -s -H "Authorization: Bearer $jwt" "${spoof[@]}" "$API")" "$app_id" OAUTH_ACCESS_TOKEN ticket.read

status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

echo "-- D. API key with NO scopes + spoofed X-Scopes (empty context value -> authorizer denies)"
check "D: no-scope API key -> 403" "$(status -H "Authorization: Bearer $key_noscope" "${spoof[@]}" "$API")" 403

echo "-- E. JWT with NO scope + spoofed X-Scopes (empty context value -> authorizer denies)"
check "E: no-scope JWT -> 403" "$(status -H "Authorization: Bearer $jwt_noscope" "${spoof[@]}" "$API")" 403

echo; echo "Spoof check: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
