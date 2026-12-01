#!/bin/bash
# LocalStack "ready" init hook: builds the PoC REST API.
#
#   ANY /v1/{proxy+}     ->  HTTP_PROXY  ->  ${ORCHESTRATOR_URL}/v1/{proxy}
#   POST /oauth2/token   ->  HTTP_PROXY  ->  ${IDENTITY_URL}/oauth2/token   (lambda mode; no authorizer)
#
# GATEWAY_AUTH=lambda (default): a Lambda REQUEST authorizer asks pleased-identity to validate the Bearer credential.
# GATEWAY_AUTH=none: no authorizer (the M1 setup).
set -euo pipefail

API_ID="pleased-poc"          # fixed id via the _custom_id_ tag, so URLs survive restarts
API_NAME="pleased-public-api-poc"
STAGE="poc"
BACKEND="${ORCHESTRATOR_URL:-http://echo-stub:8089}"
AUTH_MODE="${GATEWAY_AUTH:-lambda}"
REGION="${AWS_DEFAULT_REGION:-eu-central-1}"
ACCOUNT="000000000000"
AUTHORIZER_FN="pleased-poc-authorizer"
IDENTITY="${IDENTITY_URL:-http://host.docker.internal:9000}"

# awslocal ships in the LocalStack image; fall back to the plain AWS CLI if a release drops it.
if command -v awslocal >/dev/null 2>&1; then
  aws_() { awslocal "$@"; }
else
  aws_() { aws --endpoint-url=http://localhost:4566 "$@"; }
fi

log() { echo "[gateway-init] $*"; }

if aws_ apigateway get-rest-api --rest-api-id "$API_ID" >/dev/null 2>&1; then
  log "REST API $API_ID already exists, nothing to do"
  exit 0
fi

log "creating REST API $API_ID -> $BACKEND"
aws_ apigateway create-rest-api \
  --name "$API_NAME" \
  --endpoint-configuration types=REGIONAL \
  --tags "{\"_custom_id_\":\"$API_ID\"}" >/dev/null

ROOT_ID=$(aws_ apigateway get-resources --rest-api-id "$API_ID" \
  --query "items[?path=='/'].id" --output text)

V1_ID=$(aws_ apigateway create-resource --rest-api-id "$API_ID" \
  --parent-id "$ROOT_ID" --path-part v1 --query id --output text)

PROXY_ID=$(aws_ apigateway create-resource --rest-api-id "$API_ID" \
  --parent-id "$V1_ID" --path-part '{proxy+}' --query id --output text)

create_authorizer() {
  local zip=/tmp/authorizer.zip
  (cd /opt/authorizer && python3 -m zipfile -c "$zip" index.mjs)
  aws_ lambda create-function \
    --function-name "$AUTHORIZER_FN" \
    --runtime nodejs22.x \
    --handler index.handler \
    --timeout 5 \
    --zip-file "fileb://$zip" \
    --role "arn:aws:iam::$ACCOUNT:role/pleased-poc-authorizer" \
    --environment "Variables={IDENTITY_URL=$IDENTITY,IDENTITY_INTERNAL_KEY=${IDENTITY_INTERNAL_KEY:-},TOKEN_ISSUER=${TOKEN_ISSUER:-http://pleased-identity},TOKEN_AUDIENCE=${TOKEN_AUDIENCE:-pleased-public-api}}" \
    >/dev/null
  aws_ lambda wait function-active-v2 --function-name "$AUTHORIZER_FN"
  local fn_arn="arn:aws:lambda:$REGION:$ACCOUNT:function:$AUTHORIZER_FN"
  aws_ apigateway create-authorizer --rest-api-id "$API_ID" \
    --name identity-authorizer \
    --type REQUEST \
    --identity-source method.request.header.Authorization \
    --authorizer-result-ttl-in-seconds 0 \
    --authorizer-uri "arn:aws:apigateway:$REGION:lambda:path/2015-03-31/functions/$fn_arn/invocations" \
    --query id --output text
}

# inbound
if [ "$AUTH_MODE" = "lambda" ]; then
  AUTHORIZER_ID=$(create_authorizer)
  log "authorizer $AUTHORIZER_ID -> $IDENTITY"
  aws_ apigateway put-method --rest-api-id "$API_ID" --resource-id "$PROXY_ID" \
    --http-method ANY \
    --authorization-type CUSTOM \
    --authorizer-id "$AUTHORIZER_ID" \
    --request-parameters "method.request.path.proxy=true" >/dev/null
  CONTEXT_HEADERS=',"integration.request.header.X-Workspace-Id":"context.authorizer.workspace_id","integration.request.header.X-Client-Application-Id":"context.authorizer.client_application_id","integration.request.header.X-Credential-Type":"context.authorizer.credential_type","integration.request.header.X-Scopes":"context.authorizer.scopes"'
else
  aws_ apigateway put-method --rest-api-id "$API_ID" --resource-id "$PROXY_ID" \
    --http-method ANY \
    --authorization-type NONE \
    --request-parameters "method.request.path.proxy=true" >/dev/null
  CONTEXT_HEADERS=''
fi

# Orchestrator integration
# X-Request-Id: the gateway's request id travels to the Orchestrator (scenario S15).
# X-Workspace-Id, X-Client-Application-Id, X-Credential-Type, X-Scopes: the authorizer's verdict (lambda mode only).
aws_ apigateway put-integration --rest-api-id "$API_ID" --resource-id "$PROXY_ID" \
  --http-method ANY \
  --type HTTP_PROXY \
  --integration-http-method ANY \
  --uri "$BACKEND/v1/{proxy}" \
  --request-parameters "{\"integration.request.path.proxy\":\"method.request.path.proxy\",\"integration.request.header.X-Request-Id\":\"context.requestId\"$CONTEXT_HEADERS}" \
  >/dev/null

# Token endpoint: the only pleased-identity path the gateway exposes (allowlist, not a proxy+).
# No authorizer: the token endpoint authenticates the client (client_id + client_secret) itself.
create_token_route() {
  local oauth_id token_id
  oauth_id=$(aws_ apigateway create-resource --rest-api-id "$API_ID" \
    --parent-id "$ROOT_ID" --path-part oauth2 --query id --output text)
  token_id=$(aws_ apigateway create-resource --rest-api-id "$API_ID" \
    --parent-id "$oauth_id" --path-part token --query id --output text)
  aws_ apigateway put-method --rest-api-id "$API_ID" --resource-id "$token_id" \
    --http-method POST --authorization-type NONE >/dev/null
  aws_ apigateway put-integration --rest-api-id "$API_ID" --resource-id "$token_id" \
    --http-method POST --type HTTP_PROXY --integration-http-method POST \
    --uri "$IDENTITY/oauth2/token" >/dev/null
  log "token route POST /oauth2/token -> $IDENTITY/oauth2/token"
}

if [ "$AUTH_MODE" = "lambda" ]; then
  create_token_route
fi

aws_ apigateway create-deployment --rest-api-id "$API_ID" --stage-name "$STAGE" >/dev/null

log "ready: http://localhost:4566/_aws/execute-api/$API_ID/$STAGE/v1/..."
