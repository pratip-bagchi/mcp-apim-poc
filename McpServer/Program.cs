using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.Identity.Client;
using Microsoft.IdentityModel.Tokens;

var builder = WebApplication.CreateBuilder(args);

// Configuration (env vars take precedence in container)
var tenantId        = builder.Configuration["AzureAd:TenantId"]        ?? throw new InvalidOperationException("AzureAd:TenantId required");
var serverAppId     = builder.Configuration["AzureAd:ServerAppId"]     ?? throw new InvalidOperationException("AzureAd:ServerAppId required");
var serverAppSecret = builder.Configuration["AzureAd:ServerAppSecret"] ?? throw new InvalidOperationException("AzureAd:ServerAppSecret required");
_                   = builder.Configuration["Apim:GatewayUrl"]         ?? throw new InvalidOperationException("Apim:GatewayUrl required");

// SD-1: validate inbound user JWT, audience-bound to THIS MCP server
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
            ValidAudiences    = new[] { serverAppId, $"api://{serverAppId}" },
            ValidateLifetime  = true,
            ClockSkew         = TimeSpan.FromMinutes(2)
        };

        // RFC 9728 Protected Resource Metadata hint via WWW-Authenticate on 401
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
builder.Services.AddHttpContextAccessor();
builder.Services.AddHttpClient("apim");

builder.Services.AddSingleton<IConfidentialClientApplication>(_ =>
    ConfidentialClientApplicationBuilder.Create(serverAppId)
        .WithClientSecret(serverAppSecret)
        .WithAuthority($"https://login.microsoftonline.com/{tenantId}")
        .Build());

// Register the official MCP server with HTTP (Streamable) transport.
// Stateless mode = each JSON-RPC request is independent; no per-session state required.
// WithToolsFromAssembly() discovers every [McpServerToolType] / [McpServerTool] in this assembly.
builder.Services
    .AddMcpServer()
    .WithHttpTransport(opts => opts.Stateless = true)
    .WithToolsFromAssembly();

builder.Logging.ClearProviders();
builder.Logging.AddConsole();

var app = builder.Build();

app.UseAuthentication();
app.UseAuthorization();

// Health endpoint - no auth required
app.MapGet("/health", () => Results.Ok(new { status = "healthy", service = "mcp-server" }));

// Mount the MCP JSON-RPC 2.0 endpoint at /mcp and require a valid bearer token.
// The SDK handles initialize / tools/list / tools/call / notifications/* internally.
app.MapMcp("/mcp").RequireAuthorization();

app.Run();
