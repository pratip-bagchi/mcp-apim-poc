# MCP + APIM Secure Integration POC

A reference implementation showing how to expose a backend API to a Model Context Protocol (MCP) tool **without** falling into the most common authentication anti-pattern: **token passthrough**.

---

## Executive Summary

Modern MCP architectures involve a chain of three identities:

```
User  →  MCP Client  →  MCP Server  →  APIM  →  Backend API
```

The naive (and unsafe) approach is to take the user's bearer token at the MCP server and forward it as-is to APIM and the backend. The MCP specification (2025-11) and Microsoft Entra guidance both reject this: tokens are **audience-bound** to the resource they were issued for. Forwarding a token issued for the MCP server to a different downstream API is a confused-deputy class vulnerability.

This POC demonstrates the **recommended pattern** end-to-end:

| Step | What happens | Spec reference |
|---|---|---|
| 1 | User signs in via device-code flow → gets a token whose `aud` is the **MCP Server** | SD-1: Audience binding |
| 2 | MCP Server validates that token (issuer, audience, signature, scope) | SD-1 |
| 3 | MCP Server **discards** the user's token and acquires its **own** token (client credentials) for APIM | SD-2: No passthrough |
| 4 | MCP Server calls APIM with its own token plus explicit user-context headers (`x-user-sub`, `x-correlation-id`) | SD-3: Explicit context propagation |
| 5 | APIM validates the server token, **strips `Authorization`**, renames headers, and forwards to the backend | SD-3 |
| 6 | Backend returns a Hello World response containing the resolved user context | — |

The POC is fully deployed, working end-to-end, and the verified flow is captured in [SEQUENCE_DIAGRAM.md](SEQUENCE_DIAGRAM.md).

---

## What Was Accomplished

- **Two Entra ID app registrations** (MCP Server resource, MCP Client public app) wired up with a custom scope `access_mcp` and admin-consented permissions.
- **MCP Server** (.NET 8, ASP.NET Core) with JWT bearer validation, RFC 9728 `WWW-Authenticate` challenge, and downstream client-credentials acquisition via MSAL.
- **Backend API** (.NET 8) returning a `Hello World` payload that echoes the user context received from APIM.
- **APIM API + Policy** that validates the server token, enforces the `azp` claim equals the MCP Server app ID, and re-maps user-context headers before calling the backend over HTTP.
- **Container deployments** of both services to Azure Container Instances, fronted by the existing APIM gateway.
- **Test client** that performs full device-code login and exercises the entire chain.
- **End-to-end sequence diagram** with the exact identifiers used in this deployment.

---

## How Token Passthrough Is Avoided

This is the central design decision of the POC. Three controls combine to make passthrough impossible:

### 1. The MCP Server never reuses the inbound token
In [`McpServer/Program.cs`](McpServer/Program.cs), after the inbound user token is validated, the handler calls:

```csharp
var apimToken = await cca.AcquireTokenForClient(new[] { apimScope }).ExecuteAsync();
```

A **new** token is minted with `grant_type=client_credentials` for `aud=api://<serverAppId>`. The user's original token is never attached to the outbound request.

### 2. APIM enforces server-token shape
The [`apim-policy.xml`](apim-policy.xml) policy (and its JSON deployment form [`apim-policy-jwt.json`](apim-policy-jwt.json)) requires:

- `aud` ∈ { `serverAppId`, `api://serverAppId` }
- `azp` (authorized party) = MCP Server app ID

A user-issued token would have `azp = mcp-client-poc` and would be rejected with HTTP 401.

### 3. APIM strips `Authorization` before backend
The same policy contains:

```xml
<set-header name="Authorization" exists-action="delete" />
```

Even if a token leaked through, the backend never receives an `Authorization` header. It only sees the safe, explicit context headers `x-backend-user-sub` and `x-request-id`.

These three layers map directly to the spec's normative decisions **SD-1**, **SD-2**, and **SD-3** in [spec.md](spec.md).

---

## How the MCP Server Extracts JWT Claims and Mints a New Bearer for the Backend

This is the heart of the POC. The MCP Server takes the inbound user JWT, **uses it only to learn who the caller is**, then throws it away and mints a brand-new server-credential token before calling APIM. Below is the full pattern, taken directly from [McpServer/Program.cs](McpServer/Program.cs).

### Step 1 — Validate the inbound JWT (audience-bound to this server)

ASP.NET Core's JWT Bearer middleware does the cryptographic validation. The critical setting is `ValidAudiences` — this is what enforces **SD-1** (the token must have been issued *for this MCP Server*, not for some other resource):

```csharp
builder.Services
    .AddAuthentication(JwtBearerDefaults.AuthenticationScheme)
    .AddJwtBearer(options =>
    {
        options.Authority = $"https://login.microsoftonline.com/{tenantId}/v2.0";
        options.TokenValidationParameters = new TokenValidationParameters
        {
            ValidateIssuer    = true,
            ValidIssuer       = $"https://login.microsoftonline.com/{tenantId}/v2.0",
            ValidateAudience  = true,
            ValidAudiences    = new[] { serverAppId, $"api://{serverAppId}" }, // SD-1
            ValidateLifetime  = true,
            ClockSkew         = TimeSpan.FromMinutes(2)
        };
    });
```

If any check fails, the middleware returns 401 with an RFC 9728 `WWW-Authenticate` header pointing the client at the right authorization server. The handler below never runs in that case.

### Step 2 — Strip the user identity claims out of the validated token

Once the middleware has validated the token, the parsed claims are available on `HttpContext.User`. We pull the user object id (`oid`) — that is the only piece of caller identity the backend will ever see. **The raw token is never read again from this point on.**

```csharp
var user  = ctx.User;
var userOid = user.FindFirstValue("oid")
           ?? user.FindFirstValue("http://schemas.microsoft.com/identity/claims/objectidentifier")
           ?? user.FindFirstValue("sub")
           ?? "unknown";

var correlationId = Guid.NewGuid().ToString();
```

### Step 3 — Mint a NEW bearer token for the backend (client credentials)

This is the **anti-passthrough** step. Instead of reusing the inbound token, the MCP Server authenticates as itself to Entra ID using its own client secret and asks for a token whose audience is APIM/the backend resource. MSAL's `IConfidentialClientApplication` handles this:

```csharp
// Registered once at startup
builder.Services.AddSingleton<IConfidentialClientApplication>(_ =>
    ConfidentialClientApplicationBuilder.Create(serverAppId)
        .WithClientSecret(serverAppSecret)
        .WithAuthority($"https://login.microsoftonline.com/{tenantId}")
        .Build());

// Per request - acquire a fresh server token (MSAL caches and refreshes automatically)
var apimToken = await cca
    .AcquireTokenForClient(new[] { apimScope })   // e.g. api://<serverAppId>/.default
    .ExecuteAsync();
```

The resulting token has:
- `aud = api://<serverAppId>` (matches what APIM's `validate-jwt` expects)
- `azp = <mcp-server-app-id>` (proves the caller is the MCP Server, not a user)
- **no user claims** — by design

### Step 4 — Call the backend (via APIM) with the new bearer + explicit user context

The original `Authorization` header is *not* forwarded. We attach the freshly minted server token and add only the minimum identity facts the backend is allowed to know about, as plain headers:

```csharp
var http = httpFactory.CreateClient("apim");
using var req = new HttpRequestMessage(HttpMethod.Get, $"{apimGatewayUrl}/api/hello");

// New bearer for the downstream resource
req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", apimToken.AccessToken);

// Explicit, minimum user context (SD-3) - NOT the user's JWT
req.Headers.Add("x-user-sub",        userOid);
req.Headers.Add("x-correlation-id",  correlationId);
req.Headers.Add("x-request-id",      correlationId);

var resp = await http.SendAsync(req);
```

### Step 5 — APIM enforces the contract and forwards trusted headers only

The APIM policy ([apim-policy.xml](apim-policy.xml)) re-validates the new server token, rejects anything that doesn't have `azp = serverAppId`, copies the user-context headers into the names the backend expects, and **deletes the `Authorization` header** so the backend never sees a bearer at all:

```xml
<inbound>
  <validate-jwt header-name="Authorization" failed-validation-httpcode="401">
    <openid-config url="https://login.microsoftonline.com/{tenant}/v2.0/.well-known/openid-configuration" />
    <audiences>
      <audience>api://{serverAppId}</audience>
      <audience>{serverAppId}</audience>
    </audiences>
    <required-claims>
      <claim name="azp" match="any">
        <value>{serverAppId}</value>   <!-- must be the MCP Server, not a user -->
      </claim>
    </required-claims>
  </validate-jwt>

  <set-header name="x-backend-user-sub" exists-action="override">
    <value>@(context.Request.Headers.GetValueOrDefault("x-user-sub", "anonymous"))</value>
  </set-header>
  <set-header name="x-request-id" exists-action="override">
    <value>@(context.Request.Headers.GetValueOrDefault("x-correlation-id", context.RequestId.ToString()))</value>
  </set-header>

  <!-- Hard guarantee: backend never sees an Authorization header -->
  <set-header name="Authorization" exists-action="delete" />
</inbound>
```

### Step 6 — Backend trusts only the headers it received

```csharp
[HttpGet]
public IActionResult Get()
{
    var userSub   = Request.Headers["x-backend-user-sub"].FirstOrDefault() ?? "anonymous";
    var requestId = Request.Headers["x-request-id"].FirstOrDefault()       ?? "unknown";

    return Ok(new {
        message   = "Hello World",
        userSub,
        requestId,
        servedBy  = "backend-container",
        timestamp = DateTime.UtcNow.ToString("o")
    });
}
```

### Summary of the token lifecycle

| Token | Issued for (`aud`) | Authorized party (`azp`) | Used between |
|---|---|---|---|
| User token | MCP Server (`api://<serverAppId>`) | MCP Client app | Client → MCP Server (then discarded) |
| Server token | MCP Server (`api://<serverAppId>`) | MCP Server app | MCP Server → APIM (validated, then stripped) |
| *(no token)* | — | — | APIM → Backend (only safe headers cross this boundary) |

This is exactly how passthrough is prevented: the user's bearer token never leaves the MCP Server process, and the backend never receives any bearer at all.

---

## Architecture

```mermaid
flowchart LR
    User([User])
    Client[MCP Client<br/>test-client.ps1]
    Entra[(Microsoft Entra ID)]
    MCP[MCP Server<br/>ACI container]
    APIM[Azure APIM<br/>apimmcppoc4352]
    Backend[Backend API<br/>ACI container]

    User -->|device code| Client
    Client -->|1 - get user token<br/>aud = MCP Server| Entra
    Client -->|2 - Bearer user-token| MCP
    MCP -->|3 - validate JWT| MCP
    MCP -->|4 - client_credentials<br/>aud = api://serverAppId| Entra
    MCP -->|5 - Bearer server-token<br/>+ x-user-sub, x-correlation-id| APIM
    APIM -->|6 - validate JWT<br/>require azp = serverAppId<br/>delete Authorization| APIM
    APIM -->|7 - x-backend-user-sub<br/>x-request-id| Backend
    Backend -->|8 - Hello World + context| APIM
    APIM --> MCP
    MCP --> Client
    Client --> User
```

For the full call-by-call sequence with all identifiers, see [SEQUENCE_DIAGRAM.md](SEQUENCE_DIAGRAM.md).

---

## Application Flow

1. **Device-code sign-in.** The PowerShell client requests a device code from Entra for scope `api://<serverAppId>/access_mcp`. The user opens `https://microsoft.com/devicelogin`, enters the code, and signs in. The client polls `/token` until it receives an access token whose `aud` is the MCP Server app.
2. **Tool invocation.** The client `POST`s to `https://<mcpserver>/mcp/tools/hello` with `Authorization: Bearer <user-token>` and a fresh `x-correlation-id`.
3. **Inbound JWT validation.** ASP.NET Core's JWT bearer middleware validates issuer, audience, signature (via OIDC JWKS), and lifetime. Mismatches return 401 with an RFC 9728 `WWW-Authenticate` header pointing back at Entra.
4. **User claims extracted.** The server reads `oid` from the validated principal and generates a correlation ID.
5. **Server-credential token acquired.** MSAL `AcquireTokenForClient` requests a new token for `api://<serverAppId>/.default`. This token has `azp = mcp-server-poc` and no user claims.
6. **APIM call.** The server calls `GET https://apimmcppoc4352.azure-api.net/api/hello` with the server token and the `x-user-sub` / `x-correlation-id` headers.
7. **APIM policy.** Validates the server token, requires `azp = serverAppId`, copies `x-user-sub → x-backend-user-sub`, copies `x-correlation-id → x-request-id`, and **deletes `Authorization`** before forwarding.
8. **Backend response.** The backend reads only the trusted headers and returns `{ message, userSub, requestId, servedBy, timestamp }`.
9. **Response propagation.** The body bubbles back unchanged through APIM and the MCP server to the client.

---

## How to Use This Repo

### Prerequisites

- Azure subscription with Owner or Contributor on the target resource group
- Permissions in Entra ID to create app registrations and grant admin consent
- PowerShell 7+, Azure CLI 2.60+, .NET 8 SDK, Docker Desktop

### Step 1 — Read the design first

| File | Read for |
|---|---|
| [spec.md](spec.md) | Why the design looks the way it does (security decisions SD-1…SD-4) |
| [LOW_LEVEL_DESIGN.md](LOW_LEVEL_DESIGN.md) | Concrete component contracts and config |
| [SEQUENCE_DIAGRAM.md](SEQUENCE_DIAGRAM.md) | The verified end-to-end flow with real identifiers |

### Step 2 — Provision Azure infrastructure

Run the Phase 1 deployment script. It creates the resource group, ACR, Key Vault, and APIM instance.

```powershell
./deploy-phase1.ps1
```

Outputs are captured in [PHASE1_EXECUTION_LOG.md](PHASE1_EXECUTION_LOG.md) and [PHASE1_SUMMARY.md](PHASE1_SUMMARY.md).

### Step 3 — Configure Entra ID

Create two app registrations (MCP Server resource, MCP Client public).

You will need:
- A custom scope `access_mcp` exposed by the server app
- Admin consent granted on the client app for that scope
- A client secret on the server app (used for client-credentials acquisition)
- Tenant ID, MCP Server app ID, and MCP Client app ID — record these locally; they are referenced from [test-client.ps1](test-client.ps1) and the MCP Server environment variables

### Step 4 — Build and deploy the backend

```powershell
./deploy-backend.ps1
```

This builds [Backend/](Backend/), pushes to ACR, and deploys to ACI. Note the resulting container FQDN — APIM's backend URL must point at it.

### Step 5 — Configure APIM

Apply the policy that enforces server-token validation and header rewriting:

```powershell
az rest --method PUT `
  --uri "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ApiManagement/service/<apim>/apis/<api>/policies/policy?api-version=2022-08-01" `
  --body `@apim-policy-jwt.json
```

The XML form is [apim-policy.xml](apim-policy.xml); the deployment payload is [apim-policy-jwt.json](apim-policy-jwt.json).

### Step 6 — Build and deploy the MCP Server

Build the [McpServer/](McpServer/) image, push to ACR, and deploy to ACI with environment variables for `AzureAd:TenantId`, `AzureAd:ServerAppId`, `AzureAd:ServerAppSecret`, and `Apim:GatewayUrl`. (The original deployment commands are recorded in [PHASE1_EXECUTION_LOG.md](PHASE1_EXECUTION_LOG.md).)

### Step 7 — Test end-to-end

```powershell
./test-client.ps1
```

You should see:
- A device-code prompt to sign in
- A decoded JWT line showing `aud=<serverAppId>` and `scp=access_mcp`
- A 200 response from the MCP Server containing the backend's Hello World payload with your `oid` echoed in `userSub`

---

## How to Test

### Happy path

```powershell
./test-client.ps1
```

Expected response shape:

```json
{
  "message": "Hello World",
  "userSub": "3c6c400f-...",
  "requestId": "<guid>",
  "servedBy": "backend-container",
  "timestamp": "2026-04-29T..."
}
```

### Negative tests (proving passthrough is blocked)

| Test | How to run | Expected result |
|---|---|---|
| Wrong audience | Acquire a token for Microsoft Graph and call the MCP Server | `401` with `WWW-Authenticate` header from MCP Server |
| Token passthrough attempt | Send the user token directly to APIM (`/api/hello`) | `401` from APIM — `azp` claim does not match server app ID |
| Missing token | Call MCP Server with no `Authorization` | `401` with discovery hint |
| Backend bypass attempt | Hit the backend's public IP directly | Works in this POC (backend is intentionally open for inspection); in production, restrict via VNet/private endpoint |

---

## Repository Components

| Component | Location | Purpose |
|---|---|---|
| Spec & security decisions | [spec.md](spec.md) | Normative design — SD-1 audience binding, SD-2 no passthrough, SD-3 explicit context, SD-4 future OBO |
| Low-level design | [LOW_LEVEL_DESIGN.md](LOW_LEVEL_DESIGN.md) | Component contracts, headers, config keys |
| Implementation plan | [IMPLEMENTATION_PLAN.md](IMPLEMENTATION_PLAN.md) | Phased build plan |
| Project plan | [PROJECT_PLAN.md](PROJECT_PLAN.md) | Schedule and milestones |
| Phase 1 log | [PHASE1_EXECUTION_LOG.md](PHASE1_EXECUTION_LOG.md) | Verbatim record of provisioning commands and results |
| Phase 1 summary | [PHASE1_SUMMARY.md](PHASE1_SUMMARY.md) | Resource inventory after Phase 1 |
| Sequence diagram | [SEQUENCE_DIAGRAM.md](SEQUENCE_DIAGRAM.md) | End-to-end Mermaid sequence with verified identifiers |
| MCP Server source | [McpServer/](McpServer/) | .NET 8 MCP-style server: validates user JWT, acquires server token, calls APIM |
| MCP Server entry point | [McpServer/Program.cs](McpServer/Program.cs) | JWT bearer setup, MSAL confidential client, `/mcp/tools/hello` handler |
| MCP Server image | [McpServer/Dockerfile](McpServer/Dockerfile) | Multi-stage build for the MCP Server container |
| Backend source | [Backend/](Backend/) | .NET 8 minimal API behind APIM |
| Backend controller | [Backend/Controllers/HelloController.cs](Backend/Controllers/HelloController.cs) | Reads `x-backend-user-sub` / `x-request-id`, returns Hello World JSON |
| Backend image | [Backend/Dockerfile](Backend/Dockerfile) | Multi-stage build for the backend container |
| APIM policy (XML) | [apim-policy.xml](apim-policy.xml) | Header-rewrite policy in human-readable form |
| APIM policy (deployable) | [apim-policy-jwt.json](apim-policy-jwt.json) | Full policy with `validate-jwt` + `azp` enforcement + `Authorization` strip — this is what is deployed |
| Phase 1 deploy script | [deploy-phase1.ps1](deploy-phase1.ps1) | Provisions RG, ACR, Key Vault, APIM |
| Backend deploy script | [deploy-backend.ps1](deploy-backend.ps1) | Builds, pushes, and deploys the backend container to ACI |
| End-to-end test client | [test-client.ps1](test-client.ps1) | Device-code login → calls MCP Server → prints decoded token + response |

---

## Production Hardening Checklist (Out of Scope for POC)

The POC focuses on the auth pattern. Before going to production, also add:

- Move the MCP Server client secret out of env vars into Key Vault + managed identity (or use workload identity federation).
- Put the backend behind a private endpoint or VNet-integrated ACA; do not expose the container IP publicly.
- Replace ACI with Azure Container Apps or AKS for autoscaling, revisions, and managed certs.
- Add Application Insights / OpenTelemetry across all three tiers and propagate `x-correlation-id` end-to-end.
- Decide on the SD-4 OBO path if the backend ever needs **user-delegated** authorization rather than server-app authorization with user context.
- Rotate and store the server client secret with automated lifecycle management; consider replacing the secret with a federated credential.
- Add rate-limiting and quota policies on the APIM operation.

---

## References

- MCP Authorization Spec (2025-11-25): https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization
- Microsoft Entra OAuth 2.0 On-Behalf-Of: https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-on-behalf-of-flow
- APIM `validate-jwt` policy: https://learn.microsoft.com/en-us/azure/api-management/validate-jwt-policy
- APIM authentication overview: https://learn.microsoft.com/en-us/azure/api-management/authentication-authorization-overview
- RFC 9728 (OAuth Protected Resource Metadata)
