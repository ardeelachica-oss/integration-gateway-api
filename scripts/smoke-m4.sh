#!/bin/bash
# M4 end-to-end test, JWT path: client --POST /oauth2/token--> gateway --> pleased-identity (signs JWT)
#                                client --Bearer JWT--> gateway --> Lambda (verifies with JWKS) --> backend
# Needs: pleased-identity on :9000 (with its MySQL), then `docker compose up -d` here (GATEWAY_AUTH=lambda).
# Pass/fail only; for the narrated version run walkthrough-m3.sh.
set -uo pipefail
cd "$(dirname "$0")/.."

GW_ROOT="http://localhost:4566/_aws/execute-api/pleased-poc/poc"
API="$GW_ROOT/v1/tickets"
TOKEN_URL="$GW_ROOT/oauth2/token"
ID="${IDENTITY_HOST_URL:-http://localhost:9000}/api/v1/i"
IKEY="${IDENTITY_INTERNAL_KEY:-poc-internal-key-change-me}"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1 (expected $3, got $2)"; fail=$((fail+1)); fi; }
field() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(eval("j"+process.argv[1]))}catch(e){console.log("INVALID_JSON")}})' "$1"; }
identity() { curl -s -H "X-Internal-Key: $IKEY" -H 'Content-Type: application/json' "$@"; }
status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
claim() { node -e 'const c=JSON.parse(Buffer.from(process.argv[1].split(".")[1],"base64url"));const v=c[process.argv[2]];console.log(Array.isArray(v)?[...v].sort().join(" "):v)' "$1" "$2"; }
get_token() { curl -s -u "$1:$2" -d grant_type=client_credentials --data-urlencode "scope=$3" "$TOKEN_URL"; }
with_claims() { node -e 'const [h,p,s]=process.argv[1].split(".");const c=JSON.parse(Buffer.from(p,"base64url"));Object.assign(c,JSON.parse(process.argv[2]));
  console.log([h,Buffer.from(JSON.stringify(c)).toString("base64url"),s].join("."))' "$1" "$2"; }

app_id=$(identity -X POST -d '{"workspaceId":"pleased-tech-team","name":"zapier-m4"}' "$ID/client-applications" | field .id)
client=$(identity -X POST -d '{"type":"OAUTH_CLIENT_SECRET","scopes":["ticket.read","ticket.create"]}' "$ID/client-applications/$app_id/credentials")
client_id=$(echo "$client" | field .credentialId); client_secret=$(echo "$client" | field .credential)
[ -n "$client_secret" ] && [ "$client_secret" != "INVALID_JSON" ] || { echo "Could not issue an OAuth client from $ID: $client"; exit 1; }
api_key=$(identity -X POST -d '{"scopes":["ticket.read"]}' "$ID/client-applications/$app_id/credentials" | field .credential)

echo "-- token endpoint (through the gateway, no authorizer)"
response=$(get_token "$client_id" "$client_secret" "ticket.read ticket.create")
token=$(echo "$response" | field '.access_token ?? ""')
check "client credentials -> token_type Bearer" "$(echo "$response" | field .token_type)" Bearer
check "token is a JWT (3 parts)" "$(echo "$token" | awk -F. '{print NF}')" 3
check "claim iss" "$(claim "$token" iss)" http://pleased-identity
check "claim aud" "$(claim "$token" aud)" pleased-public-api
check "claim workspace_id" "$(claim "$token" workspace_id)" pleased-tech-team
check "claim client_application_id" "$(claim "$token" client_application_id)" "$app_id"
check "claim scope" "$(claim "$token" scope)" "ticket.create ticket.read"
check "wrong client secret -> 401" "$(status -u "${client_id}:wrong" -d grant_type=client_credentials "$TOKEN_URL")" 401
check "unknown client -> 401" "$(status -u "nobody:wrong" -d grant_type=client_credentials "$TOKEN_URL")" 401
check "scope not granted -> 400 invalid_scope" "$(get_token "$client_id" "$client_secret" admin | field .error)" invalid_scope
narrow=$(get_token "$client_id" "$client_secret" ticket.read | field '.access_token ?? ""')
check "narrower scope request -> narrower token" "$(claim "$narrow" scope)" ticket.read
check "internal API not exposed via gateway -> 403/404" \
  "$(s=$(status -X POST "$GW_ROOT/api/v1/i/credentials/validate"); [ "$s" = 403 ] || [ "$s" = 404 ] && echo blocked || echo "$s")" blocked

echo "-- API calls with the JWT"
out=$(curl -s -H "Authorization: Bearer $token" "$API?probe=1")
check "valid JWT -> reaches backend" "$(echo "$out" | field .path)" /v1/tickets
check "X-Workspace-Id forwarded" "$(echo "$out" | field '.headers["x-workspace-id"]')" pleased-tech-team
check "X-Client-Application-Id forwarded" "$(echo "$out" | field '.headers["x-client-application-id"]')" "$app_id"
check "X-Credential-Type forwarded" "$(echo "$out" | field '.headers["x-credential-type"]')" OAUTH_ACCESS_TOKEN
check "X-Scopes forwarded" "$(echo "$out" | field '.headers["x-scopes"].split(" ").sort().join(" ")')" "ticket.create ticket.read"
check "narrow JWT -> X-Scopes ticket.read" "$(curl -s -H "Authorization: Bearer $narrow" "$API" | field '.headers["x-scopes"]')" ticket.read

echo "-- rejected JWTs (never reach the backend)"
check "tampered workspace_id -> 401" "$(status -H "Authorization: Bearer $(with_claims "$token" '{"workspace_id":"another-tenant"}')" "$API")" 401
check "tampered exp (extended) -> 401" "$(status -H "Authorization: Bearer $(with_claims "$token" '{"exp":4102444800}')" "$API")" 401
check "truncated signature -> 401" "$(status -H "Authorization: Bearer ${token%?????}" "$API")" 401
none_token="$(node -e 'console.log(Buffer.from("{\"alg\":\"none\"}").toString("base64url"))').$(echo "$token" | cut -d. -f2)."
check "alg=none -> 401" "$(status -H "Authorization: Bearer $none_token" "$API")" 401
hs_token="$(node -e 'console.log(Buffer.from(JSON.stringify({alg:"HS256",kid:process.argv[1]})).toString("base64url"))' "$(node -e 'console.log(JSON.parse(Buffer.from(process.argv[1].split(".")[0],"base64url")).kid)' "$token")").$(echo "$token" | cut -d. -f2).$(echo "$token" | cut -d. -f3)"
check "alg switched to HS256 -> 401" "$(status -H "Authorization: Bearer $hs_token" "$API")" 401
check "garbage with two dots -> 401" "$(status -H 'Authorization: Bearer a.b.c' "$API")" 401

echo "-- both credential types side by side, then revoke"
check "API key on the same client application still works" \
  "$(curl -s -H "Authorization: Bearer $api_key" "$API" | field '.headers["x-credential-type"]')" API_KEY
check "revoke OAuth client -> 204" "$(status -H "X-Internal-Key: $IKEY" -X DELETE "$ID/credentials/$client_id")" 204
check "revoked client -> no new token (401)" "$(status -u "${client_id}:${client_secret}" -d grant_type=client_credentials "$TOKEN_URL")" 401
check "already-issued JWT still valid until exp (by design)" "$(status -H "Authorization: Bearer $token" "$API")" 200

echo; echo "M4 smoke: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
