#!/bin/bash
# M6 end-to-end: a workspace admin signs in on pleased-identity (authorization code + PKCE, partner client "postman"),
# the code is exchanged THROUGH THE GATEWAY, and the token is used on the public API. Works with echo-stub or the
# real Orchestrator behind the gateway. Needs: local pleased-core on :8080 (seeded by pleased-coordinator's
# scripts/seed-local-db.sh), pleased-identity on :9000, then `docker compose up -d` here. Test values only.
set -uo pipefail
cd "$(dirname "$0")/.."

GW_ROOT="http://localhost:4566/_aws/execute-api/pleased-poc/poc"
IDENTITY="${IDENTITY_URL:-http://localhost:9000}"
CLIENT=postman
SECRET="${IDENTITY_POSTMAN_CLIENT_SECRET:-poc-postman-secret-change-me}"
ADMIN="${CORE_ADMIN_EMAIL:-local.admin@local.dev}"
PASSWORD="${CORE_PASSWORD:-Pleased123!}"
REDIRECT="https://oauth.pstmn.io/v1/callback"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1 (expected $3, got $2)"; fail=$((fail+1)); fi; }
field() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(eval("j"+process.argv[1]))}catch(e){console.log("INVALID_JSON")}})' "$1"; }
claim() { node -e 'const c=JSON.parse(Buffer.from(process.argv[1].split(".")[1],"base64url"));const v=c[process.argv[2]];console.log(Array.isArray(v)?[...v].sort().join(" "):v)' -- "$1" "$2"; }
query_param() { node -e 'try{console.log(new URL(process.argv[1]).searchParams.get(process.argv[2])??"")}catch{console.log("")}' -- "$1" "$2"; }
urlencode() { node -e 'console.log(encodeURIComponent(process.argv[1]))' -- "$1"; }
new_verifier() { node -e 'console.log(require("crypto").randomBytes(32).toString("base64url"))'; }
challenge_of() { node -e 'console.log(require("crypto").createHash("sha256").update(process.argv[1]).digest("base64url"))' -- "$1"; }
location() { curl -s -o /dev/null -w '%{redirect_url}' -b "$1" -c "$1" "${@:2}"; }
# gate <token> <METHOD> <path> [body] -> blocked (gateway 403) | unauthenticated (401) | passed (reached the backend)
gate() {
  local out; out=$(curl -s -w '\n%{http_code}' -X "$2" -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    ${4:+-d "$4"} "$GW_ROOT$3")
  if echo "$out" | grep -q '"Message":"User is not authorized'; then echo blocked
  elif [ "$(echo "$out" | tail -1)" = 401 ]; then echo unauthenticated
  else echo passed; fi
}

jar="$WORK/browser.jar"
sign_in_as_admin() {
  local csrf
  csrf=$(curl -s -b "$jar" -c "$jar" "$IDENTITY/login" | grep -o 'name="_csrf"[^>]*value="[^"]*"' | sed 's/.*value="//;s/"$//')
  location "$jar" -X POST --data-urlencode "username=$ADMIN" \
    --data-urlencode "password=$PASSWORD" --data-urlencode "_csrf=$csrf" "$IDENTITY/login" >/dev/null
}
# connect <scope> -> token response JSON (browser part on Identity, code exchange through the gateway)
connect() {
  local verifier url page="$WORK/consent.html" status callback state scopes=()
  verifier=$(new_verifier)
  url="$IDENTITY/oauth2/authorize?response_type=code&client_id=$CLIENT&redirect_uri=$(urlencode "$REDIRECT")"
  url+="&scope=$(urlencode "$1")&state=m6&code_challenge=$(challenge_of "$verifier")&code_challenge_method=S256"
  status=$(curl -s -o "$page" -w '%{http_code}' -b "$jar" -c "$jar" "$url")
  if [ "$status" = 200 ]; then
    state=$(grep -o 'name="state" value="[^"]*"' "$page" | head -1 | sed 's/.*value="//;s/"$//')
    while read -r scope; do scopes+=(--data-urlencode "scope=$scope"); done \
      < <(grep -o 'name="scope"[^>]*value="[^"]*"\|value="[^"]*"[^>]*name="scope"' "$page" | grep -o 'value="[^"]*"' | sed 's/value="//;s/"$//')
    callback=$(location "$jar" -X POST --data-urlencode "client_id=$CLIENT" --data-urlencode "state=$state" \
      "${scopes[@]}" "$IDENTITY/oauth2/authorize")
  else
    callback=$(location "$jar" "$url")
  fi
  curl -s -u "$CLIENT:$SECRET" -d grant_type=authorization_code --data-urlencode "code=$(query_param "$callback" code)" \
    --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode "code_verifier=$verifier" "$GW_ROOT/oauth2/token"
}

location "$jar" "$IDENTITY/oauth2/authorize?response_type=code&client_id=$CLIENT" >/dev/null
sign_in_as_admin

echo "-- admin connects with ticket.read + ticket.create (code exchanged via the gateway)"
tokens=$(connect "ticket.read ticket.create")
access=$(echo "$tokens" | field '.access_token ?? ""'); refresh_token=$(echo "$tokens" | field '.refresh_token ?? ""')
check "token via gateway" "$(echo "$access" | awk -F. '{print NF}')" 3
check "sub = admin's pleased-core user id" "$([[ "$(claim "$access" sub)" =~ ^[0-9]+$ ]] && echo core-id)" core-id
check "GET /v1/tickets" "$(gate "$access" GET /v1/tickets)" passed
check "POST /v1/tickets" "$(gate "$access" POST /v1/tickets '{"subject":"m6 smoke","description":"signed-in admin"}')" passed
check "DELETE /v1/tickets/abc-123 (no scope opens it)" "$(gate "$access" DELETE /v1/tickets/abc-123)" blocked

echo "-- refresh through the gateway"
refreshed=$(curl -s -u "$CLIENT:$SECRET" -d grant_type=refresh_token --data-urlencode "refresh_token=$refresh_token" \
  "$GW_ROOT/oauth2/token" | field '.access_token ?? ""')
check "refreshed token works" "$(gate "$refreshed" GET /v1/tickets)" passed

echo "-- admin connects with ticket.read only"
read_only=$(connect "ticket.read" | field '.access_token ?? ""')
check "GET /v1/tickets" "$(gate "$read_only" GET /v1/tickets)" passed
check "POST /v1/tickets" "$(gate "$read_only" POST /v1/tickets '{"subject":"x","description":"y"}')" blocked

echo; echo "M6 smoke: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
