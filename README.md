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

- **Two Entra ID app registrations** — MCP Server resource and MCP Client public app — wired up with a custom delegated scope `access_mcp`, admin-consented permissions, and an additive client-credential entry (`local-dev`) so local development never collides with the deployed container's secret.
- **MCP Server** (.NET 10, ASP.NET Core) using the official [`ModelContextProtocol.AspNetCore`](https://www.nuget.org/packages/ModelContextProtocol.AspNetCore) SDK at `/mcp`, with JWT bearer validation, RFC 9728 `WWW-Authenticate` challenge, MSAL `IConfidentialClientApplication` for downstream client-credentials acquisition, and a stateless streamable-HTTP transport.
- **Backend API** (.NET 8 minimal API) returning a `Hello World` payload that echoes the user context received from APIM as headers — no token, no claims-based auth.
- **APIM API + Policy** that validates the server token, enforces `azp == MCP Server app ID`, renames `x-user-sub → x-backend-user-sub` / `x-correlation-id → x-request-id`, and **deletes `Authorization`** before forwarding to the backend.
- **Cloud deployment** of the Backend to Azure Container Instances (`backend-mcp-poc.eastus.azurecontainer.io`), fronted by APIM (`apimmcppoc4352.azure-api.net`). The MCP Server itself runs locally — the ACI deployment of the MCP Server has been retired.
- **Local development workflow** — [`start-mcp-local.ps1`](start-mcp-local.ps1) / [`stop-mcp-local.ps1`](stop-mcp-local.ps1) run the MCP Server on `http://localhost:5080/mcp` against the deployed APIM + Backend, using a `local-dev` client secret added with `az ad app credential reset --append`.
- **Test client** [`test-client.ps1`](test-client.ps1) that performs device-code login and exercises the entire chain; honors `$env:MCP_URL` (defaults to the local URL).
- **MCP Inspector and VS Code Agent Mode integrations** for interactive debugging, both authenticating with the same user-delegated bearer token.
- **End-to-end sequence diagram** ([SEQUENCE_DIAGRAM.md](SEQUENCE_DIAGRAM.md)) with the exact identifiers used in this deployment.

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

## MCP Wire Protocol (JSON-RPC 2.0 via the official C# SDK)

The MCP Server speaks the real **MCP JSON-RPC 2.0** protocol over HTTP using the [official ModelContextProtocol C# SDK](https://github.com/modelcontextprotocol/csharp-sdk) ([NuGet: `ModelContextProtocol.AspNetCore`](https://www.nuget.org/packages/ModelContextProtocol.AspNetCore)). The SDK handles `initialize`, `tools/list`, `tools/call`, capability negotiation, and the streamable HTTP transport — we only register tools and protect the endpoint.

### Server registration ([McpServer/Program.cs](McpServer/Program.cs))

```csharp
builder.Services
    .AddMcpServer()
    .WithHttpTransport(opts => opts.Stateless = true)   // each JSON-RPC request is independent
    .WithToolsFromAssembly();                           // discovers [McpServerToolType] classes

// ... auth pipeline ...
app.UseAuthentication();
app.UseAuthorization();

// Mounts the JSON-RPC endpoint and requires a valid bearer token
app.MapMcp("/mcp").RequireAuthorization();
```

### Tool definition ([McpServer/Tools/HelloTool.cs](McpServer/Tools/HelloTool.cs))

```csharp
[McpServerToolType]
public class HelloTool
{
    // ctor injects IHttpContextAccessor, IConfidentialClientApplication,
    // IHttpClientFactory, IConfiguration, ILogger<HelloTool>

    [McpServerTool(Name = "hello"),
     Description("Returns Hello World from the backend with the caller's user context.")]
    public async Task<string> HelloAsync(CancellationToken ct = default)
    {
        // 1. Read claims the JWT bearer middleware already validated
        var user    = _httpContextAccessor.HttpContext!.User;
        var userOid = user.FindFirstValue("oid") ?? ...;

        // 2. Acquire a NEW server-credential token (no passthrough)
        var apimToken = await _cca.AcquireTokenForClient(new[] { apimScope }).ExecuteAsync(ct);

        // 3. Call APIM with the new bearer + explicit user context headers
        using var req = new HttpRequestMessage(HttpMethod.Get, $"{apimGatewayUrl}/api/hello");
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", apimToken.AccessToken);
        req.Headers.Add("x-user-sub",       userOid);
        req.Headers.Add("x-correlation-id", Guid.NewGuid().ToString());
        // ...
    }
}
```

### What an MCP request looks like on the wire

The client sends a standard JSON-RPC envelope to `POST /mcp`:

```jsonc
// Request
{
  "jsonrpc": "2.0",
  "id": 2,
  "method": "tools/call",
  "params": { "name": "hello", "arguments": {} }
}

// Response
{
  "jsonrpc": "2.0",
  "id": 2,
  "result": {
    "content": [
      { "type": "text",
        "text": "{\"message\":\"Hello World\",\"userSub\":\"3c6c400f-...\",\"requestId\":\"...\"}" }
    ]
  }
}
```

Discovery (`tools/list`) is handled automatically by the SDK from the `[McpServerTool]` attribute — there is no hand-written switch on `method`.

### Auth + JSON-RPC together

The pipeline order matters: `UseAuthentication` / `UseAuthorization` run **before** `MapMcp("/mcp").RequireAuthorization()`. That means:

- A request with no/invalid token never reaches the SDK — it gets a 401 with the RFC 9728 `WWW-Authenticate` discovery header.
- A valid token populates `HttpContext.User`, which the tool reads via `IHttpContextAccessor` to extract `oid` for downstream context propagation.

The PowerShell test client ([test-client.ps1](test-client.ps1)) exercises this end-to-end: it acquires a user token via device-code flow, calls `tools/list` to verify the tool is discoverable, then calls `tools/call` with `name=hello`.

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

The MCP Server runs **locally** on the developer workstation. The Backend and APIM are still deployed in Azure (resource group `el-apim-poc`):

- **MCP Server (local):** `dotnet run` process at `http://localhost:5080/mcp`, secret = `local-dev` entry on the MCP Server Entra app.
- **APIM (cloud):** `apimmcppoc4352.azure-api.net` — validates the server token, rewrites headers, deletes `Authorization`.
- **Backend (cloud):** `backend-mcp-poc.eastus.azurecontainer.io` (ACI) — reads only the trusted `x-backend-user-sub` / `x-request-id` headers.

```mermaid
flowchart LR
    User([User])
    Client[MCP Client<br/>test-client.ps1<br/>or VS Code / Inspector]
    Entra[(Microsoft Entra ID<br/>tenant af578b08...)]
    MCP[MCP Server<br/>local: dotnet run<br/>localhost:5080/mcp]
    APIM[Azure APIM<br/>apimmcppoc4352.azure-api.net<br/>validate-jwt + header rewrite]
    Backend[Backend API .NET 8<br/>backend-mcp-poc...:8080<br/>reads x-backend-user-sub only]

    User -->|device code login| Client
    Client -->|1. get user token<br/>aud = MCP Server app| Entra
    Client -->|2. POST /mcp + Bearer user-token| MCP
    MCP -->|3. JWT middleware validates<br/>aud / iss / sig / lifetime| MCP
    MCP -->|4. client_credentials<br/>scope = api://serverAppId/.default| Entra
    MCP -->|5. Bearer server-token<br/>+ x-user-sub<br/>+ x-correlation-id| APIM
    APIM -->|6. require azp = serverAppId<br/>delete Authorization<br/>rename headers| APIM
    APIM -->|7. x-backend-user-sub<br/>x-request-id<br/>NO bearer| Backend
    Backend -->|8. Hello World + echoed context| APIM
    APIM --> MCP
    MCP --> Client
    Client --> User
```

For the full call-by-call sequence with all identifiers, see [SEQUENCE_DIAGRAM.md](SEQUENCE_DIAGRAM.md).

---

## Application Flow

The MCP Server runs locally on `http://localhost:5080/mcp` (started by [`start-mcp-local.ps1`](start-mcp-local.ps1)). APIM and the Backend remain deployed in Azure.

1. **Device-code sign-in.** The PowerShell client requests a device code from Entra for scope `api://<serverAppId>/access_mcp`. The user opens `https://microsoft.com/devicelogin`, enters the code, and signs in. The client polls `/token` until it receives an access token whose `aud` is the **MCP Server** app and `scp` includes `access_mcp`.
2. **Tool invocation (JSON-RPC 2.0).** The client `POST`s a JSON-RPC envelope to `http://localhost:5080/mcp` with `Authorization: Bearer <user-token>` and `Accept: application/json, text/event-stream`. The body is a standard MCP request such as `{ "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": { "name": "hello", "arguments": {} } }`. The official `ModelContextProtocol.AspNetCore` SDK dispatches it to the `[McpServerTool]`-decorated method on [`HelloTool`](McpServer/Tools/HelloTool.cs).
3. **Inbound JWT validation.** ASP.NET Core's JWT bearer middleware validates issuer, `aud ∈ { serverAppId, api://serverAppId }`, signature (via OIDC JWKS), and lifetime. Mismatches short-circuit with 401 + an RFC 9728 `WWW-Authenticate` header pointing at the right Entra authority and scope.
4. **User claims extracted.** The tool reads `oid` from `HttpContext.User` (set by the validated principal) and generates a correlation ID. **The raw user token is never read again from this point on.**
5. **Server-credential token acquired.** `IConfidentialClientApplication.AcquireTokenForClient(new[] { "api://<serverAppId>/.default" })` requests a new token from Entra using the server's client secret. The resulting token has `azp = serverAppId` and no user claims. MSAL caches and refreshes it automatically.
6. **APIM call.** The server calls `GET https://apimmcppoc4352.azure-api.net/api/hello` with the new server token plus `x-user-sub: <oid>` and `x-correlation-id: <guid>` (also mirrored as `x-request-id`).
7. **APIM policy ([apim-policy.xml](apim-policy.xml)).** Validates the server token via `validate-jwt`, requires `azp == serverAppId`, copies `x-user-sub → x-backend-user-sub`, copies `x-correlation-id → x-request-id`, and **deletes the `Authorization` header** before forwarding to the backend's HTTP origin.
8. **Backend response.** The backend reads only the trusted headers and returns `{ message, userSub, requestId, servedBy, timestamp, environment }`.
9. **Response propagation.** The JSON bubbles back unchanged through APIM and the MCP Server, where the SDK wraps it in a JSON-RPC `result.content[].text` block and returns it to the client.

---

## How to Use This Repo

**Prerequisites:** Azure subscription (Owner/Contributor on target RG), Entra ID rights to create app registrations and grant admin consent, PowerShell 7+, Azure CLI 2.60+, .NET 10 SDK, Node.js (for Inspector).

The six steps below take you from zero to a working end-to-end call.

### Step 1 — Read the design

Skim these in order. Five minutes total.

| File | Why |
|---|---|
| [spec.md](spec.md) | The four security decisions (SD-1…SD-4) that shape the whole POC |
| [LOW_LEVEL_DESIGN.md](LOW_LEVEL_DESIGN.md) | Component contracts and config keys |
| [SEQUENCE_DIAGRAM.md](SEQUENCE_DIAGRAM.md) | The verified end-to-end flow with real identifiers |

### Step 2 — Provision Azure infrastructure and configure APIM

**Why:** the MCP Server itself runs locally, but the **APIM gateway** and **Backend API** that it calls must live in Azure. APIM is the security boundary that validates the MCP Server's token, strips `Authorization`, and rewrites user-context headers (SD-3). Without these resources, there is nothing for the local MCP Server to call.

| Resource | Purpose in the POC |
|---|---|
| Resource group | Holds everything below (`el-apim-poc`) |
| Azure Container Registry | Stores the Backend container image |
| Key Vault | Reserved for production secret storage (not used at runtime in this POC) |
| Azure API Management | Validates server token, enforces `azp == serverAppId`, rewrites headers, deletes `Authorization` |
| Backend ACI | Receives APIM's request and echoes the user context |

Run:

```powershell
.\deploy-phase1.ps1     # RG + ACR + Key Vault + APIM
.\deploy-backend.ps1    # builds Backend, pushes to ACR, deploys to ACI
```

Then create the two **Entra ID app registrations** (MCP Server resource + MCP Client public) with the custom delegated scope `access_mcp`, admin-consent the client on the server scope, and add a client secret on the server app. Record `tenantId`, `serverAppId`, `clientAppId`.

Apply the APIM policy that enforces all of the above:

```powershell
az rest --method PUT `
  --uri "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ApiManagement/service/<apim>/apis/<api>/policies/policy?api-version=2022-08-01" `
  --body `@apim-policy-jwt.json
```

The human-readable XML is in [apim-policy.xml](apim-policy.xml); the deployable payload is [apim-policy-jwt.json](apim-policy-jwt.json).

#### Why two app registrations?

OAuth requires the **resource being protected** and the **caller** to be distinct identities — a single app cannot be both, and Entra refuses to mint a token where `aud == azp == same app`. So this POC creates two:

| App registration | Role | Has secret? | Used by |
|---|---|---|---|
| **`mcp-server-poc`** | Resource server *and* confidential client. Owns the API surface, exposes the `access_mcp` scope, validates incoming user tokens (`aud == this`), and uses its own secret to mint a server token for APIM. | ✅ yes (the `local-dev` secret in Step 4) | `McpServer` process |
| **`mcp-client-poc`** | Public client. Drives the interactive sign-in (device code → user JWT). Cannot hold a secret because it runs on user machines (terminal, VS Code, Inspector). | ❌ no | `get-token.ps1`, `test-client.ps1`, MCP Inspector, VS Code |

The link between them is a one-time **admin-consent grant**: `mcp-client-poc` is granted the delegated permission `mcp-server-poc/access_mcp`. After that, any user signing in through the client app gets a token with `aud=mcp-server-poc`, `azp=mcp-client-poc`, `scp=access_mcp` — which is exactly what the MCP Server validates in Step 4.

### Step 3 — Get a user bearer token

**Why:** the MCP Server is OAuth-protected (SD-1). The client must present a token whose `aud` is the MCP Server app and whose `scp` includes `access_mcp`. Without a valid token the server returns **401 + RFC 9728 `WWW-Authenticate`**.

**How:** [`get-token.ps1`](get-token.ps1) runs Entra's **device-code flow** — it prints a code, you sign in at `https://microsoft.com/devicelogin`, and the script copies the resulting JWT to your clipboard.

```powershell
.\get-token.ps1
```

Tokens last ~60 minutes; re-run when you see 401s. The token is the only proof that *you* (a real user) initiated the call — everything downstream is the MCP Server acting on its own behalf.

### Step 4 — Run the MCP Server locally

**Why local:** the MCP Server is the one component you actively iterate on. Running it as `dotnet run` lets you set breakpoints in [`HelloTool.HelloAsync`](McpServer/Tools/HelloTool.cs), see live JWT validation logs, and rebuild instantly. APIM and the Backend stay in the cloud.

**One-time secret setup.** The MCP Server is a confidential client and needs its own credential to call APIM. Mint a dedicated `local-dev` secret (don't reuse any production secret):

```powershell
az ad app credential reset --id <serverAppId> --append --display-name "local-dev" --years 1 --query password -o tsv
[Environment]::SetEnvironmentVariable('MCP_LOCAL_SECRET','<paste>','User')
```

`--append` is critical — it adds a credential rather than rotating existing ones.

**Start the server:**

```powershell
.\start-mcp-local.ps1
```

[`start-mcp-local.ps1`](start-mcp-local.ps1) reads `$env:MCP_LOCAL_SECRET`, sets the `AzureAd__*` / `Apim__*` env vars, frees TCP 5080 if needed, and runs `dotnet run`. The server listens on `http://localhost:5080/mcp`. Stop it with `Ctrl+C` or `.\stop-mcp-local.ps1` from another window.

**About [`.vscode/mcp.json`](.vscode/mcp.json):** this file tells **VS Code's built-in MCP client** how to reach the local server. It declares one server (`apim-poc-mcp`) at `http://localhost:5080/mcp` and one prompted input (`mcp-access-token`) which VS Code asks for when you start the server:

```jsonc
{
  "inputs": [
    { "id": "mcp-access-token", "type": "promptString", "password": true,
      "description": "Paste the access token from get-token.ps1" }
  ],
  "servers": {
    "apim-poc-mcp": {
      "type": "http",
      "url": "http://localhost:5080/mcp",
      "headers": { "Authorization": "Bearer ${input:mcp-access-token}" }
    }
  }
}
```

To use it: open this repo in VS Code → Command Palette → **MCP: List Servers** → `apim-poc-mcp` → **Start Server** → paste the token from Step 3. The `hello` tool then becomes available in Copilot Chat (Agent mode → Tools picker).

### Step 5 — Connect MCP Inspector

[MCP Inspector](https://github.com/modelcontextprotocol/inspector) is the official browser-based debugger. Use it to see every JSON-RPC frame and manually drive `tools/list` / `tools/call`.

1. **Get a token with the `Bearer ` prefix already attached:**

   ```powershell
   .\get-token.ps1
   Set-Clipboard -Value ("Bearer " + (Get-Clipboard))
   ```

2. **Launch the Inspector:**

   ```powershell
   npx --yes @modelcontextprotocol/inspector@latest
   ```

   It opens `http://localhost:6274`.

3. **In the left panel, set:**

   | Field | Value |
   |---|---|
   | Transport Type | **Streamable HTTP** |
   | URL | `http://localhost:5080/mcp` |

4. **Expand 🔐 Authentication → Custom Headers:**

   | Field | Value |
   |---|---|
   | Header Name | `Authorization` |
   | Header Value | *paste — already includes `Bearer `* |

   Click **Save**, then **Connect**.

5. **Click List Tools → `hello` → Run Tool.** The History pane shows the full `initialize` → `tools/list` → `tools/call` exchange and the backend's Hello World JSON.

Common failures:

| Symptom | Cause |
|---|---|
| 404 | URL missing `/mcp` |
| 401 | Token expired, missing `Bearer ` prefix, or wrong audience — check server log for `IDX102xx` |
| Connection refused | `start-mcp-local.ps1` not running |

### Step 6 — Stitch it together (end-to-end test)

Two terminals:

```powershell
# Terminal 1 — keep running
.\start-mcp-local.ps1
```

```powershell
# Terminal 2 — runs the full chain
.\test-client.ps1
```

[`test-client.ps1`](test-client.ps1) does device-code login, prints the decoded JWT (`aud`, `iss`, `oid`, `scp`), calls `tools/list` to verify discovery, then calls `tools/call hello`. Expected response:

```json
{
  "message": "Hello World",
  "userSub":  "3c6c400f-d2ea-4c5a-8d41-740092de411d",
  "requestId": "<guid>",
  "servedBy": "backend-container",
  "timestamp": "2026-04-30T..."
}
```

The flow that just executed: **your token validated locally → discarded → server minted a new client-credentials token → APIM validated `azp` + stripped `Authorization` → Backend received only `x-backend-user-sub` + `x-request-id` → response bubbled back**. That is the entire POC.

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
| MCP Server entry point | [McpServer/Program.cs](McpServer/Program.cs) | JWT bearer setup, MSAL confidential client, `AddMcpServer().WithHttpTransport().WithToolsFromAssembly()`, `MapMcp("/mcp")` |
| MCP tool implementation | [McpServer/Tools/HelloTool.cs](McpServer/Tools/HelloTool.cs) | `[McpServerToolType]` class with the `hello` tool that mints the server token and calls APIM |
| MCP Server image | [McpServer/Dockerfile](McpServer/Dockerfile) | Multi-stage build for the MCP Server container |
| Backend source | [Backend/](Backend/) | .NET 8 minimal API behind APIM |
| Backend controller | [Backend/Controllers/HelloController.cs](Backend/Controllers/HelloController.cs) | Reads `x-backend-user-sub` / `x-request-id`, returns Hello World JSON |
| Backend image | [Backend/Dockerfile](Backend/Dockerfile) | Multi-stage build for the backend container |
| APIM policy (XML) | [apim-policy.xml](apim-policy.xml) | Header-rewrite policy in human-readable form |
| APIM policy (deployable) | [apim-policy-jwt.json](apim-policy-jwt.json) | Full policy with `validate-jwt` + `azp` enforcement + `Authorization` strip — this is what is deployed |
| Phase 1 deploy script | [deploy-phase1.ps1](deploy-phase1.ps1) | Provisions RG, ACR, Key Vault, APIM |
| Backend deploy script | [deploy-backend.ps1](deploy-backend.ps1) | Builds, pushes, and deploys the backend container to ACI |
| Local server start | [start-mcp-local.ps1](start-mcp-local.ps1) | Sets env vars and runs the MCP Server on `http://localhost:5080/mcp` (reads `$env:MCP_LOCAL_SECRET`) |
| Local server stop | [stop-mcp-local.ps1](stop-mcp-local.ps1) | Force-stops whatever is listening on TCP 5080 |
| Token helper | [get-token.ps1](get-token.ps1) | Device-code login → copies the access token to clipboard |
| End-to-end test client | [test-client.ps1](test-client.ps1) | Device-code login → calls MCP Server (`$env:MCP_URL` selects local vs deployed) → prints decoded token + response |
| VS Code MCP config | [.vscode/mcp.json](.vscode/mcp.json) | Lets VS Code's built-in MCP client connect to the deployed server with a pasted bearer token |

---

## Production Hardening Checklist (Out of Scope for POC)

The POC focuses on the auth pattern. Before going to production, also add:

**Hosting & secrets**
- Host the MCP Server in Azure (Container Apps / AKS) instead of `dotnet run`, with the client secret stored in Key Vault and accessed via managed identity (or replace the secret with a federated credential).
- Put the backend behind a private endpoint or VNet-integrated ACA; do not expose the container IP publicly.
- Use Azure Container Apps or AKS for autoscaling, revisions, and managed certs.
- Rotate and store the server client secret with automated lifecycle management.
- Switch every hop to HTTPS.

**Per-user authorization (the user JWT is consumed at the MCP Server — these checks must replace it downstream)**

The user JWT is validated and discarded at the MCP Server (SD-2). Three enforcement layers carry authorization the rest of the way:

```
                       ┌────── Layer 1: MCP Server ──────┐
User JWT ─────────────►│ aud check, scp check,            │
(scp=access_mcp,       │ tool authz, RESOURCE authz,      │
 oid=user)             │ build x-user-sub from JWT.oid    │
                       │ Mint server token                │
                       └─────────────┬────────────────────┘
                                     │ Bearer <server token> + x-user-sub + x-correlation-id
                                     ▼
                       ┌────── Layer 2: APIM ─────────────┐
                       │ azp check, strip Authorization,  │
                       │ rename x-user-sub → x-backend-…  │
                       │ rate-limit by user header        │
                       └─────────────┬────────────────────┘
                                     │ (no Authorization)  + x-backend-user-sub + x-request-id
                                     ▼
                       ┌────── Layer 3: Backend ──────────┐
                       │ Re-check ACL for x-backend-user- │
                       │ sub. Filter result set by user.  │
                       └──────────────────────────────────┘
```

- **Tool-level authz in the MCP Server.** In every tool, read claims from `HttpContext.User` and enforce required `scp` / `roles` / `groups` *before* doing any work.
- **Resource-level authz in the MCP Server.** Bind every tool argument that names a resource (userId, tenantId, orderId, …) to a claim from the validated JWT. Never accept a caller-supplied identity through tool arguments.
- **Defense in depth at the Backend.** Treat `x-backend-user-sub` as identity input only — re-check the user against the Backend's own ACL/permission store and filter result sets by that user. Do not assume the MCP Server already filtered correctly.
- **Lock the Backend's network.** Restrict ingress to APIM only (private endpoint, NSG rules on APIM outbound IPs, or APIM mTLS). Headers are forgeable by anyone who can reach the container directly.
- **User-aware throttling at APIM.** Use `rate-limit-by-key` / `quota-by-key` keyed off `x-backend-user-sub`, not the bearer token (the bearer is the same for every user).
- **Audit logging.** Log `oid`, tool name, arguments, and decision (allow/deny) at the MCP Server; log `x-backend-user-sub` + `x-request-id` + resource accessed at the Backend. Correlate via `x-request-id` end to end.
- **Decide on SD-4 OBO** if the Backend ever needs to act *as the user* against another OAuth-protected resource (e.g., Microsoft Graph). App-only tokens cannot read user-specific data from such resources.

**Observability**
- Add Application Insights / OpenTelemetry across all three tiers and propagate `x-correlation-id` end-to-end.
- Add rate-limiting and quota policies on the APIM operation.

---

## References

- MCP Authorization Spec (2025-11-25): https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization
- Microsoft Entra OAuth 2.0 On-Behalf-Of: https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-on-behalf-of-flow
- APIM `validate-jwt` policy: https://learn.microsoft.com/en-us/azure/api-management/validate-jwt-policy
- APIM authentication overview: https://learn.microsoft.com/en-us/azure/api-management/authentication-authorization-overview
- RFC 9728 (OAuth Protected Resource Metadata)

---

## Disclaimer

THIS CODE-SAMPLE IS PROVIDED "AS IS" WITHOUT WARRANTY OF ANY KIND, EITHER EXPRESSED
  OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE IMPLIED WARRANTIES OF MERCHANTABILITY AND/OR
  FITNESS FOR A PARTICULAR PURPOSE.
  This sample is not supported under any Microsoft standard support program or service.
  The script is provided AS IS without warranty of any kind. Microsoft further disclaims all
  implied warranties including, without limitation, any implied warranties of merchantability
  or of fitness for a particular purpose. The entire risk arising out of the use or performance
  of the sample and documentation remains with you. In no event shall Microsoft, its authors,
  or anyone else involved in the creation, production, or delivery of the script be liable for
  any damages whatsoever (including, without limitation, damages for loss of business profits,
  business interruption, loss of business information, or other pecuniary loss) arising out of
  the use of or inability to use the sample or documentation, even if Microsoft has been advised
  of the possibility of such damages, rising out of the use of or inability to use the sample script,
  even if Microsoft has been advised of the possibility of such damages.
