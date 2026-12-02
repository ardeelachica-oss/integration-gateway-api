# How the gateway forwards a request

A plain-language walk through one request, from the client to the Orchestrator and back. No AWS knowledge needed.

## The one-line version

The gateway takes everything the client wrote **after `/v1/`**, sticks it onto the Orchestrator's address, and passes
the request on, but only after the authorizer says the caller is allowed in.

## The example

A client (say, Zapier) wants ticket `123`, only if it is open:

```
GET http://localhost:4566/_aws/execute-api/pleased-poc/poc/v1/tickets/123?status=open
Authorization: Bearer plsk_...
```

The Orchestrator receives:

```
GET http://host.docker.internal:8081/v1/tickets/123?status=open
X-Workspace-Id: pleased-tech-team
X-Client-Application-Id: ...
X-Credential-Type: API_KEY
X-Scopes: ticket.read ticket.create
X-Request-Id: ...
```

## Step by step

### 1. Read the address the client called

The client's URL has four parts. Only the last two matter to the Orchestrator.

| Part | In the example | What it is |
|---|---|---|
| Gateway address | `http://localhost:4566/_aws/execute-api` | Where LocalStack listens. In real AWS this is a domain like `https://api.pleased.com`. |
| API id and stage | `/pleased-poc/poc` | Which API (`pleased-poc`) and which version of its settings (`poc`). Think "the gateway's own folder". |
| **Path** | **`/v1/tickets/123`** | What the client wants. |
| **Query string** | **`?status=open`** | Extra options for the request. |

### 2. Find the matching route ("resource")

The gateway has a short list of routes it knows (`gateway/init/10-create-gateway.sh` creates them):

| Route | Means |
|---|---|
| `/oauth2/token` | Exactly this path. Goes to pleased-identity, no key needed (this is where you *get* a token). |
| `/v1/{proxy+}` | **Anything** starting with `/v1/`. Goes to the Orchestrator, key needed. |

`/v1/tickets/123` starts with `/v1/`, so it matches `/v1/{proxy+}`.

### 3. Remember the rest of the path: `{proxy+}`

`{proxy+}` is a **placeholder**, a blank the gateway fills in. Picture the route as a form:

```
/v1/ ________________
     ↑ whatever the client wrote here is saved under the name "proxy"
```

- `{...}` means "fill in a value here" (like `{id}` in a Spring `@GetMapping("/{id}")`).
- `proxy` is just the name of the blank. Any name works; `proxy` is the convention.
- `+` means "take **everything** to the end, slashes included". Without the `+`, it would stop at the first `/`.

| Client calls | `proxy` is saved as |
|---|---|
| `/v1/tickets` | `tickets` |
| `/v1/tickets/123` | **`tickets/123`** |
| `/v1/tickets/123/comments` | `tickets/123/comments` |
| `/v1` (nothing after it) | no match → 404 from the gateway |

One route covers every Orchestrator endpoint, today's and future ones, so adding `/v1/contacts` to the Orchestrator needs
**no gateway change**.

### 4. Check the caller (the authorizer)

Before forwarding anything, the gateway asks the Lambda authorizer "who is this, and may they come in?"

| Situation | Result | Orchestrator called? |
|---|---|---|
| No `Authorization` header | `401` | No |
| Unknown, revoked, expired or tampered credential | `401` | No |
| Valid credential, but it has no scopes | `403` | No |
| Valid credential, but no scope opens this method + path (e.g. `ticket.read` → `POST /v1/tickets`) | `403` | No |
| Valid credential with the right scope | allowed; the authorizer returns workspace, client app, scopes | Yes |

### 5. Build the Orchestrator's address

The route has a **target address** with the same blank in it:

```
http://host.docker.internal:8081/v1/{proxy}
```

The gateway fills the blank with what it saved in step 3:

```
http://host.docker.internal:8081/v1/{proxy}
                                     ↓ proxy = "tickets/123"
http://host.docker.internal:8081/v1/tickets/123
```

In `10-create-gateway.sh` this is the line that links the two blanks:

```
"integration.request.path.proxy": "method.request.path.proxy"
 └─ the {proxy} in the target address   └─ the {proxy+} captured from the client's URL
```

- `host.docker.internal:8081` is "the laptop, port 8081" as seen from inside Docker, i.e. the Orchestrator.
- Change `ORCHESTRATOR_URL` and the same request goes to another backend (e.g. the echo stub on `:8089`).

### 6. Copy the rest of the request over

The route type is `HTTP_PROXY`: "pass the request through as it is". So the gateway keeps:

| Kept as is | Example |
|---|---|
| Method | `GET` |
| Query string | `?status=open` |
| Body | the JSON of a `POST` |
| Client's headers | `Content-Type`, `Authorization`, ... |

And it **adds or overwrites** these headers from the authorizer's answer:

| Header | Comes from | Example |
|---|---|---|
| `X-Workspace-Id` | the credential's workspace | `pleased-tech-team` |
| `X-Client-Application-Id` | the credential's client application | `3f2a...` |
| `X-Credential-Type` | API key or OAuth token | `API_KEY` / `OAUTH_ACCESS_TOKEN` |
| `X-Scopes` | what the credential may do | `ticket.read ticket.create` |
| `X-Request-Id` | the gateway's id for this call | for tracing in logs |

If the client sends its own `X-Workspace-Id`, the gateway's value replaces it. The client can't pick another tenant
(checked by "spoofed X-Workspace-Id ignored" in pleased-orchestrator's `scripts/smoke.sh`).

### 7. Send the answer back

Whatever the Orchestrator returns (status, headers, body) goes back to the client unchanged.

## The whole journey

```mermaid
sequenceDiagram
    participant C as Client (Zapier)
    participant G as Gateway (LocalStack :4566)
    participant A as Authorizer (Lambda)
    participant I as pleased-identity (:9000)
    participant O as Orchestrator (:8081)

    C->>G: GET .../poc/v1/tickets/123?status=open<br/>Authorization: Bearer plsk_...
    Note over G: route /v1/{proxy+} matches<br/>proxy = "tickets/123"
    G->>A: who is this?
    A->>I: validate the key (JWTs are checked locally)
    I-->>A: active, workspace, scopes
    A-->>G: Allow + workspace, client app, scopes
    Note over G: target = :8081/v1/{proxy}<br/>→ :8081/v1/tickets/123
    G->>O: GET /v1/tickets/123?status=open<br/>+ X-Workspace-Id, X-Scopes, ...
    O-->>G: 200 ticket JSON
    G-->>C: 200 ticket JSON
```

## Who checks what

| Question | Answered by | Fails with |
|---|---|---|
| Is the credential real and active? | Gateway (authorizer) | 401 |
| Does the credential carry any rights at all? | Gateway (authorizer) | 403 |
| Does it have the right scope for *this* action? | Gateway (authorizer policy), re-checked by the Orchestrator | 403 |
| Does the ticket belong to the caller's workspace? | Orchestrator | 404 |
| Is the request body valid? | Orchestrator | 400 |

## Good to know

- **Changes need a deployment.** Editing a route (in the LocalStack Web App or with the CLI) does nothing until a new
  deployment is made to the `poc` stage.
- **Restarts reset the gateway.** LocalStack rebuilds everything from `10-create-gateway.sh` on start; UI edits are lost.
- **The Orchestrator trusts the `X-*` headers.** That is only safe if nothing but the gateway can reach it (in AWS: a
  private service behind a VPC Link).
