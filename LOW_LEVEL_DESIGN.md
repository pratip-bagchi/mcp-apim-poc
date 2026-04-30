# Low-Level Design Document: MCP Client → MCP Server → APIM POC

**Version:** 1.1 (as-built)  
**Date:** 2026-04-30  
**Based on Spec:** v0.2 (as-built)  
**Status:** ✅ Implemented — see [README.md](README.md) and [SEQUENCE_DIAGRAM.md](SEQUENCE_DIAGRAM.md) for the verified flow

---

## 0. As-Built Update (April 2026)

This document describes the **design intent**. The POC has been implemented; what was actually built:

- **MCP Server runs locally** (`dotnet run` on `http://localhost:5080/mcp`) using the official [`ModelContextProtocol.AspNetCore`](https://www.nuget.org/packages/ModelContextProtocol.AspNetCore) SDK on .NET 10. The ACI deployment of the MCP Server was retired in favor of the local-development workflow described in [README.md → Local Development](README.md#local-development).
- **Backend runs in Azure** as `backend-container` (ACI) at `backend-mcp-poc.eastus.azurecontainer.io:8080`, behind APIM `apimmcppoc4352.azure-api.net`. Resource group is `el-apim-poc` (not `rg-mcp-poc` as proposed below).
- **MCP wire protocol** is JSON-RPC 2.0 over Streamable HTTP at `POST /mcp`, with the SDK handling `initialize` / `tools/list` / `tools/call` automatically. The illustrative "GET /resource" pseudocode below predates the JSON-RPC choice but the security pattern is identical.
- **Client auth is device-code** (`test-client.ps1` and `get-token.ps1`), not Authorization Code + PKCE. Both flows produce a user-delegated token with the same `aud`/`scp` shape.
- **MCP Server credential** is a confidential-client secret accessed at runtime via `IConfidentialClientApplication.AcquireTokenForClient("api://<serverAppId>/.default")`. For local dev, the secret is provisioned with `az ad app credential reset --append --display-name "local-dev"` and read from `$env:MCP_LOCAL_SECRET`.
- All **JWT validation, header rewriting, and `Authorization` stripping** described below is implemented exactly as designed in [`McpServer/Program.cs`](McpServer/Program.cs), [`McpServer/Tools/HelloTool.cs`](McpServer/Tools/HelloTool.cs), and [`apim-policy.xml`](apim-policy.xml).

Where the document below mentions resource group `rg-mcp-poc`, App Service hosting, or a deployed MCP Server, treat that as **historical design intent** — the README is the source of truth for the running system.

---

## 1. Executive Summary

This document defines the detailed architecture, component interactions, and implementation patterns for the **MCP Client → MCP Server → APIM "Hello World" POC**. The design emphasizes secure token handling, explicit resource-bound authorization, and safe downstream API invocation patterns aligned with MCP 2025 security requirements.

**Key Design Principle:** The MCP server receives a token scoped to itself, validates it to extract user identity, then calls APIM using its own server credentials while passing minimal, explicit user context via headers—avoiding unsafe token passthrough.

---

## 2. System Architecture

### 2.1 Component Overview

The system consists of five primary components:

| Component | Role | Authentication Type | Token Audience |
|-----------|------|---------------------|-----------------|
| **MCP Client** | Initiates MCP requests; performs OAuth flow | Bearer Token (OAuth) | MCP Server |
| **MCP Server** | Protected resource; validates user token; calls APIM | Bearer Token (OAuth) + App Credentials | MCP Server (incoming), APIM (outgoing) |
| **Microsoft Entra ID** | Authorization server; issues tokens | OAuth 2.0 / OpenID Connect | Issues for MCP Server resource |
| **Azure API Management (APIM)** | API gateway; validates inbound tokens; forwards headers | Bearer Token (JWT) + Policies | MCP Server (inbound), Backend (outbound) |
| **Hello World Backend** | Simple HTTP endpoint returning user context | None (called by APIM only) | N/A |

### 2.2 High-Level Architecture Diagram

```mermaid
graph TB
    subgraph "Client Layer"
        MC["MCP Client<br/>(Initiator)"]
    end
    
    subgraph "Authorization Layer"
        AAD["Microsoft Entra ID<br/>(OAuth Server)"]
    end
    
    subgraph "API Layer"
        MS["MCP Server<br/>(Protected Resource)"]
    end
    
    subgraph "Gateway Layer"
        APIM["Azure API Management<br/>(API Gateway)"]
    end
    
    subgraph "Backend Layer"
        BE["Hello World Backend<br/>(HTTP Endpoint)"]
    end
    
    MC -->|1. OAuth Token Request<br/>for MCP Server| AAD
    AAD -->|2. Bearer Token<br/>audience: MCP Server| MC
    MC -->|3. MCP Call + Bearer Token| MS
    MS -->|4. Validate Token| AAD
    AAD -->|5. Token Valid / User Claims| MS
    MS -->|6. Call APIM + Server Token<br/>+ User Headers| APIM
    APIM -->|7. Validate Server Token<br/>& Forward Headers| BE
    BE -->|8. Response + User Context| APIM
    APIM -->|9. Gateway Response| MS
    MS -->|10. MCP Response| MC
    
    style MC fill:#e1f5ff
    style AAD fill:#fff3e0
    style MS fill:#f3e5f5
    style APIM fill:#e8f5e9
    style BE fill:#fce4ec
```

### 2.3 Network & Trust Boundaries

```mermaid
graph LR
    subgraph "Untrusted / User-Controlled"
        MC["MCP Client"]
    end
    
    subgraph "Azure Tenant / Trusted"
        subgraph "Public Endpoints"
            MS["MCP Server"]
        end
        
        subgraph "Restricted / Service Endpoints"
            APIM["APIM Gateway"]
            AAD["Entra ID"]
        end
        
        subgraph "Backend / Private"
            BE["Backend API"]
        end
    end
    
    MC -->|OAuth + Token| AAD
    MC -->|Authenticated MCP Call| MS
    MS -->|Service-to-Service| APIM
    APIM -->|Internal Call| BE
    
    style MC fill:#ffcdd2
    style AAD fill:#fff9c4
    style MS fill:#c8e6c9
    style APIM fill:#b3e5fc
    style BE fill:#f0f4c3
```

---

## 3. Detailed Component Design

### 3.1 MCP Client

**Responsibilities:**
- Initiate MCP protocol handshake
- Perform OAuth authorization code flow when challenged with 401
- Store and refresh access tokens locally
- Send authenticated MCP requests with bearer token in `Authorization` header
- Handle 401/authentication errors gracefully

**Security Considerations:**
- Must request token with correct resource/audience (MCP Server)
- Must not reuse token for other APIs
- Must validate HTTPS certificate of MCP server
- Should implement token refresh logic before expiry

**Pseudo-implementation:**
```
1. Call MCP Server GET /resource without auth
2. Receive 401 + Protected-Resource-Metadata header
3. Parse authorization server URL from metadata
4. Initiate OAuth flow with code exchange grant
5. Obtain token scoped to MCP Server resource
6. Retry request with: Authorization: Bearer <token>
7. If 401 repeats, fail with auth error
```

---

### 3.2 MCP Server

**Responsibilities:**
- Expose MCP-compliant HTTP endpoint(s)
- Return Protected Resource Metadata on 401 (MCP spec requirement)
- Validate incoming bearer tokens from clients
- Extract and cache user claims (sub, oid, groups, etc.)
- Check authorization policies for request (e.g., allowed operations)
- Invoke APIM using server credentials
- Pass user context via explicit headers (not token passthrough)
- Handle token validation errors gracefully

**Security Considerations:**
- Must validate JWT signature and expiry
- Must verify audience claim matches this MCP Server
- Must not forward incoming bearer token downstream
- Should log authentication/authorization decisions
- Should implement rate limiting
- Should cache Entra ID public keys for offline JWT validation

**Token Validation Flow:**
```
1. Extract Authorization header → Bearer token
2. Decode JWT header (without verification initially)
3. Fetch Entra ID public keys (cached with TTL)
4. Validate JWT signature using correct public key
5. Verify required claims:
   - exp (not expired)
   - aud (audience = this MCP Server)
   - iss (issuer = expected Entra ID instance)
6. Extract user identity claim (sub or oid)
7. Check authorization policies
8. If all valid: proceed; else: return 403 or 401
```

**Downstream Call to APIM:**
```
GET /hello

Headers:
  Authorization: Bearer <MCP-Server-Token-For-APIM>
  x-user-sub: <extracted-user-sub>
  x-correlation-id: <uuid>
  x-forwarded-by: mcp-server-v1

Body: (empty for GET)
```

**Entra ID App Registration (MCP Server):**
- App ID: (created in Entra ID)
- Client Secret: (stored securely)
- Resource/Audience: (self-reference for incoming tokens)
- Permissions to APIM: Downstream API access scope (for calling APIM)

---

### 3.3 Microsoft Entra ID

**Roles:**
- Authorization server for MCP Client tokens (incoming to MCP Server)
- Authorization server for MCP Server tokens (incoming to APIM) — optional, can use managed identity instead
- Token issuer; performs JWT signing

**Token Issuance for MCP Client:**
- **Flow:** Authorization Code with PKCE (recommended for public clients)
- **Audience:** MCP Server resource identifier
- **Claims:** sub, oid, name, groups (configurable)
- **TTL:** Typically 1 hour for access tokens; 24h for refresh tokens

**Token Issuance for MCP Server → APIM:**
- **Flow:** Client Credentials (app-to-app) OR Managed Identity
- **Audience:** APIM resource identifier
- **Claims:** oid, appid, roles (if assigned)
- **TTL:** Typically 1 hour

**Required Configuration:**
- MCP Client app registration (public client, redirect URI, scopes)
- MCP Server app registration (confidential client, API permissions)
- APIM app registration or managed identity
- API scope definitions for authorization

---

### 3.4 Azure API Management (APIM)

**Responsibilities:**
- Expose GET /hello endpoint
- Validate bearer token from MCP Server
- Apply policies (header forwarding, JWT validation, etc.)
- Route to backend endpoint
- Aggregate responses
- Handle errors and return appropriate status codes

**Inbound Policy (APIM Gateway → Backend):**
- Validate JWT from MCP Server
- Extract and forward user context headers:
  - `x-user-sub` → `x-backend-user-sub`
  - `x-correlation-id` (passthrough)
- Optional: Inject APIM request ID for traceability

**Example APIM Policy:**
```xml
<inbound>
  <!-- Validate JWT from MCP Server -->
  <validate-jwt header-name="Authorization" failed-validation-error-message="Unauthorized">
    <openid-config url="https://login.microsoftonline.com/{tenant-id}/v2.0/.well-known/openid-configuration" />
    <audiences>
      <audience>{apim-resource-id}</audience>
    </audiences>
    <issuers>
      <issuer>{entra-id-endpoint}</issuer>
    </issuers>
  </validate-jwt>
  
  <!-- Forward user context to backend -->
  <set-header name="x-backend-user-sub" exists-action="override">
    <value>@(context.Request.Headers.GetValueOrDefault("x-user-sub", "unknown"))</value>
  </set-header>
  <set-header name="x-request-id" exists-action="override">
    <value>@(context.RequestId)</value>
  </set-header>
</inbound>

<backend>
  <forward-request />
</backend>

<outbound>
  <!-- Response passes through -->
</outbound>
```

**Authentication to Backend:**
- For this POC, backend is internal and may not require authentication
- In future, could use managed identity for APIM → Backend call

---

### 3.5 Hello World Backend

**Responsibilities:**
- Accept HTTP GET /hello requests
- Read user context headers from request
- Return JSON response with greeting + user info

**Response Schema:**
```json
{
  "message": "Hello World",
  "userSub": "<x-backend-user-sub value>",
  "requestId": "<x-request-id value>",
  "servedBy": "apim-poc",
  "timestamp": "2026-04-29T10:30:00Z"
}
```

**Error Handling:**
- If required headers missing: return 200 with placeholder values
- If backend error: return 500 + error details

**Implementation (Example: Python/Flask):**
```python
@app.route('/hello', methods=['GET'])
def hello():
    user_sub = request.headers.get('x-backend-user-sub', 'anonymous')
    request_id = request.headers.get('x-request-id', 'unknown')
    
    return jsonify({
        'message': 'Hello World',
        'userSub': user_sub,
        'requestId': request_id,
        'servedBy': 'apim-poc',
        'timestamp': datetime.utcnow().isoformat() + 'Z'
    }), 200
```

---

## 4. Security Analysis

### 4.1 Token Handling — Why NOT Raw Passthrough?

| Aspect | Raw Token Passthrough | Recommended Pattern |
|--------|----------------------|---------------------|
| **Token Audience** | Token for MCP Server used at APIM — audience mismatch | New token issued for APIM or explicit headers |
| **Token Scope** | MCP client's user token exposed to APIM | MCP server's app credential used; user context in headers |
| **Risk** | Confused deputy / token misuse | Explicit boundaries; scope leak prevented |
| **MCP Alignment** | Violates resource-bound token model | Aligns with MCP 2025 security model |

### 4.2 Threat Model & Mitigations

| Threat | Impact | Mitigation |
|--------|--------|-----------|
| **Token Leakage** | Attacker reuses token at wrong audience | Use resource indicators; validate audience |
| **Man-in-the-Middle** | Token/credentials intercepted | HTTPS enforced; certificate pinning optional |
| **Unauthorized Access to APIM** | Attacker calls APIM without MCP validation | APIM validates MCP server token; rate limits |
| **Privilege Escalation** | MCP server reads claims from wrong token | Validate issuer, signature, expiry before use |
| **Token Refresh Failure** | MCP client cannot get new token | Implement backoff; cache tokens with margins |
| **Backend Data Exposure** | Backend returns sensitive user data | Backend checks authorization; APIM filters headers |

### 4.3 JWT Validation Checklist

**On MCP Server (validating client token):**
- [ ] Signature valid (JWKS fetch + verify)
- [ ] Expiry not passed
- [ ] Issuer matches expected Entra ID
- [ ] Audience includes this MCP Server resource ID
- [ ] Token not revoked (optional: check revocation list)

**On APIM (validating MCP Server token):**
- [ ] Signature valid
- [ ] Expiry not passed
- [ ] Issuer matches expected Entra ID
- [ ] Audience includes this APIM resource ID
- [ ] Claims (oid, appid) match expected MCP Server app

---

## 5. Request/Response Flow Diagrams

### 5.1 Complete Authorization & Call Flow

```mermaid
sequenceDiagram
    participant Client as MCP Client
    participant EntraID as Entra ID<br/>(OAuth Server)
    participant MCPServer as MCP Server<br/>(Protected Resource)
    participant APIM as Azure APIM<br/>(Gateway)
    participant Backend as Backend API<br/>/hello

    rect rgb(200, 150, 255)
    Note over Client,EntraID: Phase 1: MCP Client Authorization
    end
    
    Client->>MCPServer: GET /resource (no auth)
    MCPServer-->>Client: 401 Unauthorized<br/>+ Protected-Resource-Metadata
    
    rect rgb(200, 150, 255)
    Note over Client,EntraID: Phase 2: OAuth Authorization Code Flow
    end
    
    Client->>EntraID: Authorization Request<br/>(client_id, scope, redirect_uri)
    EntraID-->>Client: Redirect to login form
    Client->>EntraID: User credentials
    EntraID-->>Client: Authorization Code
    
    Client->>EntraID: Token Request<br/>(code, client_id, client_secret)
    EntraID-->>Client: Access Token + Refresh Token<br/>(aud: mcp-server)
    
    rect rgb(200, 150, 255)
    Note over Client,MCPServer: Phase 3: Authenticated MCP Call
    end
    
    Client->>MCPServer: GET /resource<br/>+ Bearer Token (for MCP Server)
    
    MCPServer->>MCPServer: Validate JWT:<br/>- Signature<br/>- Expiry<br/>- Audience (must be MCP Server)<br/>- Extract user sub
    
    MCPServer->>EntraID: Obtain app token for APIM<br/>(client_credentials flow)
    EntraID-->>MCPServer: App Token<br/>(aud: apim)
    
    rect rgb(150, 200, 150)
    Note over MCPServer,Backend: Phase 4: Downstream Call via APIM
    end
    
    MCPServer->>APIM: GET /hello<br/>+ Bearer Token (app token for APIM)<br/>+ x-user-sub header<br/>+ x-correlation-id
    
    APIM->>APIM: Validate JWT:<br/>- Signature<br/>- Expiry<br/>- Audience (must be APIM)<br/>- Verify app identity (MCP Server)
    
    APIM->>Backend: GET /hello<br/>+ x-backend-user-sub<br/>+ x-request-id
    
    Backend-->>APIM: 200 OK<br/>{ message, userSub, ... }
    
    APIM-->>MCPServer: 200 OK<br/>Response JSON
    
    MCPServer-->>Client: 200 OK<br/>MCP Response (encapsulated)
```

### 5.2 Error Path: Invalid Token

```mermaid
sequenceDiagram
    participant Client as MCP Client
    participant MCPServer as MCP Server
    participant EntraID as Entra ID

    Client->>MCPServer: GET /resource<br/>+ Expired Token

    MCPServer->>MCPServer: Validate JWT:<br/>- ✗ Expiry exceeded

    MCPServer-->>Client: 401 Unauthorized<br/>{ error: "token_expired", ... }

    Client->>EntraID: Refresh Token Request<br/>(refresh_token, client_id)
    
    EntraID-->>Client: New Access Token
    
    Client->>MCPServer: Retry: GET /resource<br/>+ New Bearer Token

    MCPServer->>MCPServer: Validate JWT:<br/>- ✓ All checks pass

    MCPServer-->>Client: 200 OK (proceeds normally)
```

### 5.3 Authorization Policy Check

```mermaid
sequenceDiagram
    participant Client as User / MCP Client
    participant MCPServer as MCP Server
    
    Note over MCPServer: Authorization Policy Check

    MCPServer->>MCPServer: Extract user claims from token:<br/>- sub: user@example.com<br/>- groups: ["group-123"]<br/>- roles: []

    MCPServer->>MCPServer: Evaluate policy for GET /hello:<br/>- Required role: any authenticated user<br/>- Required group: (none)<br/>- Result: ✓ ALLOW

    MCPServer-->>Client: 200 OK (proceeds to APIM call)

    Note over MCPServer: Alternative: User denied

    MCPServer->>MCPServer: Evaluate policy for DELETE /hello:<br/>- Required role: admin<br/>- User roles: []<br/>- Result: ✗ DENY

    MCPServer-->>Client: 403 Forbidden<br/>{ error: "insufficient_permissions", ... }
```

---

## 6. Data Structures & Schemas

### 6.1 JWT Claims (MCP Client Token)

```json
{
  "aud": "api://mcp-server-appid",
  "iss": "https://login.microsoftonline.com/{tenant-id}/v2.0",
  "iat": 1672502400,
  "exp": 1672506000,
  "sub": "user@example.com",
  "oid": "00000000-0000-0000-0000-000000000001",
  "name": "John Doe",
  "email": "john.doe@example.com",
  "groups": [
    "00000000-0000-0000-0000-000000000010",
    "00000000-0000-0000-0000-000000000020"
  ]
}
```

### 6.2 JWT Claims (MCP Server → APIM Token)

```json
{
  "aud": "https://apim.azure-api.net",
  "iss": "https://login.microsoftonline.com/{tenant-id}/v2.0",
  "iat": 1672502400,
  "exp": 1672506000,
  "oid": "00000000-0000-0000-0000-000000000002",
  "appid": "mcp-server-app-id",
  "app_displayname": "MCP Server POC",
  "scp": "api://apim/Hello.Read"
}
```

### 6.3 MCP Request (with auth)

```http
POST /resource HTTP/1.1
Host: mcp-server.example.com
Authorization: Bearer eyJhbGciOiJSUzI1NiIsImtpZCI6IjEifQ...
Content-Type: application/json

{
  "jsonrpc": "2.0",
  "id": "123",
  "method": "tools/call",
  "params": {
    "name": "get_hello"
  }
}
```

### 6.4 Downstream APIM Call (from MCP Server)

```http
GET /hello HTTP/1.1
Host: api.example.com
Authorization: Bearer eyJhbGciOiJSUzI1NiIsImtpZCI6IjIifQ...
x-user-sub: user@example.com
x-correlation-id: a1b2c3d4-e5f6-7890-abcd-ef1234567890
x-forwarded-by: mcp-server-v1
Accept: application/json
```

### 6.5 APIM Response

```json
{
  "message": "Hello World",
  "userSub": "user@example.com",
  "requestId": "api-req-12345",
  "servedBy": "apim-poc",
  "timestamp": "2026-04-29T10:30:00Z"
}
```

---

## 7. Deployment Architecture

### 7.1 Azure Resources Required

```mermaid
graph TB
    subgraph "Azure Subscription"
        subgraph "Networking"
            VNet["Virtual Network"]
            Subnet["Subnet"]
        end
        
        subgraph "Compute"
            ACR["Container Registry"]
            ACI["Container Instance<br/>(MCP Server)"]
            AppSvc["App Service<br/>(Backend)"]
        end
        
        subgraph "API Management"
            APIM["API Management Instance"]
            Policy["Policies<br/>(JWT Validation)"]
        end
        
        subgraph "Identity & Security"
            MSI["Managed Identities"]
            KV["Key Vault<br/>(Secrets)"]
            AAD["Entra ID<br/>App Registrations"]
        end
    end
    
    ACI -->|calls| APIM
    APIM -->|routes to| AppSvc
    ACR -->|hosts image for| ACI
    MSI -->|authenticates| KV
    KV -->|stores| Secrets["Client Secrets<br/>API Keys"]
    AAD -->|issues tokens| Tokens["Access Tokens"]
    
    style VNet fill:#e3f2fd
    style APIM fill:#c8e6c9
    style AAD fill:#fff9c4
    style KV fill:#f0f4c3
```

### 7.2 Configuration Secrets (Key Vault)

```
Secrets to store in Key Vault:
  - entra-id-tenant-id
  - mcp-server-client-id
  - mcp-server-client-secret
  - apim-subscription-key (if used)
  - jwt-signing-key (for testing)
```

---

## 8. Implementation Phases

### Phase 1: Foundation (MVP)
- [ ] Create Entra ID app registrations (MCP Server, MCP Client)
- [ ] Deploy MCP Server with JWT validation
- [ ] Deploy APIM with /hello endpoint
- [ ] Deploy simple backend
- [ ] Manual end-to-end test
- [ ] Document authorization flow

### Phase 2: Enhancement
- [ ] Implement MCP Client reference implementation
- [ ] Add comprehensive logging & observability
- [ ] Add rate limiting to MCP Server
- [ ] Add caching for JWT keys
- [ ] Add error handling & retry logic
- [ ] Performance testing

### Phase 3: Future — Delegated Access
- [ ] Implement OAuth 2.0 On-Behalf-Of (OBO) flow
- [ ] Allow downstream token refresh on behalf of user
- [ ] Document multi-hop delegation patterns
- [ ] Add fine-grained authorization policies

---

## 9. Testing Strategy

### 9.1 Unit Tests

| Component | Test Cases |
|-----------|-----------|
| **JWT Validation** | Valid token, expired token, invalid signature, wrong audience, missing claims |
| **Header Extraction** | Present headers, missing headers, malformed headers |
| **Error Handling** | Network errors, timeout, 401/403 responses |

### 9.2 Integration Tests

| Scenario | Expected Outcome |
|----------|------------------|
| E2E with valid MCP token | 200 OK + Hello response with user context |
| E2E with expired token | 401 Unauthorized |
| E2E with invalid signature | 401 Unauthorized |
| E2E with wrong audience | 401 Unauthorized |
| APIM call with invalid MCP Server token | 401 Unauthorized |
| Missing x-user-sub header | Backend returns 200 with 'unknown' |

### 9.3 Security Tests

| Test | Expected Result |
|------|-----------------|
| Attempt raw token passthrough | Blocked by APIM audience validation |
| Token reuse at wrong endpoint | Rejected due to audience mismatch |
| Forged JWT | Rejected due to signature validation |
| Expired token refresh | New token successfully obtained |

---

## 10. Observability & Logging

### 10.1 Key Metrics

```
MCP Server:
  - auth.token_validation_success_count
  - auth.token_validation_failure_count
  - downstream.apim_call_latency_ms
  - downstream.apim_error_count

APIM:
  - api.request_count
  - api.error_rate
  - policy.jwt_validation_success
  - policy.jwt_validation_failure
```

### 10.2 Log Format

```json
{
  "timestamp": "2026-04-29T10:30:00Z",
  "level": "INFO",
  "component": "mcp-server",
  "event": "token_validated",
  "user_oid": "00000000-0000-0000-0000-000000000001",
  "token_expiry": "2026-04-29T11:30:00Z",
  "correlation_id": "a1b2c3d4-e5f6-7890-abcd-ef1234567890",
  "action": "call_apim",
  "apim_status": 200
}
```

---

## 11. Future Extensions

### 11.1 OAuth 2.0 On-Behalf-Of (OBO) Flow

**When to use:** If downstream APIM or backend must enforce user-delegated authorization.

```mermaid
sequenceDiagram
    participant Client as MCP Client
    participant MCPServer as MCP Server
    participant EntraID as Entra ID
    participant APIM as APIM
    participant Backend as Backend

    Client->>MCPServer: MCP Call + token (for MCP Server)
    MCPServer->>MCPServer: Validate token
    MCPServer->>EntraID: OBO Request<br/>(assertion: user token,<br/>requested_scope: apim-scope)
    EntraID-->>MCPServer: New Token (for APIM,<br/>on behalf of user)
    MCPServer->>APIM: Call + new token (for APIM)
    APIM->>Backend: Call + new token
    Backend-->>APIM: User context enforced locally
```

**Configuration:**
- Grant MCP Server permission to issue tokens on behalf of users
- Configure OBO scope in app registration
- Store user assertion securely during OBO exchange

### 11.2 Multi-Tenant Routing

Future design to support multiple tenants with isolated token validation and policy enforcement.

### 11.3 Fine-Grained Authorization

Integration with policy engines (e.g., OPA, Cedar) for dynamic authorization decisions.

---

## 12. References & Standards

1. **MCP Authorization Model**
   - [MCP Specification: Authorization (2025-11-25)](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)
   - [MCP Server as OAuth Resource Server](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)

2. **OAuth 2.0 & OpenID Connect**
   - [RFC 6749 - OAuth 2.0 Authorization Framework](https://tools.ietf.org/html/rfc6749)
   - [RFC 6750 - OAuth 2.0 Bearer Token Usage](https://tools.ietf.org/html/rfc6750)
   - [OpenID Connect Core 1.0](https://openid.net/specs/openid-connect-core-1_0.html)

3. **Microsoft Entra ID**
   - [OAuth 2.0 On-Behalf-Of Flow](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-on-behalf-of-flow)
   - [Scenario: Web API calling another Web API](https://learn.microsoft.com/en-us/entra/identity-platform/scenario-web-api-call-api-app-configuration)

4. **Azure API Management**
   - [Authentication & Authorization Overview](https://learn.microsoft.com/en-us/azure/api-management/authentication-authorization-overview)
   - [JWT Validation Policy](https://learn.microsoft.com/en-us/azure/api-management/validate-jwt-policy)
   - [Managed Identity Policy](https://learn.microsoft.com/en-us/azure/api-management/authentication-managed-identity-policy)
   - [Set Header Policy](https://learn.microsoft.com/en-us/azure/api-management/set-header-policy)

5. **JWT & Token Security**
   - [RFC 7519 - JSON Web Token (JWT)](https://tools.ietf.org/html/rfc7519)
   - [Token Best Practices](https://tools.ietf.org/html/draft-ietf-oauth-security-topics)

---

## Appendix A: Code Examples

### A.1 MCP Server Token Validation (C#)

```csharp
using System;
using System.Collections.Generic;
using System.IdentityModel.Tokens.Jwt;
using System.Net.Http;
using System.Threading.Tasks;
using Microsoft.IdentityModel.Tokens;
using Microsoft.IdentityModel.JsonWebTokens;
using System.Text.Json;
using System.Linq;

public class TokenValidator
{
    private readonly string _tenantId;
    private readonly string _appId;
    private readonly string _jwksUrl;
    private readonly HttpClient _httpClient;
    private JsonWebKeySet? _jwksCache;

    public TokenValidator(string tenantId, string appId, HttpClient httpClient)
    {
        _tenantId = tenantId;
        _appId = appId;
        _httpClient = httpClient;
        _jwksUrl = $"https://login.microsoftonline.com/{tenantId}/discovery/v2.0/keys";
    }

    /// <summary>
    /// Fetch and cache JWKS from Entra ID
    /// </summary>
    public async Task<JsonWebKeySet> GetJwksAsync()
    {
        if (_jwksCache != null)
            return _jwksCache;

        var response = await _httpClient.GetAsync(_jwksUrl);
        response.EnsureSuccessStatusCode();

        var jsonContent = await response.Content.ReadAsStringAsync();
        _jwksCache = JsonWebKeySet.Create(jsonContent);
        return _jwksCache;
    }

    /// <summary>
    /// Validate JWT token and return claims
    /// </summary>
    public async Task<JwtSecurityToken?> ValidateTokenAsync(string token)
    {
        try
        {
            var handler = new JwtSecurityTokenHandler();
            
            if (!handler.CanReadToken(token))
                return null;

            var jwtToken = handler.ReadJwtToken(token);
            var kid = jwtToken.Header["kid"]?.ToString();

            // Get JWKS and find matching key
            var jwks = await GetJwksAsync();
            var key = FindKey(jwks, kid);

            if (key == null)
                throw new InvalidOperationException($"Key not found: {kid}");

            // Verify and decode token
            var validationParameters = new TokenValidationParameters
            {
                ValidateIssuerSigningKey = true,
                IssuerSigningKeyResolver = (token, securityToken, kid, validationParameters) => 
                    new List<SecurityKey> { key },
                ValidateIssuer = true,
                ValidIssuer = $"https://login.microsoftonline.com/{_tenantId}/v2.0",
                ValidateAudience = true,
                ValidAudience = $"api://{_appId}",
                ValidateLifetime = true,
                ClockSkew = TimeSpan.FromMinutes(5)
            };

            var principal = handler.ValidateToken(token, validationParameters, out SecurityToken validatedToken);
            return validatedToken as JwtSecurityToken;
        }
        catch (Exception ex)
        {
            Console.WriteLine($"Token validation failed: {ex.Message}");
            return null;
        }
    }

    /// <summary>
    /// Find public key by key ID
    /// </summary>
    private static JsonWebKey? FindKey(JsonWebKeySet jwks, string? kid)
    {
        return jwks.Keys.FirstOrDefault(key => key.Kid == kid);
    }
}
```

### A.2 MCP Server Downstream Call (C#)

```csharp
using System;
using System.Collections.Generic;
using System.Net.Http;
using System.Text.Json;
using System.Threading.Tasks;
using Azure.Identity;
using Microsoft.Identity.Client;

public class APIMClient
{
    private readonly IConfidentialClientApplication _app;
    private readonly string _apimUrl;
    private readonly HttpClient _httpClient;

    public APIMClient(string clientId, string clientSecret, string tenantId, string apimUrl)
    {
        _app = ConfidentialClientApplicationBuilder
            .Create(clientId)
            .WithClientSecret(clientSecret)
            .WithAuthority(new Uri($"https://login.microsoftonline.com/{tenantId}"))
            .Build();

        _apimUrl = apimUrl;
        _httpClient = new HttpClient();
    }

    /// <summary>
    /// Alternative constructor using Managed Identity (recommended for Azure)
    /// </summary>
    public APIMClient(string apimUrl, string tenantId, string clientId)
    {
        _apimUrl = apimUrl;
        _httpClient = new HttpClient();
        
        // Use managed identity instead of client secret
        _app = ConfidentialClientApplicationBuilder
            .Create(clientId)
            .WithAuthority(new Uri($"https://login.microsoftonline.com/{tenantId}"))
            .WithManagedIdentityAuthentication(new ManagedIdentityCredential())
            .Build();
    }

    /// <summary>
    /// Call APIM /hello endpoint with user context headers
    /// </summary>
    public async Task<JsonElement> CallHelloAsync(string userSub, string correlationId)
    {
        try
        {
            // Obtain app token for APIM
            var tokenResponse = await _app.AcquireTokenForClient(
                new[] { "https://apim.azure-api.net/.default" }
            ).ExecuteAsync();

            var accessToken = tokenResponse.AccessToken;

            // Build request with server token + user context headers
            var request = new HttpRequestMessage(HttpMethod.Get, $"{_apimUrl}/hello");
            request.Headers.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", accessToken);
            request.Headers.Add("x-user-sub", userSub);
            request.Headers.Add("x-correlation-id", correlationId);
            request.Headers.Add("x-forwarded-by", "mcp-server-v1");

            // Call APIM
            var response = await _httpClient.SendAsync(request);
            response.EnsureSuccessStatusCode();

            // Parse and return JSON response
            var jsonContent = await response.Content.ReadAsStringAsync();
            return JsonDocument.Parse(jsonContent).RootElement;
        }
        catch (MsalServiceException ex)
        {
            throw new InvalidOperationException($"Token acquisition failed: {ex.Message}", ex);
        }
        catch (HttpRequestException ex)
        {
            throw new InvalidOperationException($"APIM call failed: {ex.Message}", ex);
        }
    }

    /// <summary>
    /// Example usage
    /// </summary>
    public static async Task Main()
    {
        var client = new APIMClient(
            clientId: "your-mcp-server-client-id",
            clientSecret: "your-client-secret",
            tenantId: "your-tenant-id",
            apimUrl: "https://api.example.com"
        );

        var result = await client.CallHelloAsync(
            userSub: "user@example.com",
            correlationId: Guid.NewGuid().ToString()
        );

        Console.WriteLine($"Response: {result}");
    }
}
```

---

**End of Low-Level Design Document**
