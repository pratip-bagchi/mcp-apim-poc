# Token-only helper: device-code login -> copies access token to clipboard.
# Use before connecting from VS Code or MCP Inspector.
$ErrorActionPreference = 'Stop'
$tenantId    = 'af578b08-1cd5-49e8-bf7d-100309147a60'
$clientAppId = '8f2f87f2-189f-4bc4-8410-dae861cc6ce6'
$serverAppId = 'e511c3e0-c88c-4307-ac0c-27c67049b9ba'
$scope       = "api://$serverAppId/access_mcp"

$dc = Invoke-RestMethod -Method POST `
    -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/devicecode" `
    -Body @{ client_id = $clientAppId; scope = "$scope offline_access openid profile" }

Write-Host $dc.message -ForegroundColor Yellow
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
        $r = Invoke-RestMethod -Method POST `
            -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token" `
            -Body $tokenBody -ErrorAction Stop
        $accessToken = $r.access_token
        break
    } catch {
        $e = $_.ErrorDetails.Message | ConvertFrom-Json -ErrorAction SilentlyContinue
        if ($e.error -eq 'authorization_pending') { continue }
        if ($e.error -eq 'slow_down')             { Start-Sleep 2; continue }
        throw "Token error: $($e.error) - $($e.error_description)"
    }
}
if (-not $accessToken) { throw "Timed out waiting for sign-in." }

Set-Clipboard -Value $accessToken
Write-Host "[OK] Access token copied to clipboard. Paste it into VS Code / Inspector." -ForegroundColor Green
