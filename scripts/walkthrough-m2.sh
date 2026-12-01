#!/bin/bash
# Narrated walkthrough of the gateway: for each scenario, shows every hop a request takes.
#
#   client --> API Gateway --> Lambda authorizer --> pleased-identity /credentials/validate
#                   |                 (Allow + context / Unauthorized)
#                   +--> backend (echo stub) with X-Workspace-Id, X-Scopes, ...
#
# Needs: pleased-identity on :9000 and `docker compose up -d` (GATEWAY_AUTH=lambda).
# Optional: run identity with `mvn spring-boot:run | tee target/identity.log` to see its log lines here too.
set -uo pipefail
cd "$(dirname "$0")/.."

GW="http://localhost:4566/_aws/execute-api/pleased-poc/poc/v1"
ID="${IDENTITY_HOST_URL:-http://localhost:9000}/api/v1/i"
IKEY="${IDENTITY_INTERNAL_KEY:-poc-internal-key-change-me}"
IDENTITY_LOG="${IDENTITY_LOG:-../pleased-identity/target/identity.log}"
LAMBDA_GROUP="/aws/lambda/pleased-poc-authorizer"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
dim() { printf '\033[2m%s\033[0m\n' "$*"; }
mask() { echo "$1" | sed -E 's/^(plsk_[0-9a-f]{6})[^ ]*/\1…(masked)/'; }
js() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(eval("j"+process.argv[1]))}catch(e){console.log("")}})' "$1"; }
identity() { curl -s -H "X-Internal-Key: $IKEY" -H 'Content-Type: application/json' "$@"; }
now_ms() { node -e 'console.log(Date.now())'; }
log_lines() { [ -f "$IDENTITY_LOG" ] && wc -l < "$IDENTITY_LOG" | tr -d ' ' || echo 0; }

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
        const events=JSON.parse(s).events||[];
        const pick=events.map(e=>e.message.trim()).filter(m=>/decision|Unauthorized|Error|REPORT/.test(m));
        pick.forEach(m=>{
          if(m.startsWith("REPORT")){const d=m.match(/Duration: ([\d.]+ ms)/);console.log("timing: Lambda ran "+(d?d[1]:"?"))}
          else if(m.includes("decision")){console.log("decision: "+m.slice(m.indexOf("{")))}
          else if(m.includes("Unauthorized")){console.log("decision: threw Unauthorized -> gateway answers 401")}
          else console.log(m.slice(0,160));
        });
      }catch(e){}
    })')
  if [ -z "$lines" ]; then echo "     (authorizer not invoked)"; else echo "$lines" | sort -u | sed 's/^/     /'; fi
}

step() {
  local title="$1" why="$2"; shift 2
  echo; bold "━━━ $title"; dim "    $why"
  local auth_shown="(none)"
  for a in "$@"; do case "$a" in
    "Authorization: Bearer "*) auth_shown="Bearer $(mask "${a#Authorization: Bearer }")";;
    "Authorization: "*) auth_shown="${a#Authorization: }";;
  esac; done
  echo "  1. Client sends    GET /v1/tickets?probe=1    Authorization: $auth_shown"

  local before_log before_ms resp status body
  before_log=$(log_lines); before_ms=$(now_ms)
  resp=$(curl -s -w $'\n%{http_code}' "$@" "$GW/tickets?probe=1")
  status=$(echo "$resp" | tail -1); body=$(echo "$resp" | sed '$d')

  echo "  2. Gateway asks the Lambda authorizer:"
  show_lambda_log "$before_ms"
  echo "  3. Authorizer asks pleased-identity (POST /api/v1/i/credentials/validate):"
  show_identity_log "$before_log"
  echo "  4. Gateway answers the client:  HTTP $status"
  if [ "$status" = "200" ]; then
    echo "  5. Backend (echo stub) received:"
    echo "$body" | node -e '
      let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const j=JSON.parse(s);const h=j.headers;
        console.log("     "+j.method+" "+j.path+"  query="+JSON.stringify(j.query));
        ["x-workspace-id","x-client-application-id","x-credential-type","x-scopes","x-request-id"]
          .forEach(k=>console.log("     "+k.padEnd(26)+(h[k]??"(not set)")));
        console.log("     authorization             "+(h.authorization?"(passed through: still present)":"(not set)"));
      })'
  else
    echo "     body: $body"
    echo "  5. Backend (echo stub): not called; the request stopped at the gateway"
  fi
}

bold "Setup: ask pleased-identity for a real API key (what an admin would do once)"
app_id=$(identity -X POST -d '{"workspaceId":"pleased-tech-team","name":"zapier-walkthrough"}' "$ID/client-applications" | js .id)
issued=$(identity -X POST -d '{"scopes":["ticket.read","ticket.create"]}' "$ID/client-applications/$app_id/credentials")
key=$(echo "$issued" | js .credential); key_id=$(echo "$issued" | js .credentialId)
[ "${key:0:5}" = "plsk_" ] || { echo "Could not reach pleased-identity at $ID: $issued"; exit 1; }
echo "  client application $app_id (tenant pleased-tech-team)"
echo "  API key $(mask "$key")  credentialId=$key_id  scopes=ticket.read ticket.create"

step "A. No key" \
  "The authorizer's identity source (the Authorization header) is missing, so API Gateway answers 401 itself without running the Lambda."
step "B. Wrong scheme (Basic instead of Bearer)" \
  "The header exists, so the Lambda runs, but it finds no Bearer credential and rejects without calling pleased-identity." \
  -H "Authorization: Basic abc"
step "C. Made-up key" \
  "Looks like a key, so the authorizer asks pleased-identity, which answers active=false." \
  -H "Authorization: Bearer plsk_00000000000000000000000000000000_madeup"
step "D. Valid key" \
  "pleased-identity answers active=true; the gateway forwards with the authorizer's context as headers." \
  -H "Authorization: Bearer $key"

echo; bold "Revoke the key in pleased-identity (an admin removes Zapier's access)"
echo "  DELETE /api/v1/i/credentials/$key_id -> HTTP $(curl -s -o /dev/null -w '%{http_code}' -H "X-Internal-Key: $IKEY" -X DELETE "$ID/credentials/$key_id")"

step "E. Same key after revoke" \
  "LocalStack never caches authorizer results, so the very next call is refused. Real AWS may allow it until its cache expires." \
  -H "Authorization: Bearer $key"

AWS() { docker compose exec -T localstack awslocal "$@" 2>/dev/null; }
FN="pleased-poc-authorizer"
original_env=$(AWS lambda get-function-configuration --function-name "$FN" --query 'Environment' --output json)

set_authorizer_env() {
  local env; env=$(echo "$original_env" | node -e '
    let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const e=JSON.parse(s);
      Object.assign(e.Variables,JSON.parse(process.argv[1]));console.log(JSON.stringify(e))})' "$1")
  AWS lambda update-function-configuration --function-name "$FN" --environment "$env" >/dev/null
  for _ in $(seq 1 30); do
    [ "$(AWS lambda get-function-configuration --function-name "$FN" --query LastUpdateStatus --output text | tr -d '\r')" = "Successful" ] && return
    sleep 1
  done
}
restore_authorizer() { set_authorizer_env '{}'; }
trap restore_authorizer EXIT

new_key=$(identity -X POST -d '{"scopes":["ticket.read"]}' "$ID/client-applications/$app_id/credentials" | js .credential)

echo; bold "Simulate pleased-identity failures by re-pointing the authorizer (pleased-identity itself keeps running)"
set_authorizer_env '{"IDENTITY_URL":"http://host.docker.internal:9099"}'
step "F1. pleased-identity unreachable (authorizer points at a closed port)" \
  "fetch fails, the Lambda throws a non-Unauthorized error, the gateway must fail closed (5xx, backend never called)." \
  -H "Authorization: Bearer $new_key"

set_authorizer_env '{"IDENTITY_INTERNAL_KEY":"wrong-internal-key"}'
step "F3. pleased-identity answers 401 (wrong X-Internal-Key, a config error)" \
  "Identity rejects the authorizer itself; the Lambda treats any non-2xx as an error, not as an invalid key." \
  -H "Authorization: Bearer $new_key"

restore_authorizer; trap - EXIT
step "F-check. Same valid key after restoring the authorizer" \
  "Proves the key was never the problem: the 5xx above came from the failing dependency." \
  -H "Authorization: Bearer $new_key"

echo; bold "Takeaways"
cat <<'EOF'
  - No Authorization header: API Gateway rejects it itself (401) before running the authorizer.
  - With the header, the Lambda authorizer runs; it calls pleased-identity only for a Bearer credential.
  - Rejected requests never reach the backend; allowed ones arrive with X-Workspace-Id, X-Client-Application-Id,
    X-Credential-Type and X-Scopes, which the Orchestrator trusts instead of re-checking the key.
  - The original Authorization header (the raw key) is also passed through to the backend (see step D).
    Open question for the Orchestrator contract: strip it at the gateway, or let the Orchestrator ignore it.
  - If pleased-identity is down or rejects the authorizer (F1, F3), the gateway fails closed: 500 {"message":null},
    backend never called. The key stays valid (F-check). Finding: map AUTHORIZER_FAILURE to 503 + Retry-After.
EOF
