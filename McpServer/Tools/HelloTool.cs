using System.ComponentModel;
using System.Net.Http.Headers;
using System.Security.Claims;
using Microsoft.Identity.Client;
using ModelContextProtocol.Server;

namespace McpServer.Tools;

[McpServerToolType]
public class HelloTool
{
    private readonly IHttpContextAccessor _httpContextAccessor;
    private readonly IConfidentialClientApplication _cca;
    private readonly IHttpClientFactory _httpFactory;
    private readonly IConfiguration _config;
    private readonly ILogger<HelloTool> _log;

    public HelloTool(
        IHttpContextAccessor httpContextAccessor,
        IConfidentialClientApplication cca,
        IHttpClientFactory httpFactory,
        IConfiguration config,
        ILogger<HelloTool> log)
    {
        _httpContextAccessor = httpContextAccessor;
        _cca = cca;
        _httpFactory = httpFactory;
        _config = config;
        _log = log;
    }

    [McpServerTool(Name = "hello"), Description("Returns Hello World from the backend with the caller's user context.")]
    public async Task<string> HelloAsync(CancellationToken ct = default)
    {
        // SD-3 step 2: extract user identity claims that the JWT bearer middleware already validated
        var user = _httpContextAccessor.HttpContext?.User
                   ?? throw new InvalidOperationException("No HttpContext on MCP tool invocation.");

        var userOid = user.FindFirstValue("oid")
                      ?? user.FindFirstValue("http://schemas.microsoft.com/identity/claims/objectidentifier")
                      ?? user.FindFirstValue("sub")
                      ?? user.FindFirstValue(ClaimTypes.NameIdentifier)
                      ?? "unknown";

        var correlationId = Guid.NewGuid().ToString();
        _log.LogInformation("MCP tool 'hello' invoked. user_oid={Oid} corr={Corr}", userOid, correlationId);

        var serverAppId    = _config["AzureAd:ServerAppId"] ?? throw new InvalidOperationException("AzureAd:ServerAppId required");
        var apimGatewayUrl = _config["Apim:GatewayUrl"]      ?? throw new InvalidOperationException("Apim:GatewayUrl required");
        var apimScope      = _config["Apim:Scope"] ?? $"api://{serverAppId}/.default";

        // SD-3 step 3: acquire SERVER token for downstream APIM via client_credentials.
        // SD-2: do NOT forward the original client bearer token.
        var apimToken = await _cca.AcquireTokenForClient(new[] { apimScope }).ExecuteAsync(ct);

        // SD-3 step 4: call APIM with server token + minimum explicit user context headers
        var http = _httpFactory.CreateClient("apim");
        using var req = new HttpRequestMessage(HttpMethod.Get, $"{apimGatewayUrl.TrimEnd('/')}/api/hello");
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", apimToken.AccessToken);
        req.Headers.Add("x-user-sub", userOid);
        req.Headers.Add("x-correlation-id", correlationId);
        req.Headers.Add("x-request-id", correlationId);

        using var resp = await http.SendAsync(req, ct);
        var body = await resp.Content.ReadAsStringAsync(ct);

        if (!resp.IsSuccessStatusCode)
        {
            throw new InvalidOperationException(
                $"Downstream APIM call failed with HTTP {(int)resp.StatusCode}: {body}");
        }

        return body;
    }
}
