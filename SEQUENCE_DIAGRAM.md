# MCP POC — End-to-End Sequence Diagram

This diagram shows the verified flow: audience-bound user token → MCP Server → server-credential token → APIM → Backend.

```mermaid
sequenceDiagram
    autonumber
    actor User as User<br/>(Pratip Bagchi)
    participant Client as MCP Client<br/>(test-client.ps1)
    participant Entra as Microsoft Entra ID<br/>(tenant af578b08…)
    participant MCP as MCP Server<br/>(local: localhost:5080)
    participant APIM as APIM<br/>(apimmcppoc4352)
    participant Backend as Backend<br/>(backend-mcp-poc:8080)

    rect rgb(235,245,255)
    Note over Client,Entra: Phase A — User obtains audience-bound token (SD-1)
    Client->>Entra: POST /devicecode<br/>client_id=mcp-client-poc<br/>scope=api://e511c3e0…/access_mcp
    Entra-->>Client: device_code + verification_uri + user_code
    Client-->>User: "Open https://microsoft.com/devicelogin and enter AN3H4ZQVD"
    User->>Entra: Sign in + consent
    Client->>Entra: POST /token (poll, grant=device_code)
    Entra-->>Client: access_token<br/>aud=e511c3e0… (MCP Server)<br/>scp=access_mcp<br/>oid=3c6c400f…<br/>azp=mcp-client-poc
    end

    rect rgb(240,255,240)
    Note over Client,MCP: Phase B — Invoke MCP tool
    Client->>MCP: POST /mcp/tools/hello<br/>Authorization: Bearer <user-token><br/>x-correlation-id: <guid>
    MCP->>MCP: validate-jwt<br/>iss=login.microsoftonline.com/{tenant}/v2.0<br/>aud ∈ {serverAppId, api://serverAppId}<br/>sig via OIDC JWKS
    MCP->>MCP: Extract claims<br/>oid=3c6c400f…<br/>generate correlationId
    end

    rect rgb(255,250,235)
    Note over MCP,Entra: Phase C — Acquire server-credential token (SD-2: no passthrough)
    MCP->>Entra: POST /token<br/>grant_type=client_credentials<br/>client_id=mcp-server-poc<br/>scope=api://e511c3e0…/.default
    Entra-->>MCP: access_token<br/>aud=api://e511c3e0…<br/>azp=mcp-server-poc<br/>(no user claims)
    end

    rect rgb(255,240,245)
    Note over MCP,APIM: Phase D — Call APIM with server token + user-context headers (SD-3)
    MCP->>APIM: GET /api/hello<br/>Authorization: Bearer <server-token><br/>x-user-sub: <oid><br/>x-correlation-id: <guid><br/>x-request-id: <guid>
    APIM->>APIM: validate-jwt<br/>aud ∈ {serverAppId, api://serverAppId}<br/>required-claim azp=serverAppId
    APIM->>APIM: set-header x-backend-user-sub ← x-user-sub<br/>set-header x-request-id ← x-correlation-id<br/>delete Authorization
    end

    rect rgb(245,235,255)
    Note over APIM,Backend: Phase E — Backend serves Hello World
    APIM->>Backend: GET /hello<br/>x-backend-user-sub: 3c6c400f…<br/>x-request-id: <guid><br/>(no Authorization header)
    Backend->>Backend: Read headers, build response
    Backend-->>APIM: 200 OK<br/>{message:"Hello World", userSub:"3c6c400f…",<br/>requestId, servedBy:"backend-container", timestamp}
    APIM-->>MCP: 200 OK + body
    MCP-->>Client: 200 OK + body
    Client-->>User: Display response
    end
```

## Spec Alignment

| Requirement | Where enforced |
|---|---|
| **SD-1** — Audience binding | Entra issues user token with `aud=serverAppId`; MCP Server `validate-jwt` rejects mismatched audience |
| **SD-2** — No token passthrough | MCP Server discards inbound `Authorization`; acquires its own token via client_credentials; APIM strips `Authorization` before backend |
| **SD-3** — User context propagation | `x-user-sub` (oid) + `x-correlation-id` headers; APIM maps to `x-backend-user-sub` / `x-request-id` |

## Verified Identifiers

- Tenant: `af578b08-1cd5-49e8-bf7d-100309147a60`
- MCP Server app: `e511c3e0-c88c-4307-ac0c-27c67049b9ba` (App ID URI `api://e511c3e0…`)
- MCP Client app: `8f2f87f2-189f-4bc4-8410-dae861cc6ce6`
- Scope: `access_mcp`
- APIM gateway: `https://apimmcppoc4352.azure-api.net`
- MCP Server: `http://localhost:5080` (run locally via `start-mcp-local.ps1`)
- Backend: `http://backend-mcp-poc.eastus.azurecontainer.io:8080`
