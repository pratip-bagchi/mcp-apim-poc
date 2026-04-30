# Implementation Plan: MCP Client → MCP Server → APIM POC

**Version:** 1.1 (as-built)  
**Date:** 2026-04-30  
**Based on:** LOW_LEVEL_DESIGN.md & PROJECT_PLAN.md  
**Status:** ✅ Implementation complete — see [README.md](README.md) for the source of truth

---

## 0. As-Built Status (April 2026)

The POC has been built end-to-end. The detailed step-by-step instructions below were the original plan; the reality the team actually shipped diverges in several places. **Use this section as the cheat sheet; refer to the per-phase steps below only when you need historical context or want to redo a step from scratch.**

### What was actually deployed

| Resource | Plan | As-built |
|---|---|---|
| Resource group | `rg-mcp-poc` | `el-apim-poc` |
| Backend host | App Service `app-mcp-backend` | **Azure Container Instance** `backend-container` at `backend-mcp-poc.eastus.azurecontainer.io:8080` |
| MCP Server host | Container Instance `mcpserver-container` | **Local `dotnet run`** on `http://localhost:5080/mcp` (ACI deployment was retired) |
| MCP Server runtime | .NET 8 | **.NET 10** with `ModelContextProtocol.AspNetCore` SDK |
| MCP wire protocol | Custom MCP HTTP | **JSON-RPC 2.0 over Streamable HTTP** at `POST /mcp` |
| MCP Client | C# console / web | **PowerShell test client** ([test-client.ps1](test-client.ps1)) using device-code flow |
| APIM | `apim-mcp-poc` | `apimmcppoc4352.azure-api.net` |
| Container Registry | `mcppocacr` | `mcppocacr.azurecr.io` (kept) |
| Key Vault | One Key Vault | Two (`kvmcppoc9583`, `kvmcppoc9774`) — both have public network access **disabled** |
| MCP Server secret | Key Vault | `local-dev` credential on the MCP Server app registration (added with `az ad app credential reset --append`); read at runtime from `$env:MCP_LOCAL_SECRET` |

### How to reproduce today

The original phased plan below is preserved for reference, but the fastest path to a working environment is:

1. **Cloud resources:** [`deploy-phase1.ps1`](deploy-phase1.ps1) provisions the resource group, ACR, Key Vault, and APIM.
2. **Backend:** [`deploy-backend.ps1`](deploy-backend.ps1) builds and deploys the backend container to ACI.
3. **APIM policy:** apply [`apim-policy-jwt.json`](apim-policy-jwt.json) to the API (see Step 6 in [README.md](README.md#step-5--configure-apim)).
4. **Entra ID app registrations:** create the MCP Server resource app + MCP Client public app + `access_mcp` scope (see [README.md → Step 3](README.md#step-3--configure-entra-id) and the Phase 1.2 steps below).
5. **MCP Server secret for local dev:**
   ```powershell
   az ad app credential reset --id <serverAppId> --append --display-name "local-dev" --years 1 --query password -o tsv
   [Environment]::SetEnvironmentVariable('MCP_LOCAL_SECRET','<paste>','User')
   ```
6. **Run MCP Server locally:** [`start-mcp-local.ps1`](start-mcp-local.ps1).
7. **Test:** [`test-client.ps1`](test-client.ps1).

**Where the steps below say "deploy MCP Server to Azure":** skip those steps. The MCP Server now runs locally; production hosting is listed as future work in the README's hardening checklist.

---

## 1. Implementation Overview

This document provides **step-by-step executable instructions** for implementing the MCP POC. Each section corresponds to tasks in PROJECT_PLAN.md with detailed commands, code snippets, and verification steps.

### Prerequisites
- Azure subscription with Owner/Contributor access
- .NET 8 SDK installed
- Azure CLI installed
- Docker installed (optional, for local testing)
- Visual Studio Code or Visual Studio 2022
- Git for version control

---

## 2. Phase 1: Foundation & Setup

### Phase 1.1: Azure Resource Provisioning

#### Step 1.1.1: Create Resource Group

```powershell
$resourceGroupName = "rg-mcp-poc"
$location = "East US"

az group create `
  --name $resourceGroupName `
  --location $location

# Verify
az group show --name $resourceGroupName
```

**Output:** Capture the resource group ID for later use.

---

#### Step 1.1.2: Create Container Registry

```powershell
$registryName = "mcppocacr"  # Must be globally unique, lowercase
$resourceGroupName = "rg-mcp-poc"

az acr create `
  --resource-group $resourceGroupName `
  --name $registryName `
  --sku Basic `
  --admin-enabled true

# Get login credentials
$loginServer = az acr show `
  --resource-group $resourceGroupName `
  --name $registryName `
  --query loginServer `
  --output tsv

$username = az acr credential show `
  --resource-group $resourceGroupName `
  --name $registryName `
  --query username `
  --output tsv

$password = az acr credential show `
  --resource-group $resourceGroupName `
  --name $registryName `
  --query "passwords[0].value" `
  --output tsv

Write-Host "ACR Login Server: $loginServer"
Write-Host "ACR Username: $username"
Write-Host "ACR Password: $password (save securely)"
```

**Output:** Save ACR login server, username, and password for later use.

---

#### Step 1.1.3: Create Key Vault

```powershell
$keyVaultName = "kv-mcp-poc-$(Get-Random -Minimum 1000 -Maximum 9999)"
$resourceGroupName = "rg-mcp-poc"

az keyvault create `
  --resource-group $resourceGroupName `
  --name $keyVaultName `
  --location "East US" `
  --sku standard `
  --enable-rbac-authorization

# Get Key Vault ID
$keyVaultId = az keyvault show `
  --resource-group $resourceGroupName `
  --name $keyVaultName `
  --query id `
  --output tsv

Write-Host "Key Vault Name: $keyVaultName"
Write-Host "Key Vault ID: $keyVaultId"
```

**Output:** Save Key Vault name for storing secrets.

---

#### Step 1.1.4: Create App Service Plan & Backend

```powershell
$appServicePlanName = "asp-mcp-poc"
$appServiceName = "app-mcp-backend"
$resourceGroupName = "rg-mcp-poc"

# Create App Service Plan (B1 = Basic, low cost)
az appservice plan create `
  --name $appServicePlanName `
  --resource-group $resourceGroupName `
  --sku B1 `
  --is-linux

# Create App Service (for backend)
az webapp create `
  --resource-group $resourceGroupName `
  --plan $appServicePlanName `
  --name $appServiceName `
  --runtime "DOTNET:8"

# Get backend URL
$backendUrl = az webapp show `
  --resource-group $resourceGroupName `
  --name $appServiceName `
  --query defaultHostName `
  --output tsv

Write-Host "Backend URL: https://$backendUrl"
```

**Output:** Save backend URL (e.g., `https://app-mcp-backend.azurewebsites.net`)

---

#### Step 1.1.5: Create Azure API Management

```powershell
$apimName = "apim-mcp-poc"
$resourceGroupName = "rg-mcp-poc"
$publisherEmail = "admin@example.com"
$publisherName = "MCP POC Admin"

# Create APIM (Developer tier for POC)
az apim create `
  --name $apimName `
  --resource-group $resourceGroupName `
  --publisher-name $publisherName `
  --publisher-email $publisherEmail `
  --sku-name Developer

# Get APIM gateway URL
$apimUrl = az apim show `
  --resource-group $resourceGroupName `
  --name $apimName `
  --query gatewayUrl `
  --output tsv

Write-Host "APIM Gateway URL: $apimUrl"
```

**Output:** Save APIM URL (e.g., `https://apim-mcp-poc.azure-api.net`)

---

### Phase 1.2: Entra ID Configuration

#### Step 1.2.1: Create MCP Server App Registration

```powershell
$tenantId = az account show --query tenantId --output tsv
$mcpServerAppName = "mcp-server-poc"

# Create app registration
$mcpServerApp = az ad app create `
  --display-name $mcpServerAppName `
  --sign-in-audience AzureADMyOrg

$mcpServerAppId = $mcpServerApp.appId

Write-Host "MCP Server App ID: $mcpServerAppId"
Write-Host "Tenant ID: $tenantId"

# Create service principal
az ad sp create --id $mcpServerAppId

# Generate client secret
$clientSecretResponse = az ad app credential reset `
  --id $mcpServerAppId `
  --display-name "mcp-server-secret"

$clientSecret = $clientSecretResponse.password

Write-Host "Client Secret: $clientSecret (save securely!)"
```

**Output:** Save MCP Server App ID, Tenant ID, and Client Secret to Key Vault.

---

#### Step 1.2.2: Configure MCP Server App Permissions

```powershell
$mcpServerAppId = "[MCP_SERVER_APP_ID from previous step]"
$apimResourceId = "[APIM_RESOURCE_ID]"

# Add API permissions for APIM (if APIM is configured as resource in Entra ID)
# For this POC, we'll use client credentials flow with app-only scope

# Add API permission to call APIM (if using OAuth)
# Otherwise, use managed identity in phase 2

Write-Host "MCP Server app configured for client credentials flow"
```

---

#### Step 1.2.3: Create MCP Client App Registration

```powershell
$mcpClientAppName = "mcp-client-poc"

# Create app registration (public client)
$mcpClientApp = az ad app create `
  --display-name $mcpClientAppName `
  --sign-in-audience AzureADMyOrg `
  --public-client-redirect-uris "http://localhost:3000/callback" "http://localhost:8888"

$mcpClientAppId = $mcpClientApp.appId

Write-Host "MCP Client App ID: $mcpClientAppId"

# Create service principal
az ad sp create --id $mcpClientAppId
```

**Output:** Save MCP Client App ID.

---

#### Step 1.2.4: Grant MCP Client Permission to Call MCP Server

```powershell
$mcpClientAppId = "[MCP_CLIENT_APP_ID]"
$mcpServerAppId = "[MCP_SERVER_APP_ID]"

# Get MCP Server service principal ID
$mcpServerSpId = az ad sp show --id $mcpServerAppId --query id --output tsv

# Create API scope in MCP Server app (for clients to request)
az ad app update `
  --id $mcpServerAppId `
  --set api.oauth2PermissionScopes="[{adminConsentDescription: 'Access MCP Server', adminConsentDisplayName: 'Access MCP Server', id: '$(uuidgen)', isEnabled: true, type: 'User', userConsentDescription: 'Access MCP Server', userConsentDisplayName: 'Access MCP Server', value: 'api://mcp-server/access'}]"

# Add scope to MCP Client
$scopeId = "$(uuidgen)"
$apiScope = @"
[
  {
    "adminConsentDescription": "Access MCP Server API",
    "adminConsentDisplayName": "Access MCP Server",
    "id": "$scopeId",
    "isEnabled": true,
    "type": "User",
    "userConsentDescription": "Access MCP Server API",
    "userConsentDisplayName": "Access MCP Server",
    "value": "api://$(mcpServerAppId)/access"
  }
]
"@

# Grant admin consent (simulated - typically done in Portal)
Write-Host "Manually grant MCP Client permission to MCP Server scope in Azure Portal:"
Write-Host "1. Go to MCP Client app registration"
Write-Host "2. API Permissions -> Add permission"
Write-Host "3. Select 'My APIs' and choose MCP Server app"
Write-Host "4. Select scope 'api://mcp-server/access'"
Write-Host "5. Grant admin consent"
```

---

#### Step 1.2.5: Store Secrets in Key Vault

```powershell
$keyVaultName = "[KEY_VAULT_NAME]"
$resourceGroupName = "rg-mcp-poc"

# Store all secrets
az keyvault secret set `
  --vault-name $keyVaultName `
  --name "entra-tenant-id" `
  --value "[TENANT_ID]"

az keyvault secret set `
  --vault-name $keyVaultName `
  --name "mcp-server-app-id" `
  --value "[MCP_SERVER_APP_ID]"

az keyvault secret set `
  --vault-name $keyVaultName `
  --name "mcp-server-client-secret" `
  --value "[CLIENT_SECRET]"

az keyvault secret set `
  --vault-name $keyVaultName `
  --name "mcp-client-app-id" `
  --value "[MCP_CLIENT_APP_ID]"

az keyvault secret set `
  --vault-name $keyVaultName `
  --name "apim-subscription-key" `
  --value "[APIM_SUBSCRIPTION_KEY]"

# List stored secrets
az keyvault secret list --vault-name $keyVaultName --output table
```

---

### Phase 1.3: Backend Deployment

#### Step 1.3.1: Create Backend Project

```bash
cd ~/Projects/apim-poc
dotnet new web -n Backend
cd Backend
```

#### Step 1.3.2: Create Hello World Endpoint

Create [Backend/Controllers/HelloController.cs](Backend/Controllers/HelloController.cs):

```csharp
using Microsoft.AspNetCore.Mvc;
using System;

namespace Backend.Controllers;

[ApiController]
[Route("[controller]")]
public class HelloController : ControllerBase
{
    private readonly ILogger<HelloController> _logger;

    public HelloController(ILogger<HelloController> logger)
    {
        _logger = logger;
    }

    [HttpGet]
    public IActionResult Get()
    {
        var userSub = HttpContext.Request.Headers["x-backend-user-sub"].FirstOrDefault() ?? "anonymous";
        var requestId = HttpContext.Request.Headers["x-request-id"].FirstOrDefault() ?? "unknown";

        var response = new
        {
            message = "Hello World",
            userSub = userSub,
            requestId = requestId,
            servedBy = "apim-poc",
            timestamp = DateTime.UtcNow.ToString("o")
        };

        _logger.LogInformation("GET /hello called by {UserSub}, RequestId: {RequestId}", userSub, requestId);
        return Ok(response);
    }
}
```

#### Step 1.3.3: Test Backend Locally

```bash
cd Backend
dotnet run
# Test: curl http://localhost:5000/hello
```

#### Step 1.3.4: Deploy to App Service

```powershell
$appServiceName = "app-mcp-backend"
$resourceGroupName = "rg-mcp-poc"

# Publish
cd Backend
dotnet publish -c Release -o ./publish

# Create ZIP for deployment
Compress-Archive -Path ./publish/* -DestinationPath backend.zip

# Deploy to App Service
az webapp deployment source config-zip `
  --resource-group $resourceGroupName `
  --name $appServiceName `
  --src backend.zip

# Get backend URL
$backendUrl = az webapp show `
  --resource-group $resourceGroupName `
  --name $appServiceName `
  --query defaultHostName `
  --output tsv

Write-Host "Backend deployed to: https://$backendUrl/hello"
```

**Verification:**
```bash
curl https://app-mcp-backend.azurewebsites.net/hello
# Should return: {"message":"Hello World","userSub":"anonymous",...}
```

---

### Phase 1.4: APIM Basic Setup

#### Step 1.4.1: Create API in APIM

```powershell
$apimName = "apim-mcp-poc"
$resourceGroupName = "rg-mcp-poc"
$backendUrl = "https://app-mcp-backend.azurewebsites.net"

# Create API
az apim api create `
  --resource-group $resourceGroupName `
  --service-name $apimName `
  --api-id hello-api `
  --display-name "Hello API" `
  --path /api `
  --service-url $backendUrl `
  --protocols https

# Create operation (GET /hello)
az apim api operation create `
  --resource-group $resourceGroupName `
  --service-name $apimName `
  --api-id hello-api `
  --operation-id get-hello `
  --display-name "Get Hello" `
  --method GET `
  --url-template /hello

Write-Host "API created in APIM"
```

#### Step 1.4.2: Test APIM Routing (No Auth)

```powershell
$apimUrl = "https://apim-mcp-poc.azure-api.net"
$apimSubscriptionKey = "[APIM_SUBSCRIPTION_KEY]"

# Test (without authentication)
curl -X GET "$apimUrl/api/hello" `
  -H "Ocp-Apim-Subscription-Key: $apimSubscriptionKey"

# Should return: {"message":"Hello World","userSub":"anonymous",...}
```

---

## 3. Phase 2: MCP Server Implementation

### Phase 2.1: Project Setup

#### Step 2.1.1: Create MCP Server Project

```bash
cd ~/Projects/apim-poc
dotnet new web -n MCPServer
cd MCPServer
```

#### Step 2.1.2: Add NuGet Dependencies

```bash
dotnet add package Microsoft.Identity.Client
dotnet add package Microsoft.IdentityModel.Tokens
dotnet add package System.IdentityModel.Tokens.Jwt
dotnet add package Azure.Security.KeyVault.Secrets
dotnet add package Azure.Identity
dotnet add package Serilog
dotnet add package Serilog.AspNetCore
dotnet add package Serilog.Sinks.Console
```

#### Step 2.1.3: Create Project Structure

```bash
mkdir -p Models Services Middleware Policies
touch Models/TokenClaims.cs
touch Services/TokenValidator.cs
touch Services/APIMClient.cs
touch Middleware/BearerTokenMiddleware.cs
touch Policies/TokenPolicy.cs
```

---

### Phase 2.2: JWT Token Validation

#### Step 2.2.1: Implement TokenValidator

Create [MCPServer/Services/TokenValidator.cs](MCPServer/Services/TokenValidator.cs):

```csharp
using System;
using System.Collections.Generic;
using System.IdentityModel.Tokens.Jwt;
using System.Linq;
using System.Net.Http;
using System.Security.Claims;
using System.Threading.Tasks;
using Microsoft.IdentityModel.Tokens;
using System.Text.Json;

namespace MCPServer.Services;

public class TokenValidator
{
    private readonly string _tenantId;
    private readonly string _appId;
    private readonly string _jwksUrl;
    private readonly HttpClient _httpClient;
    private readonly ILogger<TokenValidator> _logger;
    private JsonWebKeySet? _jwksCache;
    private DateTime _jwksCacheExpiry;

    public TokenValidator(
        string tenantId,
        string appId,
        HttpClient httpClient,
        ILogger<TokenValidator> logger)
    {
        _tenantId = tenantId;
        _appId = appId;
        _httpClient = httpClient;
        _logger = logger;
        _jwksUrl = $"https://login.microsoftonline.com/{tenantId}/discovery/v2.0/keys";
        _jwksCacheExpiry = DateTime.MinValue;
    }

    /// <summary>
    /// Fetch and cache JWKS from Entra ID
    /// </summary>
    public async Task<JsonWebKeySet> GetJwksAsync()
    {
        // Return cached JWKS if not expired (24-hour TTL)
        if (_jwksCache != null && DateTime.UtcNow < _jwksCacheExpiry)
        {
            _logger.LogDebug("Using cached JWKS");
            return _jwksCache;
        }

        _logger.LogInformation("Fetching JWKS from {JwksUrl}", _jwksUrl);
        var response = await _httpClient.GetAsync(_jwksUrl);
        response.EnsureSuccessStatusCode();

        var jsonContent = await response.Content.ReadAsStringAsync();
        _jwksCache = JsonWebKeySet.Create(jsonContent);
        _jwksCacheExpiry = DateTime.UtcNow.AddHours(24);

        _logger.LogInformation("JWKS fetched and cached until {CacheExpiry}", _jwksCacheExpiry);
        return _jwksCache;
    }

    /// <summary>
    /// Validate JWT token and return claims
    /// </summary>
    public async Task<ClaimsPrincipal?> ValidateTokenAsync(string token)
    {
        try
        {
            var handler = new JwtSecurityTokenHandler();

            if (!handler.CanReadToken(token))
            {
                _logger.LogWarning("Token cannot be read");
                return null;
            }

            var jwtToken = handler.ReadJwtToken(token);
            var kid = jwtToken.Header["kid"]?.ToString();

            // Get JWKS and find matching key
            var jwks = await GetJwksAsync();
            var key = FindKey(jwks, kid);

            if (key == null)
            {
                _logger.LogWarning("Key not found in JWKS: {KeyId}", kid);
                return null;
            }

            // Verify and decode token
            var validationParameters = new TokenValidationParameters
            {
                ValidateIssuerSigningKey = true,
                IssuerSigningKey = key,
                ValidateIssuer = true,
                ValidIssuer = $"https://login.microsoftonline.com/{_tenantId}/v2.0",
                ValidateAudience = true,
                ValidAudience = $"api://{_appId}",
                ValidateLifetime = true,
                ClockSkew = TimeSpan.FromMinutes(5)
            };

            var principal = handler.ValidateToken(token, validationParameters, out SecurityToken validatedToken);

            _logger.LogInformation(
                "Token validated successfully. Subject: {Subject}, Expiry: {Expiry}",
                principal.FindFirst(ClaimTypes.NameIdentifier)?.Value,
                (validatedToken as JwtSecurityToken)?.ValidTo);

            return principal;
        }
        catch (SecurityTokenExpiredException ex)
        {
            _logger.LogWarning("Token has expired: {Message}", ex.Message);
            return null;
        }
        catch (SecurityTokenInvalidIssuerException ex)
        {
            _logger.LogWarning("Invalid token issuer: {Message}", ex.Message);
            return null;
        }
        catch (SecurityTokenInvalidAudienceException ex)
        {
            _logger.LogWarning("Invalid token audience: {Message}", ex.Message);
            return null;
        }
        catch (Exception ex)
        {
            _logger.LogError(ex, "Token validation failed");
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

---

#### Step 2.2.2: Create Token Claims Model

Create [MCPServer/Models/TokenClaims.cs](MCPServer/Models/TokenClaims.cs):

```csharp
using System.Collections.Generic;

namespace MCPServer.Models;

public class TokenClaims
{
    public string? Subject { get; set; }          // sub claim
    public string? ObjectId { get; set; }         // oid claim
    public string? Name { get; set; }             // name claim
    public string? Email { get; set; }            // email claim
    public string? AppId { get; set; }            // appid claim (for app tokens)
    public IEnumerable<string> Groups { get; set; } = new List<string>();

    public static TokenClaims FromClaimsPrincipal(System.Security.Claims.ClaimsPrincipal principal)
    {
        return new TokenClaims
        {
            Subject = principal.FindFirst("sub")?.Value,
            ObjectId = principal.FindFirst("oid")?.Value,
            Name = principal.FindFirst("name")?.Value,
            Email = principal.FindFirst("preferred_username")?.Value ?? principal.FindFirst("email")?.Value,
            AppId = principal.FindFirst("appid")?.Value,
            Groups = principal.FindAll("groups").Select(c => c.Value)
        };
    }
}
```

---

### Phase 2.3: APIM Client Integration

#### Step 2.3.1: Implement APIMClient

Create [MCPServer/Services/APIMClient.cs](MCPServer/Services/APIMClient.cs):

```csharp
using System;
using System.Net.Http;
using System.Text.Json;
using System.Threading.Tasks;
using Azure.Identity;
using Microsoft.Identity.Client;

namespace MCPServer.Services;

public class APIMClient
{
    private readonly IConfidentialClientApplication _app;
    private readonly string _apimUrl;
    private readonly HttpClient _httpClient;
    private readonly ILogger<APIMClient> _logger;

    public APIMClient(
        string clientId,
        string clientSecret,
        string tenantId,
        string apimUrl,
        HttpClient httpClient,
        ILogger<APIMClient> logger)
    {
        _app = ConfidentialClientApplicationBuilder
            .Create(clientId)
            .WithClientSecret(clientSecret)
            .WithAuthority(new Uri($"https://login.microsoftonline.com/{tenantId}"))
            .Build();

        _apimUrl = apimUrl;
        _httpClient = httpClient;
        _logger = logger;
    }

    /// <summary>
    /// Call APIM /hello endpoint with user context headers
    /// </summary>
    public async Task<JsonElement> CallHelloAsync(string userSub, string correlationId)
    {
        try
        {
            _logger.LogInformation("Acquiring token for APIM");

            // Obtain app token for APIM
            var tokenResponse = await _app.AcquireTokenForClient(
                new[] { "https://apim.azure-api.net/.default" }
            ).ExecuteAsync();

            var accessToken = tokenResponse.AccessToken;
            _logger.LogDebug("Token acquired. Expires at: {ExpiresOn}", tokenResponse.ExpiresOn);

            // Build request with server token + user context headers
            var requestUri = new Uri($"{_apimUrl.TrimEnd('/')}/api/hello");
            var request = new HttpRequestMessage(HttpMethod.Get, requestUri);
            request.Headers.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", accessToken);
            request.Headers.Add("x-user-sub", userSub);
            request.Headers.Add("x-correlation-id", correlationId);
            request.Headers.Add("x-forwarded-by", "mcp-server-v1");

            _logger.LogInformation(
                "Calling APIM {Url} for user {UserSub} with correlation {CorrelationId}",
                requestUri,
                userSub,
                correlationId);

            // Call APIM
            var response = await _httpClient.SendAsync(request);
            response.EnsureSuccessStatusCode();

            // Parse and return JSON response
            var jsonContent = await response.Content.ReadAsStringAsync();
            var result = JsonDocument.Parse(jsonContent).RootElement;

            _logger.LogInformation("APIM call succeeded. Response: {Response}", jsonContent);
            return result;
        }
        catch (MsalServiceException ex)
        {
            _logger.LogError(ex, "Token acquisition failed: {Error}", ex.Message);
            throw new InvalidOperationException($"Token acquisition failed: {ex.Message}", ex);
        }
        catch (HttpRequestException ex)
        {
            _logger.LogError(ex, "APIM call failed: {Error}", ex.Message);
            throw new InvalidOperationException($"APIM call failed: {ex.Message}", ex);
        }
    }
}
```

---

### Phase 2.4: MCP Endpoints

#### Step 2.4.1: Create MCP Controller

Create [MCPServer/Controllers/MCPController.cs](MCPServer/Controllers/MCPController.cs):

```csharp
using System;
using System.Threading.Tasks;
using Microsoft.AspNetCore.Mvc;
using MCPServer.Models;
using MCPServer.Services;

namespace MCPServer.Controllers;

[ApiController]
[Route("[controller]")]
public class MCPController : ControllerBase
{
    private readonly TokenValidator _tokenValidator;
    private readonly APIMClient _apimClient;
    private readonly ILogger<MCPController> _logger;

    public MCPController(
        TokenValidator tokenValidator,
        APIMClient apimClient,
        ILogger<MCPController> logger)
    {
        _tokenValidator = tokenValidator;
        _apimClient = apimClient;
        _logger = logger;
    }

    /// <summary>
    /// MCP Resource endpoint - returns Protected Resource Metadata on 401
    /// </summary>
    [HttpGet("/resource")]
    public async Task<IActionResult> GetResource()
    {
        _logger.LogInformation("GET /resource called");

        // Extract bearer token
        var authHeader = HttpContext.Request.Headers["Authorization"].FirstOrDefault();
        if (string.IsNullOrEmpty(authHeader) || !authHeader.StartsWith("Bearer "))
        {
            _logger.LogWarning("Missing or invalid Authorization header");
            return Unauthorized(new
            {
                error = "missing_token",
                error_description = "Authorization header with bearer token required"
            });
        }

        var token = authHeader.Substring("Bearer ".Length).Trim();

        // Validate token
        var principal = await _tokenValidator.ValidateTokenAsync(token);
        if (principal == null)
        {
            _logger.LogWarning("Token validation failed");
            return Unauthorized(new
            {
                error = "invalid_token",
                error_description = "Token validation failed"
            });
        }

        // Extract claims
        var claims = TokenClaims.FromClaimsPrincipal(principal);
        _logger.LogInformation("Token validated for user: {UserSub}", claims.Subject);

        // Call APIM
        var correlationId = HttpContext.TraceIdentifier ?? Guid.NewGuid().ToString();
        try
        {
            var apimResponse = await _apimClient.CallHelloAsync(claims.Subject!, correlationId);

            return Ok(new
            {
                success = true,
                userContext = new
                {
                    subject = claims.Subject,
                    objectId = claims.ObjectId,
                    name = claims.Name
                },
                apimResponse = apimResponse
            });
        }
        catch (Exception ex)
        {
            _logger.LogError(ex, "APIM call failed");
            return StatusCode(502, new
            {
                error = "bad_gateway",
                error_description = "Failed to call downstream service"
            });
        }
    }

    /// <summary>
    /// Health check endpoint
    /// </summary>
    [HttpGet("/health")]
    public IActionResult Health()
    {
        return Ok(new { status = "healthy" });
    }
}
```

---

### Phase 2.5: Dependency Injection & Configuration

#### Step 2.5.1: Configure Program.cs

Create/Update [MCPServer/Program.cs](MCPServer/Program.cs):

```csharp
using Serilog;
using MCPServer.Services;
using Azure.Identity;
using Azure.Security.KeyVault.Secrets;

var builder = WebApplicationBuilder.CreateBuilder(args);

// Configure Serilog
Log.Logger = new LoggerConfiguration()
    .MinimumLevel.Information()
    .WriteTo.Console(outputTemplate:
        "[{Timestamp:HH:mm:ss} {Level:u3}] {Message:lj} {Properties:j}{NewLine}{Exception}")
    .CreateLogger();

builder.Host.UseSerilog();

// Load configuration
var keyVaultUrl = builder.Configuration["KeyVault:Url"]
    ?? throw new InvalidOperationException("KeyVault:Url not configured");

var keyVaultClient = new SecretClient(new Uri(keyVaultUrl), new DefaultAzureCredential());
var tenantIdSecret = await keyVaultClient.GetSecretAsync("entra-tenant-id");
var appIdSecret = await keyVaultClient.GetSecretAsync("mcp-server-app-id");
var clientSecretSecret = await keyVaultClient.GetSecretAsync("mcp-server-client-secret");
var apimUrlSecret = await keyVaultClient.GetSecretAsync("apim-url");

var tenantId = tenantIdSecret.Value.Value;
var appId = appIdSecret.Value.Value;
var clientSecret = clientSecretSecret.Value.Value;
var apimUrl = apimUrlSecret.Value.Value;

// Add services
builder.Services.AddControllers();
builder.Services.AddHttpClient();

builder.Services.AddSingleton(new TokenValidator(
    tenantId,
    appId,
    new HttpClient(),
    Log.ForContext<TokenValidator>()));

builder.Services.AddSingleton(new APIMClient(
    appId,
    clientSecret,
    tenantId,
    apimUrl,
    new HttpClient(),
    Log.ForContext<APIMClient>()));

var app = builder.Build();

app.UseHttpsRedirection();
app.UseAuthorization();
app.MapControllers();

app.Run();
```

#### Step 2.5.2: Create appsettings.json

Create [MCPServer/appsettings.json](MCPServer/appsettings.json):

```json
{
  "KeyVault": {
    "Url": "https://[YOUR_KEYVAULT_NAME].vault.azure.net/"
  },
  "Logging": {
    "LogLevel": {
      "Default": "Information",
      "Microsoft": "Warning"
    }
  }
}
```

---

### Phase 2.6: Testing

#### Step 2.6.1: Create Unit Tests

Create project:
```bash
dotnet new xunit -n MCPServer.Tests
dotnet add MCPServer.Tests reference MCPServer
cd MCPServer.Tests
dotnet add package Moq
dotnet add package FluentAssertions
```

Create [MCPServer.Tests/TokenValidatorTests.cs](MCPServer.Tests/TokenValidatorTests.cs):

```csharp
using System;
using System.Collections.Generic;
using System.IdentityModel.Tokens.Jwt;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Threading.Tasks;
using FluentAssertions;
using Microsoft.IdentityModel.Tokens;
using Moq;
using Xunit;
using MCPServer.Services;

namespace MCPServer.Tests;

public class TokenValidatorTests
{
    private readonly string _tenantId = "00000000-0000-0000-0000-000000000001";
    private readonly string _appId = "mcp-server-app";

    [Fact]
    public async Task ValidateTokenAsync_WithValidToken_ReturnsClaimsPrincipal()
    {
        // Arrange
        var (token, _) = GenerateTestToken(_appId, _tenantId);
        var httpClient = new HttpClient();
        var logger = new Mock<ILogger<TokenValidator>>();

        var validator = new TokenValidator(_tenantId, _appId, httpClient, logger.Object);

        // Act
        var principal = await validator.ValidateTokenAsync(token);

        // Assert
        principal.Should().NotBeNull();
    }

    [Fact]
    public async Task ValidateTokenAsync_WithExpiredToken_ReturnsNull()
    {
        // Arrange
        var (token, _) = GenerateTestToken(_appId, _tenantId, expiresInSeconds: -60);
        var httpClient = new HttpClient();
        var logger = new Mock<ILogger<TokenValidator>>();

        var validator = new TokenValidator(_tenantId, _appId, httpClient, logger.Object);

        // Act
        var principal = await validator.ValidateTokenAsync(token);

        // Assert
        principal.Should().BeNull();
    }

    [Fact]
    public async Task ValidateTokenAsync_WithWrongAudience_ReturnsNull()
    {
        // Arrange
        var (token, _) = GenerateTestToken("wrong-app", _tenantId);
        var httpClient = new HttpClient();
        var logger = new Mock<ILogger<TokenValidator>>();

        var validator = new TokenValidator(_tenantId, _appId, httpClient, logger.Object);

        // Act
        var principal = await validator.ValidateTokenAsync(token);

        // Assert
        principal.Should().BeNull();
    }

    // Helper: Generate test JWT
    private (string Token, RsaSecurityKey Key) GenerateTestToken(
        string audience,
        string tenantId,
        int expiresInSeconds = 3600)
    {
        using var rsa = RSA.Create(2048);
        var key = new RsaSecurityKey(rsa);
        var credentials = new SigningCredentials(key, SecurityAlgorithms.RsaSha256);

        var token = new JwtSecurityToken(
            issuer: $"https://login.microsoftonline.com/{tenantId}/v2.0",
            audience: $"api://{audience}",
            claims: new[]
            {
                new System.Security.Claims.Claim("sub", "test-user@example.com"),
                new System.Security.Claims.Claim("oid", "00000000-0000-0000-0000-000000000099")
            },
            expires: DateTime.UtcNow.AddSeconds(expiresInSeconds),
            signingCredentials: credentials);

        var tokenHandler = new JwtSecurityTokenHandler();
        var encodedToken = tokenHandler.WriteToken(token);

        return (encodedToken, key);
    }
}
```

#### Step 2.6.2: Run Tests

```bash
cd MCPServer.Tests
dotnet test

# Output should show all tests passing
```

---

### Phase 2.7: Build & Deploy

#### Step 2.7.1: Build and Test Locally

```bash
cd MCPServer
dotnet build
dotnet run

# In another terminal:
curl http://localhost:5000/health
# Should return: {"status":"healthy"}
```

#### Step 2.7.2: Create Dockerfile

Create [MCPServer/Dockerfile](MCPServer/Dockerfile):

```dockerfile
FROM mcr.microsoft.com/dotnet/sdk:8.0 AS build
WORKDIR /src
COPY ["MCPServer.csproj", "."]
RUN dotnet restore
COPY . .
RUN dotnet build -c Release -o /app/build
RUN dotnet publish -c Release -o /app/publish

FROM mcr.microsoft.com/dotnet/aspnet:8.0
WORKDIR /app
COPY --from=build /app/publish .
ENV ASPNETCORE_URLS=http://+:8080
EXPOSE 8080
ENTRYPOINT ["dotnet", "MCPServer.dll"]
```

#### Step 2.7.3: Build Docker Image

```powershell
$acrLoginServer = "[ACR_LOGIN_SERVER]"
$acrUsername = "[ACR_USERNAME]"
$acrPassword = "[ACR_PASSWORD]"

cd MCPServer

# Build image
docker build -t mcpserver:latest .

# Tag for ACR
docker tag mcpserver:latest $acrLoginServer/mcpserver:latest

# Login to ACR
echo $acrPassword | docker login $acrLoginServer -u $acrUsername --password-stdin

# Push to ACR
docker push $acrLoginServer/mcpserver:latest

Write-Host "Image pushed to: $acrLoginServer/mcpserver:latest"
```

#### Step 2.7.4: Deploy to Container Instance

```powershell
$acrLoginServer = "[ACR_LOGIN_SERVER]"
$resourceGroupName = "rg-mcp-poc"
$containerName = "mcp-server"
$keyVaultUrl = "https://[KEY_VAULT_NAME].vault.azure.net/"

az container create `
  --resource-group $resourceGroupName `
  --name $containerName `
  --image "$acrLoginServer/mcpserver:latest" `
  --cpu 1 `
  --memory 1 `
  --registry-login-username "[ACR_USERNAME]" `
  --registry-login-password "[ACR_PASSWORD]" `
  --environment-variables KeyVault__Url="$keyVaultUrl" `
  --ports 8080 `
  --protocol TCP

# Get container IP
$containerIp = az container show `
  --resource-group $resourceGroupName `
  --name $containerName `
  --query ipAddress.ip `
  --output tsv

Write-Host "MCP Server deployed to: http://$containerIp:8080"
```

---

## 4. Phase 3: APIM Configuration & E2E Testing

### Phase 3.1: APIM JWT Validation Policy

#### Step 3.1.1: Create JWT Validation Policy

```powershell
$apimName = "apim-mcp-poc"
$resourceGroupName = "rg-mcp-poc"
$tenantId = "[TENANT_ID]"
$mcpServerAppId = "[MCP_SERVER_APP_ID]"

$policyXml = @"
<policies>
  <inbound>
    <base />
    <validate-jwt header-name="Authorization" failed-validation-error-message="Unauthorized">
      <openid-config url="https://login.microsoftonline.com/$tenantId/v2.0/.well-known/openid-configuration" />
      <audiences>
        <audience>https://apim.azure-api.net</audience>
      </audiences>
      <issuers>
        <issuer>https://login.microsoftonline.com/$tenantId/v2.0</issuer>
      </issuers>
      <required-claims>
        <claim name="appid" match="any">
          <value>$mcpServerAppId</value>
        </claim>
      </required-claims>
    </validate-jwt>
    <set-header name="x-backend-user-sub" exists-action="override">
      <value>@(context.Request.Headers.GetValueOrDefault("x-user-sub", "unknown"))</value>
    </set-header>
    <set-header name="x-request-id" exists-action="override">
      <value>@(context.RequestId)</value>
    </set-header>
  </inbound>
  <backend>
    <base />
  </backend>
  <outbound>
    <base />
  </outbound>
</policies>
"@

# Save policy to file and apply
$policyXml | Out-File -FilePath apim-policy.xml -Encoding UTF8

# Apply policy using Azure CLI
az apim api operation policy create `
  --resource-group $resourceGroupName `
  --service-name $apimName `
  --api-id hello-api `
  --operation-id get-hello `
  --policy-filepath apim-policy.xml
```

---

### Phase 3.2: E2E Integration Testing

#### Step 3.2.1: Create E2E Test Script

Create [tests/e2e-test.ps1](tests/e2e-test.ps1):

```powershell
param(
    [string]$TenantId = $env:TENANT_ID,
    [string]$MCPClientAppId = $env:MCP_CLIENT_APP_ID,
    [string]$MCPServerAppId = $env:MCP_SERVER_APP_ID,
    [string]$ClientSecret = $env:CLIENT_SECRET,
    [string]$MCPServerUrl = $env:MCP_SERVER_URL,
    [string]$APIMUrl = $env:APIM_URL
)

Write-Host "=== E2E Test Suite ===" -ForegroundColor Cyan

# Test 1: Get MCP Server token for client
Write-Host "`n[TEST 1] Obtain MCP Client token"
$tokenUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
$body = @{
    client_id = $MCPClientAppId
    scope = "api://$MCPServerAppId/access"
    grant_type = "client_credentials"
    client_secret = $ClientSecret
} | ConvertTo-Json

try {
    $tokenResponse = Invoke-WebRequest -Uri $tokenUrl -Method POST -Body $body -ContentType "application/json"
    $token = ($tokenResponse.Content | ConvertFrom-Json).access_token
    Write-Host "✓ Token obtained" -ForegroundColor Green
} catch {
    Write-Host "✗ Failed to obtain token: $_" -ForegroundColor Red
    exit 1
}

# Test 2: Call MCP Server with token
Write-Host "`n[TEST 2] Call MCP Server"
try {
    $headers = @{
        Authorization = "Bearer $token"
    }
    $mcp Response = Invoke-WebRequest -Uri "$MCPServerUrl/resource" -Headers $headers -ErrorAction Stop
    $mcpResponseBody = $mcpResponse.Content | ConvertFrom-Json
    Write-Host "✓ MCP Server responded" -ForegroundColor Green
    Write-Host "Response: $($mcpResponseBody | ConvertTo-Json)" -ForegroundColor Yellow
} catch {
    Write-Host "✗ MCP Server call failed: $_" -ForegroundColor Red
    exit 1
}

# Test 3: Verify user context in response
Write-Host "`n[TEST 3] Verify user context"
$userContext = $mcpResponseBody.userContext
if ($userContext) {
    Write-Host "✓ User context present: $($userContext | ConvertTo-Json)" -ForegroundColor Green
} else {
    Write-Host "✗ User context missing" -ForegroundColor Red
    exit 1
}

# Test 4: Verify APIM response included
Write-Host "`n[TEST 4] Verify APIM response"
$apimResponse = $mcpResponseBody.apimResponse
if ($apimResponse.message -eq "Hello World") {
    Write-Host "✓ APIM response valid: $($apimResponse | ConvertTo-Json)" -ForegroundColor Green
} else {
    Write-Host "✗ Invalid APIM response" -ForegroundColor Red
    exit 1
}

Write-Host "`n=== All Tests Passed ===" -ForegroundColor Green
```

#### Step 3.2.2: Run E2E Tests

```powershell
# Set environment variables
$env:TENANT_ID = "[TENANT_ID]"
$env:MCP_CLIENT_APP_ID = "[MCP_CLIENT_APP_ID]"
$env:MCP_SERVER_APP_ID = "[MCP_SERVER_APP_ID]"
$env:CLIENT_SECRET = "[CLIENT_SECRET]"
$env:MCP_SERVER_URL = "http://[MCP_SERVER_IP]:8080"
$env:APIM_URL = "https://[APIM_NAME].azure-api.net"

# Run tests
./tests/e2e-test.ps1
```

---

### Phase 3.3: Security Validation

#### Step 3.3.1: Test Invalid Token Scenarios

```powershell
$mcpServerUrl = "http://[MCP_SERVER_IP]:8080"

# Test 1: Missing token
Write-Host "Testing missing token..."
$response = Invoke-WebRequest -Uri "$mcpServerUrl/resource" -ErrorAction SilentlyContinue
# Expected: 401 Unauthorized

# Test 2: Invalid token
Write-Host "Testing invalid token..."
$headers = @{ Authorization = "Bearer invalid.token.here" }
$response = Invoke-WebRequest -Uri "$mcpServerUrl/resource" -Headers $headers -ErrorAction SilentlyContinue
# Expected: 401 Unauthorized

# Test 3: Expired token
# (Generate token with past expiry, then test)
```

---

### Phase 3.4: Documentation

#### Step 3.4.1: Create Operational Runbook

Create [docs/OPERATIONAL_RUNBOOK.md](docs/OPERATIONAL_RUNBOOK.md):

```markdown
# Operational Runbook: MCP POC

## Deployment Overview
- MCP Server: Container Instance (or App Service)
- Backend: App Service
- APIM: Azure API Management
- Auth: Microsoft Entra ID

## Monitoring
- Check MCP Server health: GET /health
- Check backend health: GET /hello (direct)
- Check APIM metrics in Portal

## Troubleshooting

### MCP Server returns 401
- Verify token is from correct Entra ID tenant
- Verify token audience matches MCP Server app ID
- Check JWKS cache (should refresh every 24h)

### APIM call fails
- Verify MCP Server app has permission to call APIM
- Verify APIM JWT policy is correctly configured
- Check APIM logs in Portal

### Backend doesn't receive user context
- Verify x-user-sub header is set by MCP Server
- Verify APIM policy forwards headers to backend
- Check APIM policy XML syntax
```

---

## 5. Deployment Checklist

### Pre-Deployment
- [ ] All Azure resources created
- [ ] Entra ID app registrations configured
- [ ] Secrets stored in Key Vault
- [ ] Backend deployed and tested
- [ ] MCP Server built and pushed to ACR
- [ ] APIM policies configured
- [ ] E2E test script ready

### Deployment Steps
1. [ ] Deploy MCP Server container
2. [ ] Verify MCP Server health endpoint
3. [ ] Deploy APIM policies
4. [ ] Run E2E tests
5. [ ] Run security validation tests
6. [ ] Document final endpoints and credentials

### Post-Deployment
- [ ] Monitor MCP Server logs
- [ ] Monitor APIM metrics
- [ ] Document any issues encountered
- [ ] Update operational runbooks
- [ ] Conduct team walkthrough

---

## 6. Configuration Reference

### Environment Variables
```
TENANT_ID=[Entra ID Tenant ID]
MCP_SERVER_APP_ID=[MCP Server App ID]
MCP_SERVER_CLIENT_SECRET=[Client Secret from Key Vault]
MCP_CLIENT_APP_ID=[MCP Client App ID]
APIM_URL=https://[apim-name].azure-api.net
BACKEND_URL=https://[app-name].azurewebsites.net
KEY_VAULT_URL=https://[kv-name].vault.azure.net/
```

### Key Vault Secrets
- `entra-tenant-id`
- `mcp-server-app-id`
- `mcp-server-client-secret`
- `mcp-client-app-id`
- `apim-url`
- `backend-url`

---

**End of Implementation Plan**

Next: Begin Phase 1 with Azure resource provisioning.
