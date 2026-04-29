# Deploy Backend to Azure Container Instance
# Uses ACR Build instead of local Docker (no Docker installation required)

param(
    [string]$ResourceGroupName = "el-apim-poc",
    [string]$ACRName = "mcppocacr",
    [string]$ContainerName = "backend-container"
)

Write-Host "`n=== Backend Deployment to Container Instance (ACR Build) ===" -ForegroundColor Cyan

# Get current directory (root of repo)
$currentDir = Get-Location
Write-Host "Working from: $currentDir" -ForegroundColor Yellow

# 1. Get ACR info
Write-Host "`n[1/4] Getting ACR information..." -ForegroundColor Yellow
$acrLoginServer = az acr show --resource-group $ResourceGroupName --name $ACRName --query loginServer -o tsv
$acrUsername = az acr credential show --resource-group $ResourceGroupName --name $ACRName --query username -o tsv
$acrPassword = az acr credential show --resource-group $ResourceGroupName --name $ACRName --query "passwords[0].value" -o tsv
Write-Host "OK - ACR Server: $acrLoginServer" -ForegroundColor Green

# 2. Build image using ACR Build
Write-Host "`n[2/4] Building image using ACR Build (in Azure)..." -ForegroundColor Yellow
Write-Host "  Source: ./Backend/" -ForegroundColor Cyan
Write-Host "  Image: $acrLoginServer/backend:latest" -ForegroundColor Cyan
az acr build --registry $ACRName --image backend:latest "./Backend" 2>&1 | Select-String -Pattern "(Successfully|Build complete|Step)" | Select-Object -Last 10
Write-Host "OK - Image built successfully" -ForegroundColor Green

# 3. Deploy to Container Instance
Write-Host "`n[3/4] Deploying to Container Instance..." -ForegroundColor Yellow
az container create `
    --resource-group $ResourceGroupName `
    --name $ContainerName `
    --image "$acrLoginServer/backend:latest" `
    --cpu 1 `
    --memory 1 `
    --os-type Linux `
    --ip-address Public `
    --registry-login-server $acrLoginServer `
    --registry-username $acrUsername `
    --registry-password $acrPassword `
    --ports 8080 `
    --protocol TCP `
    --environment-variables `
        ASPNETCORE_ENVIRONMENT="Production"

Write-Host "OK - Container deployment initiated" -ForegroundColor Green

# 4. Get container details (with retry for IP assignment)
Write-Host "`n[4/4] Getting container details..." -ForegroundColor Yellow
$maxRetries = 12
$retryCount = 0
$containerIp = ""

while ($retryCount -lt $maxRetries -and [string]::IsNullOrEmpty($containerIp)) {
    $containerIp = az container show --resource-group $ResourceGroupName --name $ContainerName --query ipAddress.ip -o tsv 2>$null
    if ($containerIp -eq "null") {
        $containerIp = ""
    }
    if ([string]::IsNullOrEmpty($containerIp)) {
        $retryCount++
        if ($retryCount -lt $maxRetries) {
            Write-Host "  Waiting for IP assignment... ($retryCount/$maxRetries)" -ForegroundColor Yellow
            Start-Sleep -Seconds 5
        }
    }
}

if ($retryCount -ge $maxRetries -or [string]::IsNullOrEmpty($containerIp)) {
    Write-Host "  Note: IP assignment still pending. Container may be starting..." -ForegroundColor Yellow
}

$containerStatus = "Pending"
try {
    $containerStatus = az container show --resource-group $ResourceGroupName --name $ContainerName --query containers[0].instanceView.currentState.state -o tsv
}
catch {
    # Continue with pending status
}

Write-Host "`n=== Deployment Complete ===" -ForegroundColor Cyan
Write-Host "Container Name:        $ContainerName" -ForegroundColor Yellow
Write-Host "Container IP:          $containerIp" -ForegroundColor Yellow
Write-Host "Status:                $containerStatus" -ForegroundColor Yellow

if (-not [string]::IsNullOrEmpty($containerIp)) {
    Write-Host "`n=== Available Endpoints ===" -ForegroundColor Cyan
    Write-Host "Health Check:          http://${containerIp}:8080/health" -ForegroundColor Green
    Write-Host "Hello Endpoint:        http://${containerIp}:8080/hello" -ForegroundColor Green
    
    Write-Host "`n=== Test Commands ===" -ForegroundColor Cyan
    Write-Host "curl http://${containerIp}:8080/health" -ForegroundColor White
    Write-Host "curl http://${containerIp}:8080/hello" -ForegroundColor White
    
    # Store IP for later use
    Write-Host "`nBackend Container IP: $containerIp" | Out-File -FilePath "backend-ip.txt" -Force
    Write-Host "  (saved to backend-ip.txt)" -ForegroundColor Cyan
} else {
    Write-Host "`n⚠️  Container IP not yet assigned. Check Azure Portal for status." -ForegroundColor Yellow
    Write-Host "   https://portal.azure.com/#resource/subscriptions/0413461b-6779-4de1-9791-1d8d821b0a2d/resourceGroups/el-apim-poc/providers/Microsoft.ContainerInstance/containerGroups/$ContainerName/overview" -ForegroundColor Cyan
}

Write-Host "`nNext Steps:" -ForegroundColor Cyan
Write-Host "  1. Configure APIM to route to: http://${containerIp}:8080" -ForegroundColor White
Write-Host "  2. Setup Entra ID app registrations" -ForegroundColor White
Write-Host "  3. Deploy MCP Server" -ForegroundColor White
