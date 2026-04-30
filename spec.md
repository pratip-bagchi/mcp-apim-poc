# Spec: POC — MCP Client → MCP Server → APIM “Hello World” API
**Version:** 0.2 (as-built)  
**Status:** ✅ Implemented and verified end-to-end  
**Owner:** Cloud & AI Architecture  
**Last Updated:** 2026-04-30

---

## 0. As-Built Status (April 2026)

This spec was authored in April 2026 to drive the POC. The POC has since been built and verified end-to-end. Differences between the original design intent and the as-built system:

| Topic | Spec intent | As-built |
|---|---|---|
| MCP Server hosting | Public HTTP service on Azure | **Local `dotnet run`** on `http://localhost:5080/mcp` (the original ACI deployment was retired — see [README.md](README.md#local-development)) |
| Backend hosting | HTTP service behind APIM | Azure Container Instance `backend-mcp-poc.eastus.azurecontainer.io` (kept) |
| APIM | Developer-tier APIM | `apimmcppoc4352.azure-api.net` (kept) |
| Resource group | `rg-mcp-poc` (proposed) | `el-apim-poc` (actual) |
| MCP Server runtime | .NET (unspecified) | **.NET 10**, ASP.NET Core, official `ModelContextProtocol.AspNetCore` SDK |
| MCP wire protocol | "MCP-compliant HTTP" | **JSON-RPC 2.0 over Streamable HTTP** at `POST /mcp` |
| Client auth | Authorization Code + PKCE | **Device-code flow** (PowerShell test client; works in headless and CI) |
| MCP Server credential | Client credentials or managed identity | Confidential client (MSAL `IConfidentialClientApplication` with client secret); secret stored as `MCP_LOCAL_SECRET` env var (added via `az ad app credential reset --append`) |

All **normative security decisions (SD-1 through SD-4) below are honored as written.** The as-built path uses Pattern A (validated user token at MCP Server + server credential to APIM + explicit user-context headers).

---

## 1. Objective

Build a **minimal proof of concept** that demonstrates:

1. An **MCP client** calling an **OAuth-protected MCP server**
2. The MCP server invoking an **Azure API Management (APIM)** API
3. The APIM API returning a simple **"Hello World"** response
4. The design clearly showing **how authentication and authorization are handled safely**
5. The design explicitly documenting **token passthrough best practices**, including what **not** to do

This POC is intentionally simple in functional behavior so the focus stays on:
- MCP authorization flow
- token audience boundaries
- downstream API protection patterns
- safe user-context propagation

---

## 2. Problem Statement

In an MCP architecture, the MCP client obtains an access token **for the MCP server**, not for arbitrary downstream APIs. MCP now explicitly classifies the MCP server as an **OAuth resource server** and requires clients to use **Protected Resource Metadata** and authorization server discovery. MCP also requires **resource indicators / audience binding** so tokens are issued for the intended resource and are not misused elsewhere. [1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)[2](https://www.youtube.com/watch?v=S2uYPgxBbMw)

Because of this, a common anti-pattern emerges:

> **Anti-pattern:** The MCP server receives a user token intended for itself and simply forwards that same bearer token to a downstream API such as APIM.

This is unsafe because:
- the token audience may be the MCP server, not APIM
- downstream token use becomes ambiguous
- it can create token mis-redemption / confused-deputy style risks
- MCP’s security model is explicitly moving toward resource-bound tokens and stronger audience handling. [1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)[4](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-on-behalf-of-flow)

---

## 3. Scope

### In Scope
- One MCP client
- One HTTP-based MCP server
- One APIM API operation: `GET /hello`
- Entra ID / OAuth 2.1-based authentication
- Documented authorization pattern
- Safe downstream call pattern
- Basic traceability / observability

### Out of Scope
- Multi-tenant routing
- Complex business authorization
- Full production hardening
- External user federation
- Multiple downstream APIs
- Fine-grained policy engine integration (OPA, Cedar, etc.)

---

## 4. Non-Goals

This POC does **not** aim to:
- demonstrate every MCP capability
- build a production-ready authorization fabric
- implement full delegated downstream authorization in phase 1
- prove raw token passthrough as an endorsed design

---

## 5. Success Criteria

The POC is successful when:

1. A user signs in through the MCP client and the client gets a token **for the MCP server**. [1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)[2](https://www.youtube.com/watch?v=S2uYPgxBbMw)
2. The MCP server validates the incoming token and extracts user identity (for example `sub`, `oid`, or equivalent claims). [1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)[5](https://learn.microsoft.com/en-us/azure/api-management/validate-jwt-policy)
3. The MCP server calls APIM successfully.
4. APIM accepts the MCP server’s call using a **server-to-server token** (recommended default for this POC). APIM supports securing the client→gateway and gateway→backend paths independently. [3](https://learn.microsoft.com/en-us/azure/api-management/authentication-authorization-overview)[6](https://learn.microsoft.com/en-us/azure/api-management/authentication-managed-identity-policy)
5. The “Hello World” API returns a response that includes the **resolved user context** (for example, user subject or a safe correlation field) without requiring the original MCP client token to be forwarded downstream.
6. The design documentation clearly shows why **raw token passthrough is not the default recommendation**.
7. An optional future design path for **OBO / delegated downstream access** is documented. The Microsoft identity platform’s OBO flow is the standard way for a middle-tier API to obtain a new downstream token on behalf of a user. [4](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-on-behalf-of-flow)[7](https://learn.microsoft.com/en-us/entra/identity-platform/scenario-web-api-call-api-app-configuration)

---

## 6. Architecture Overview

### 6.1 Components

- **MCP Client**
  - Initiates MCP requests
  - Performs OAuth flow when challenged
  - Sends bearer token to MCP server

- **MCP Server**
  - Protected OAuth resource server in MCP terms
  - Validates user token
  - Extracts user identity and authorization context
  - Calls APIM using its **own** credentials by default

- **Microsoft Entra ID**
  - Issues token for MCP server
  - Optionally issues token for APIM in future OBO variant

- **Azure API Management**
  - Exposes `GET /hello`
  - Validates inbound token if required
  - Optionally injects headers / claims to backend
  - Can authenticate to backend independently using managed identity if needed. APIM provides policies for JWT validation, managed identity authentication, and header injection. [5](https://learn.microsoft.com/en-us/azure/api-management/validate-jwt-policy)[6](https://learn.microsoft.com/en-us/azure/api-management/authentication-managed-identity-policy)[8](https://learn.microsoft.com/en-us/azure/api-management/set-header-policy)

- **Hello World Backend**
  - Minimal HTTP endpoint behind APIM
  - Returns a static message plus selected identity context

---

## 7. Normative Security Decisions

### SD-1 — MCP token audience
The MCP client MUST request and present a token intended for the **MCP server**, not for APIM. MCP’s authorization model treats the MCP server as the protected resource and requires discovery and resource-aware authorization. [1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)[2](https://www.youtube.com/watch?v=S2uYPgxBbMw)

### SD-2 — No raw downstream token passthrough in Phase 1
The MCP server MUST NOT forward the original client bearer token directly to APIM in the default POC design.

**Rationale:** MCP is moving toward explicit resource-bound authorization using resource indicators, and the standard downstream delegation mechanism is to obtain a new token for the downstream resource (for example OBO), not to reuse the original token against another API. [1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)[4](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-on-behalf-of-flow)

### SD-3 — Recommended default pattern
The MCP server SHOULD:
1. validate the user token,
2. derive user identity and authorization context,
3. call APIM using the MCP server’s own credential (client credentials or managed identity),
4. pass only the minimum explicit user context needed (for example `x-user-sub`, `x-user-role`, `x-correlation-id`) rather than the original bearer token.

APIM can then validate the MCP server’s token and forward selected headers to the backend using policy. [6](https://learn.microsoft.com/en-us/azure/api-management/authentication-managed-identity-policy)[8](https://learn.microsoft.com/en-us/azure/api-management/set-header-policy)

### SD-4 — Optional future delegated pattern
If APIM or the backend must enforce user-delegated authorization directly, the future design MAY use the **OAuth 2.0 On-Behalf-Of (OBO)** flow so the middle tier obtains a **new token** for the downstream API on behalf of the user. OBO is the recommended delegated mechanism for a web API calling another web API. [4](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-on-behalf-of-flow)[7](https://learn.microsoft.com/en-us/entra/identity-platform/scenario-web-api-call-api-app-configuration)

---

## 8. Chosen POC Pattern

### Pattern A — Recommended for this POC
**Validated user token at MCP server + server credential to APIM + explicit user context headers**

This is the selected POC pattern because it is:
- simple
- easy to explain
- aligned with MCP resource-server semantics
- aligned with APIM’s independent client→gateway and gateway→backend auth capabilities. [3](https://learn.microsoft.com/en-us/azure/api-management/authentication-authorization-overview)[1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)

### Why not raw token passthrough?
Because the token presented by the MCP client is for the MCP server, and MCP now explicitly emphasizes resource-bound tokens and authorization discovery to prevent token misuse. [1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)

### Why not OBO in phase 1?
OBO is correct when downstream APIs need user-delegated tokens, but it introduces more moving parts than are necessary for a “Hello World” POC. It will be documented as a phase 2 extension. [4](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-on-behalf-of-flow)[7](https://learn.microsoft.com/en-us/entra/identity-platform/scenario-web-api-call-api-app-configuration)

---

## 9. End-to-End Request Flow

### 9.1 MCP Authorization Flow
1. MCP client calls MCP server without valid auth
2. MCP server returns `401 Unauthorized` and indicates authorization metadata / discovery information
3. MCP client discovers the authorization server and performs OAuth flow
4. MCP client retries with bearer token for the MCP server
5. MCP server validates token and processes request

This follows MCP’s HTTP authorization model using Protected Resource Metadata and authorization server metadata discovery. [1](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization)[2](https://www.youtube.com/watch?v=S2uYPgxBbMw)

### 9.2 Downstream Call Flow (Chosen POC Pattern)
1. MCP server extracts `sub` (or equivalent user id)
2. MCP server decides authorization context (for this POC: allow access to `/hello`)
3. MCP server obtains or uses an app token / managed identity token for APIM
4. MCP server calls APIM `GET /hello`
5. MCP server includes:
   - `Authorization: Bearer <server-token-for-apim>`
   - `x-user-sub: <user-sub>`
   - `x-correlation-id: <guid>`
6. APIM validates the MCP server token
7. APIM forwards allowed headers to backend
8. Backend returns:
   ```json
   {
     "message": "Hello World",
     "userSub": "<user-sub>",
     "servedBy": "apim-poc"
   }