#!/bin/bash
# Narrated walkthrough of the OAuth (client credentials + JWT) path, next to the API-key path.
#
#   client --POST /oauth2/token--> API Gateway (no authorizer) --> pleased-identity: signs a JWT
#   client --Bearer <JWT>--------> API Gateway --> Lambda authorizer: verifies the JWT locally (JWKS cached)
#                                                  --> backend (echo stub) with X-Workspace-Id, X-Scopes, ...
#
# Needs: pleased-identity on :9000 (with its MySQL) and `docker compose up -d` (GATEWAY_AUTH=lambda).
# Optional: run identity with `mvn spring-boot:run | tee target/identity.log` to see its log lines here.
# Scenarios L and M stop and start pleased-identity: in a terminal the script asks you to do it; or set
# STOP_IDENTITY_CMD / START_IDENTITY_CMD. Scenario K runs only when identity issues short tokens
# (IDENTITY_ACCESS_TOKEN_TTL=PT10S).
set -uo pipefail
cd "$(dirname "$0")/.."

GW_ROOT="http://localhost:4566/_aws/execute-api/pleased-poc/poc"
ID="${IDENTITY_HOST_URL:-http://localhost:9000}/api/v1/i"
IKEY="${IDENTITY_INTERNAL_KEY:-poc-internal-key-change-me}"
IDENTITY_LOG="${IDENTITY_LOG:-../pleased-identity/target/identity.log}"
LAMBDA_GROUP="/aws/lambda/pleased-poc-authorizer"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
dim() { printf '\033[2m%s\033[0m\n' "$*"; }
js() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(eval("j"+process.argv[1]))}catch(e){console.log("")}})' "$1"; }
identity() { curl -s -H "X-Internal-Key: $IKEY" -H 'Content-Type: application/json' "$@"; }
now_ms() { node -e 'console.log(Date.now())'; }
log_lines() { [ -f "$IDENTITY_LOG" ] && wc -l < "$IDENTITY_LOG" | tr -d ' ' || echo 0; }
claims_of() { node -e 'const [h,p]=process.argv[1].split(".");const c=JSON.parse(Buffer.from(p,"base64url"));const k=JSON.parse(Buffer.from(h,"base64url")).kid;
  console.log(`     kid=${k.slice(0,8)}…  iss=${c.iss}  aud=${c.aud}  workspace_id=${c.workspace_id}  scope=${[].concat(c.scope??[]).join(" ")}  expires in ${c.exp-Math.floor(Date.now()/1000)} s`)' "$1"; }
short() { echo "${1:0:12}…(masked)"; }

show_identity_log() {
  if [ ! -f "$IDENTITY_LOG" ]; then dim "     (no identity log file; see the header of this script)"; return; fi
  local new; new=$(tail -n +"$(( $1 + 1 ))" "$IDENTITY_LOG" | grep -E "IdentityController|RequestLoggingFilter" | sed -E 's/^.*(IdentityController|RequestLoggingFilter) *: /\1: /')
  if [ -z "$new" ]; then echo "     (no call reached pleased-identity)"; else echo "$new" | sed 's/^/     /'; fi
}

show_lambda_log() {
  sleep 2
  local raw; raw=$(docker compose exec -T localstack awslocal logs filter-log-events \
      --log-group-name "$LAMBDA_GROUP" --start-time "$1" 2>/dev/null | sed -n '/^{/,$p')
  local lines; lines=$(echo "$raw" | node -e '
    let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{
      try{
        (JSON.parse(s).events||[]).map(e=>e.message.trim()).filter(m=>/decision|jwks|Error|REPORT/.test(m)).forEach(m=>{
          if(m.startsWith("REPORT")){const d=m.match(/Duration: ([\d.]+ ms)/);console.log("timing: Lambda ran "+(d?d[1]:"?"))}
          else if(m.includes("{\"")){console.log(m.slice(m.indexOf("{\"")).slice(0,170))}
          else console.log(m.slice(0,170));
        });
      }catch(e){}
    })')
  if [ -z "$lines" ]; then echo "     (authorizer not invoked)"; else echo "$lines" | sed 's/^/     /'; fi
}

# api_call <title> <why> <shown credential> <curl args...>
api_call() {
  local title="$1" why="$2" shown="$3"; shift 3
  echo; bold "━━━ $title"; dim "    $why"
  echo "  1. Client sends    GET /v1/tickets    Authorization: $shown"
  local before_log before_ms resp status body
  before_log=$(log_lines); before_ms=$(now_ms)
  resp=$(curl -s -w $'\n%{http_code}' "$@" "$GW_ROOT/v1/tickets"); status=$(echo "$resp" | tail -1); body=$(echo "$resp" | sed '$d')
  echo "  2. Lambda authorizer:"; show_lambda_log "$before_ms"
  echo "  3. Calls that reached pleased-identity:"; show_identity_log "$before_log"
  echo "  4. Gateway answers the client:  HTTP $status"
  if [ "$status" = "200" ]; then
    echo "$body" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const h=JSON.parse(s).headers;
      console.log("  5. Backend received: x-workspace-id="+h["x-workspace-id"]+"  x-credential-type="+h["x-credential-type"]+"  x-scopes=\""+h["x-scopes"]+"\"")})'
  else
    echo "     body: $body"; echo "  5. Backend: not called"
  fi
}

# token_call <title> <why> <client_id> <client_secret> -> prints, sets TOKEN
token_call() {
  local title="$1" why="$2" id="$3" secret="$4"
  echo; bold "━━━ $title"; dim "    $why"
  echo "  1. Client sends    POST /oauth2/token  grant_type=client_credentials  scope=\"ticket.read ticket.create\"  (Basic client_id:secret)"
  local before_log resp status body
  before_log=$(log_lines)
  resp=$(curl -s -w $'\n%{http_code}' -u "${id}:${secret}" -d grant_type=client_credentials \
    --data-urlencode 'scope=ticket.read ticket.create' "$GW_ROOT/oauth2/token"); status=$(echo "$resp" | tail -1); body=$(echo "$resp" | sed '$d')
  echo "  2. Gateway: route /oauth2/token has no authorizer, forwards to pleased-identity"
  echo "  3. Calls that reached pleased-identity:"; show_identity_log "$before_log"
  echo "  4. Gateway answers the client:  HTTP $status"
  TOKEN=$(echo "$body" | js '.access_token ?? ""')
  if [ -n "$TOKEN" ] && [ "$TOKEN" != "undefined" ]; then echo "     access_token (JWT, never printed) decoded:"; claims_of "$TOKEN"; else echo "     body: $body"; fi
}

pause_for() {
  local cmd="$1" ask="$2"
  if [ -n "$cmd" ]; then bash -c "$cmd"; return 0; fi
  if [ -t 0 ]; then read -r -p "  >>> $ask, then press Enter " _; return 0; fi
  return 1
}

wait_for_identity() { for _ in $(seq 1 60); do curl -s -o /dev/null "${ID%/api/v1/i}/oauth2/jwks" && return 0; sleep 1; done; return 1; }

bold "Setup: an admin issues an OAuth client (client_id + secret) and, for comparison, an API key"
app_id=$(identity -X POST -d '{"workspaceId":"pleased-tech-team","name":"zapier-oauth-walkthrough"}' "$ID/client-applications" | js .id)
client=$(identity -X POST -d '{"type":"OAUTH_CLIENT_SECRET","scopes":["ticket.read","ticket.create"]}' "$ID/client-applications/$app_id/credentials")
client_id=$(echo "$client" | js .credentialId); client_secret=$(echo "$client" | js .credential)
api_key=$(identity -X POST -d '{"scopes":["ticket.read"]}' "$ID/client-applications/$app_id/credentials" | js .credential)
[ -n "$client_secret" ] && [ "${api_key:0:5}" = "plsk_" ] || { echo "Could not reach pleased-identity at $ID: $client"; exit 1; }
echo "  client application $app_id (tenant pleased-tech-team)"
echo "  OAuth client_id=$client_id  secret=(shown once to the admin, masked here)"
echo "  API key $(short "$api_key")"

token_call "G. Get an access token through the gateway" \
  "Client credentials grant. pleased-identity checks the secret hash and signs a JWT (RS256) with workspace_id and scope." \
  "$client_id" "$client_secret"
token=$TOKEN

token_call "I. Wrong client secret" \
  "pleased-identity answers 401 invalid_client; the gateway passes it through. No token, nothing to call the API with." \
  "$client_id" "not-the-secret"

api_call "H. Call the API with the JWT (first call)" \
  "The Lambda has no signing keys yet: it fetches the JWKS once, then verifies signature, iss, aud, exp and workspace_id itself." \
  "Bearer $(short "$token")" -H "Authorization: Bearer $token"

api_call "H2. Same JWT again" \
  "Signing keys are cached in the warm Lambda: no call to pleased-identity at all. (Compare: an API key always costs one call.)" \
  "Bearer $(short "$token")" -H "Authorization: Bearer $token"

tampered=$(node -e 'const [h,p,s]=process.argv[1].split(".");const c=JSON.parse(Buffer.from(p,"base64url"));c.workspace_id="another-tenant";
  console.log([h,Buffer.from(JSON.stringify(c)).toString("base64url"),s].join("."))' "$token")
api_call "J. Tampered JWT (workspace_id changed to another tenant)" \
  "The payload no longer matches the signature: rejected without asking pleased-identity." \
  "Bearer <JWT with workspace_id=another-tenant>" -H "Authorization: Bearer $tampered"

unsigned=$(node -e 'const [,p]=process.argv[1].split(".");console.log([Buffer.from("{\"alg\":\"none\"}").toString("base64url"),p,""].join("."))' "$token")
api_call "J2. Unsigned JWT (alg=none)" \
  "Classic JWT attack: only RS256 is accepted." \
  "Bearer <JWT with alg=none>" -H "Authorization: Bearer $unsigned"

echo; bold "Identity outage and key rotation (scenarios M and L)"
if pause_for "${STOP_IDENTITY_CMD:-}" "Stop pleased-identity (Ctrl+C its terminal)"; then
  sleep 2
  api_call "M1. pleased-identity down: same JWT" \
    "Verified with the cached keys, so OAuth callers keep working during a short Identity outage." \
    "Bearer $(short "$token")" -H "Authorization: Bearer $token"
  api_call "M2. pleased-identity down: API key" \
    "The API-key path needs pleased-identity on every call: fails closed with 500." \
    "Bearer $(short "$api_key")" -H "Authorization: Bearer $api_key"

  pause_for "${START_IDENTITY_CMD:-}" "Start pleased-identity again" && wait_for_identity
  sleep 11
  api_call "L1. pleased-identity restarted: old JWT" \
    "A restart generates a new signing key (new kid). The Lambda still trusts its cached old key, and the token is genuinely signed and not expired: accepted until the cache ages out (JWKS_MAX_AGE_SECONDS, 300) or exp." \
    "Bearer $(short "$token")" -H "Authorization: Bearer $token"
  token_call "L2. Get a new token" "Signed with the new key." "$client_id" "$client_secret"
  sleep 11
  api_call "L3. New JWT" "Unknown kid: the Lambda refetches the JWKS once and finds the new key: 200." \
    "Bearer $(short "$TOKEN")" -H "Authorization: Bearer $TOKEN"
  token=$TOKEN
else
  dim "  skipped: not a terminal and STOP_IDENTITY_CMD / START_IDENTITY_CMD not set"
fi

expires_in=$(node -e 'const c=JSON.parse(Buffer.from(process.argv[1].split(".")[1],"base64url"));console.log(c.exp-Math.floor(Date.now()/1000))' "$token")
if [ "$expires_in" -le 30 ]; then
  echo; bold "K. Expired JWT"; dim "    waiting $((expires_in + 61)) s (token lifetime + 60 s clock-skew allowance)"
  sleep $((expires_in + 61))
  api_call "K. Same JWT after it expired" "exp is in the past: 401, no call to pleased-identity." \
    "Bearer $(short "$token")" -H "Authorization: Bearer $token"
else
  echo; dim "K. Expired JWT: skipped (token lives ${expires_in} s; start pleased-identity with IDENTITY_ACCESS_TOKEN_TTL=PT10S to run it)"
fi

echo; bold "Takeaways"
cat <<'EOF'
  - /oauth2/token is the only pleased-identity path the gateway exposes; it has no authorizer because the
    endpoint authenticates the client itself. /api/v1/i/* stays private.
  - JWT: verified in the Lambda with cached public keys. No Identity call per request, survives short outages.
  - API key: one Identity call per request, revocation is immediate, fails with 500 when Identity is down.
  - Revoking an OAuth client stops new tokens; an issued JWT stays valid until exp (5 min by default).
  - Signing keys are generated at startup in this PoC: a restart rotates the key. Old tokens stay valid until the
    Lambda's JWKS cache ages out or they expire (L1); new tokens trigger one JWKS refetch (L3).
EOF
