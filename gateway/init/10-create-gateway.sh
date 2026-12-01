#!/bin/bash
# LocalStack "ready" init hook: builds the PoC REST API.
#
#   ANY /v1/{proxy+}  ->  HTTP_PROXY  ->  ${ORCHESTRATOR_URL}/v1/{proxy}
#
# M1 has no authorizer yet (authorization NONE); M2 adds the Lambda REQUEST authorizer.
set -euo pipefail

API_ID="pleased-poc"          # fixed id via the _custom_id_ tag, so URLs survive restarts
API_NAME="pleased-public-api-poc"
STAGE="poc"
BACKEND="${ORCHESTRATOR_URL:-http://echo-stub:8089}"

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


# inbound
aws_ apigateway put-method --rest-api-id "$API_ID" --resource-id "$PROXY_ID" \
  --http-method ANY \
  --authorization-type NONE \
  --request-parameters "method.request.path.proxy=true" >/dev/null

# Orchestrator integration
# X-Request-Id: the gateway's request id travels to the Orchestrator (scenario S15).
aws_ apigateway put-integration --rest-api-id "$API_ID" --resource-id "$PROXY_ID" \
  --http-method ANY \
  --type HTTP_PROXY \
  --integration-http-method ANY \
  --uri "$BACKEND/v1/{proxy}" \
  --request-parameters '{"integration.request.path.proxy":"method.request.path.proxy","integration.request.header.X-Request-Id":"context.requestId"}' \
  >/dev/null

aws_ apigateway create-deployment --rest-api-id "$API_ID" --stage-name "$STAGE" >/dev/null

log "ready: http://localhost:4566/_aws/execute-api/$API_ID/$STAGE/v1/..."
