# Test client for MCP POC end-to-end flow (device-code flow)
# 1. User signs in via device code -> obtains audience-bound token for MCP Server
# 2. POSTs to MCP Server which then calls APIM with its own server-credential token

$ErrorActionPreference = 'Stop'

$tenantId      = 'af578b08-1cd5-49e8-bf7d-100309147a60'
$clientAppId   = '8f2f87f2-189f-4bc4-8410-dae861cc6ce6'
$serverAppId   = 'e511c3e0-c88c-4307-ac0c-27c67049b9ba'
$scope         = "api://$serverAppId/access_mcp"
$mcpServerUrl  = 'http://mcpserver-mcp-poc.eastus.azurecontainer.io:8080/mcp/tools/hello'

Write-Host "=== Step 1: Device Code Authentication ===" -ForegroundColor Cyan
$dcBody = @{
    client_id = $clientAppId
    scope     = "$scope offline_access openid profile"
}
$dc = Invoke-RestMethod -Method POST `
    -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/devicecode" `
    -Body $dcBody

Write-Host $dc.message -ForegroundColor Yellow
Write-Host ""
Write-Host "Waiting for sign-in..."

$tokenBody = @{
    grant_type  = 'urn:ietf:params:oauth:grant-type:device_code'
    client_id   = $clientAppId
    device_code = $dc.device_code
}

$accessToken = $null
$deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds ([int]$dc.interval)
    try {
        $tokenResp = Invoke-RestMethod -Method POST `
            -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token" `
            -Body $tokenBody -ErrorAction Stop
        $accessToken = $tokenResp.access_token
        break
    } catch {
        $errBody = $_.ErrorDetails.Message | ConvertFrom-Json -ErrorAction SilentlyContinue
        if ($errBody.error -eq 'authorization_pending') { continue }
        if ($errBody.error -eq 'slow_down')             { Start-Sleep -Seconds 2; continue }
        throw "Token error: $($errBody.error) - $($errBody.error_description)"
    }
}

if (-not $accessToken) { throw "Timed out waiting for sign-in." }

Write-Host "[OK] Got user access token (audience: $serverAppId)" -ForegroundColor Green

# Decode JWT payload (debug)
$parts = $accessToken.Split('.')
$pad = '=' * (4 - ($parts[1].Length % 4) % 4)
$payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($parts[1] + $pad).Replace('-','+').Replace('_','/'))) | ConvertFrom-Json
Write-Host ("    aud={0}  iss={1}  oid={2}  scp={3}" -f $payload.aud, $payload.iss, $payload.oid, $payload.scp)

Write-Host ""
Write-Host "=== Step 2: Call MCP Server /mcp/tools/hello ===" -ForegroundColor Cyan
$correlationId = [guid]::NewGuid().ToString()
$resp = Invoke-RestMethod -Method POST -Uri $mcpServerUrl `
    -Headers @{ Authorization = "Bearer $accessToken"; 'x-correlation-id' = $correlationId } `
    -ContentType 'application/json' -Body '{}'

Write-Host "[OK] MCP Server response:" -ForegroundColor Green
$resp | ConvertTo-Json -Depth 5
