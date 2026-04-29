using System.Net.Http.Headers;
using System.Security.Claims;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.Identity.Client;
using Microsoft.IdentityModel.Tokens;

var builder = WebApplication.CreateBuilder(args);

// Configuration (env vars take precedence in container)
var tenantId = builder.Configuration["AzureAd:TenantId"] ?? throw new InvalidOperationException("AzureAd:TenantId required");
var serverAppId = builder.Configuration["AzureAd:ServerAppId"] ?? throw new InvalidOperationException("AzureAd:ServerAppId required");
var serverAppSecret = builder.Configuration["AzureAd:ServerAppSecret"] ?? throw new InvalidOperationException("AzureAd:ServerAppSecret required");
var apimGatewayUrl = builder.Configuration["Apim:GatewayUrl"] ?? throw new InvalidOperationException("Apim:GatewayUrl required");
var apimScope = builder.Configuration["Apim:Scope"] ?? $"api://{serverAppId}/.default";

// JWT Bearer authentication: validate tokens issued for THIS server (audience binding)
builder.Services
    .AddAuthentication(JwtBearerDefaults.AuthenticationScheme)
    .AddJwtBearer(options =>
    {
        options.Authority = $"https://login.microsoftonline.com/{tenantId}/v2.0";
        options.TokenValidationParameters = new TokenValidationParameters
        {
            ValidateIssuer = true,
            ValidIssuer = $"https://login.microsoftonline.com/{tenantId}/v2.0",
            ValidateAudience = true,
            // SD-1: token MUST be audience-bound to MCP server
            ValidAudiences = new[] { serverAppId, $"api://{serverAppId}" },
            ValidateLifetime = true,
            ClockSkew = TimeSpan.FromMinutes(2)
        };

        // SD-1: emit RFC 9728 Protected Resource Metadata hint via WWW-Authenticate on 401
        options.Events = new JwtBearerEvents
        {
            OnChallenge = ctx =>
            {
                ctx.HandleResponse();
                ctx.Response.StatusCode = 401;
                ctx.Response.Headers["WWW-Authenticate"] =
                    $"Bearer realm=\"mcp-server\", " +
                    $"authorization_uri=\"https://login.microsoftonline.com/{tenantId}/v2.0\", " +
                    $"resource=\"api://{serverAppId}\", " +
                    $"scope=\"api://{serverAppId}/access_mcp\"";
                return Task.CompletedTask;
            }
        };
    });

builder.Services.AddAuthorization();
builder.Services.AddHttpClient("apim");
builder.Services.AddSingleton<IConfidentialClientApplication>(_ =>
    ConfidentialClientApplicationBuilder.Create(serverAppId)
        .WithClientSecret(serverAppSecret)
        .WithAuthority($"https://login.microsoftonline.com/{tenantId}")
        .Build());

builder.Logging.ClearProviders();
builder.Logging.AddConsole();

var app = builder.Build();

app.UseAuthentication();
app.UseAuthorization();

// Health endpoint - no auth required
app.MapGet("/health", () => Results.Ok(new { status = "healthy", service = "mcp-server" }));

// Protected MCP-style tool endpoint that calls APIM downstream
app.MapPost("/mcp/tools/hello", async (HttpContext ctx,
    IHttpClientFactory httpFactory,
    IConfidentialClientApplication cca,
    ILogger<Program> log) =>
{
    // SD-3 step 1: validate user token (already done by JwtBearer middleware)
    // SD-3 step 2: extract user identity claims (sub/oid)
    var user = ctx.User;
    var userSub = user.FindFirstValue("sub")
                  ?? user.FindFirstValue(ClaimTypes.NameIdentifier)
                  ?? "unknown";
    var userOid = user.FindFirstValue("oid")
                  ?? user.FindFirstValue("http://schemas.microsoft.com/identity/claims/objectidentifier")
                  ?? userSub;
    var correlationId = Guid.NewGuid().ToString();

    log.LogInformation("MCP tool invoked. user_oid={Oid} corr={Corr}", userOid, correlationId);

    // SD-3 step 3: acquire SERVER token for downstream APIM via client_credentials.
    // SD-2: do NOT forward the original client bearer token.
    var apimToken = await cca.AcquireTokenForClient(new[] { apimScope }).ExecuteAsync();

    // SD-3 step 4: call APIM with server token + minimum explicit user context headers
    var http = httpFactory.CreateClient("apim");
    using var req = new HttpRequestMessage(HttpMethod.Get, $"{apimGatewayUrl.TrimEnd('/')}/api/hello");
    req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", apimToken.AccessToken);
    req.Headers.Add("x-user-sub", userOid);
    req.Headers.Add("x-correlation-id", correlationId);
    req.Headers.Add("x-request-id", correlationId);

    var resp = await http.SendAsync(req);
    var body = await resp.Content.ReadAsStringAsync();

    return Results.Content(
        content: body,
        contentType: resp.Content.Headers.ContentType?.ToString() ?? "application/json",
        statusCode: (int)resp.StatusCode);
}).RequireAuthorization();

// Echo who am I (for debugging)
app.MapGet("/whoami", (HttpContext ctx) =>
{
    var claims = ctx.User.Claims.Select(c => new { c.Type, c.Value }).ToArray();
    return Results.Ok(new
    {
        authenticated = ctx.User.Identity?.IsAuthenticated ?? false,
        claims
    });
}).RequireAuthorization();

app.Run();
