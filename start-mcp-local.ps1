# Starts the MCP Server locally on http://localhost:5080
# Reads the client secret from $env:MCP_LOCAL_SECRET (set once per shell, do NOT commit).
$ErrorActionPreference = 'Stop'

if (-not $env:MCP_LOCAL_SECRET) {
    Write-Host "Set the local-dev client secret first, e.g.:" -ForegroundColor Yellow
    Write-Host '  $env:MCP_LOCAL_SECRET = "<paste the secret minted by `az ad app credential reset --append`>"' -ForegroundColor Yellow
    throw "MCP_LOCAL_SECRET environment variable is not set."
}

# Stop any previous instance bound to 5080 so re-running this is idempotent.
$existing = Get-NetTCPConnection -LocalPort 5080 -State Listen -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host "Port 5080 is in use by PID $($existing.OwningProcess) — stopping it." -ForegroundColor DarkYellow
    Stop-Process -Id $existing.OwningProcess -Force
    Start-Sleep -Milliseconds 500
}

$env:ASPNETCORE_URLS         = 'http://localhost:5080'
$env:AzureAd__TenantId       = 'af578b08-1cd5-49e8-bf7d-100309147a60'
$env:AzureAd__ServerAppId    = 'e511c3e0-c88c-4307-ac0c-27c67049b9ba'
$env:AzureAd__ServerAppSecret= $env:MCP_LOCAL_SECRET
$env:Apim__GatewayUrl        = 'https://apimmcppoc4352.azure-api.net'
$env:Apim__Scope             = 'api://e511c3e0-c88c-4307-ac0c-27c67049b9ba/.default'

Write-Host "Starting MCP server on http://localhost:5080/mcp ..." -ForegroundColor Cyan
Write-Host "Press Ctrl+C to stop, or run .\stop-mcp-local.ps1 from another window." -ForegroundColor DarkGray
dotnet run --project .\McpServer\McpServer.csproj --no-launch-profile
