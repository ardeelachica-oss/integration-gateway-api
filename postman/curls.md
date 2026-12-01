# Scenario curls

Same requests as `pleased-public-api-poc.postman_collection.json`. Run in order, in one shell.
Copy the values from each response into the variables (the Postman collection does this for you).

```bash
export GATEWAY_URL=http://localhost:4566/_aws/execute-api/pleased-poc/poc
export IDENTITY_URL=http://localhost:9000
export INTERNAL_KEY=poc-internal-key-change-me
export WORKSPACE_ID=pleased-tech-team
```

## 0. Setup: create credentials (internal Identity API, not public)

Direct to pleased-identity :9000 with X-Internal-Key. Run once per session; saves ids and secrets to the environment.

### Register client application (workspace A)

```bash
curl -s -X POST "$IDENTITY_URL/api/v1/i/client-applications" \
  -H "X-Internal-Key: $INTERNAL_KEY" \
  -H "Content-Type: application/json" \
  -d '{"workspaceId":"'"$WORKSPACE_ID"'","name":"postman-zapier"}'
```

### Register client application (other workspace)

```bash
curl -s -X POST "$IDENTITY_URL/api/v1/i/client-applications" \
  -H "X-Internal-Key: $INTERNAL_KEY" \
  -H "Content-Type: application/json" \
  -d '{"workspaceId":"other-tenant","name":"postman-other"}'
```

### Issue API key (read + create)

```bash
curl -s -X POST "$IDENTITY_URL/api/v1/i/client-applications/$APP_ID/credentials" \
  -H "X-Internal-Key: $INTERNAL_KEY" \
  -H "Content-Type: application/json" \
  -d '{"type":"API_KEY","scopes":["ticket.read","ticket.create"]}'
```

### Issue API key (read only)

```bash
curl -s -X POST "$IDENTITY_URL/api/v1/i/client-applications/$APP_ID/credentials" \
  -H "X-Internal-Key: $INTERNAL_KEY" \
  -H "Content-Type: application/json" \
  -d '{"type":"API_KEY","scopes":["ticket.read"]}'
```

### Issue API key (no scopes)

```bash
curl -s -X POST "$IDENTITY_URL/api/v1/i/client-applications/$APP_ID/credentials" \
  -H "X-Internal-Key: $INTERNAL_KEY" \
  -H "Content-Type: application/json" \
  -d '{"type":"API_KEY","scopes":[]}'
```

### Issue API key (other workspace)

```bash
curl -s -X POST "$IDENTITY_URL/api/v1/i/client-applications/$OTHER_APP_ID/credentials" \
  -H "X-Internal-Key: $INTERNAL_KEY" \
  -H "Content-Type: application/json" \
  -d '{"type":"API_KEY","scopes":["ticket.read"]}'
```

### Issue OAuth client (client id + secret)

```bash
curl -s -X POST "$IDENTITY_URL/api/v1/i/client-applications/$APP_ID/credentials" \
  -H "X-Internal-Key: $INTERNAL_KEY" \
  -H "Content-Type: application/json" \
  -d '{"type":"OAUTH_CLIENT_SECRET","scopes":["ticket.read","ticket.create"]}'
```

## 1. OAuth token (public)

POST /oauth2/token through the gateway. No authorizer on this route.

### Get token (read + create)

```bash
curl -s -X POST "$GATEWAY_URL/oauth2/token" \
  -u "$CLIENT_ID:$CLIENT_SECRET" \
  --data-urlencode "grant_type=client_credentials" \
  --data-urlencode "scope=ticket.read ticket.create"
```

### Get token (read only)

```bash
curl -s -X POST "$GATEWAY_URL/oauth2/token" \
  -u "$CLIENT_ID:$CLIENT_SECRET" \
  --data-urlencode "grant_type=client_credentials" \
  --data-urlencode "scope=ticket.read"
```

### Wrong client secret -> 401

```bash
curl -s -X POST "$GATEWAY_URL/oauth2/token" \
  -u "$CLIENT_ID:wrong" \
  --data-urlencode "grant_type=client_credentials"
```

### Scope not granted -> 400 invalid_scope

```bash
curl -s -X POST "$GATEWAY_URL/oauth2/token" \
  -u "$CLIENT_ID:$CLIENT_SECRET" \
  --data-urlencode "grant_type=client_credentials" \
  --data-urlencode "scope=admin"
```

## 2. Tickets with API key (public)

Happy path and Orchestrator-side checks.

### Create ticket -> 201

```bash
curl -s -X POST "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"subject":"Printer on fire","description":"Third floor, since this morning"}'
```

### List tickets -> 200

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $API_KEY"
```

### Get ticket -> 200

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets/$TICKET_ID?status=open" \
  -H "Authorization: Bearer $API_KEY"
```

### Missing subject -> 400

```bash
curl -s -X POST "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{}'
```

### Read-only key creates -> 403

```bash
curl -s -X POST "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $READ_ONLY_KEY" \
  -H "Content-Type: application/json" \
  -d '{"subject":"Printer on fire","description":"Third floor, since this morning"}'
```

### Other workspace reads my ticket -> 404

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets/$TICKET_ID" \
  -H "Authorization: Bearer $OTHER_TENANT_KEY"
```

## 3. Tickets with OAuth token (public)

Same API, JWT instead of API key. Run folder 1 first; tokens expire after 5 minutes.

### Create ticket -> 201

```bash
curl -s -X POST "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $ACCESS_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"subject":"Printer on fire","description":"Third floor, since this morning"}'
```

### Get API-key ticket with token -> 200

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets/$TICKET_ID" \
  -H "Authorization: Bearer $ACCESS_TOKEN"
```

### Read-only token creates -> 403

```bash
curl -s -X POST "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $READ_ONLY_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"subject":"Printer on fire","description":"Third floor, since this morning"}'
```

## 4. Rejected at the gateway (public)

The Orchestrator is never called for these.

### No Authorization header -> 401

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets"
```

### Not a Bearer credential -> 401

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Basic abc"
```

### Unknown API key -> 401

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer plsk_00000000000000000000000000000000_nope"
```

### Tampered API key -> 401

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $API_KEYx"
```

### Tampered token -> 401

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $ACCESS_TOKENx"
```

### Key with no scopes -> 403

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $NO_SCOPE_KEY"
```

### Spoofed X-Workspace-Id is ignored

```bash
curl -s -X POST "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -H "X-Workspace-Id: other-tenant" \
  -H "X-Scopes: admin" \
  -d '{"subject":"Printer on fire","description":"Third floor, since this morning"}'
```

## 5. Revoke (internal) then retry (public)

Revocation is immediate for API keys. Run last.

### Revoke API key -> 204

```bash
curl -s -X DELETE "$IDENTITY_URL/api/v1/i/credentials/$API_KEY_ID" \
  -H "X-Internal-Key: $INTERNAL_KEY"
```

### Revoked key -> 401

```bash
curl -s -X GET "$GATEWAY_URL/v1/tickets" \
  -H "Authorization: Bearer $API_KEY"
```
