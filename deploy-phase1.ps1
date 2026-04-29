# Phase 1: Complete Infrastructure Deployment
# This script creates all required Azure resources for the MCP POC

$ResourceGroupName = "el-apim-poc"
$Location = "East US"

Write-Host "`n=== Phase 1: Infrastructure Deployment ===" -ForegroundColor Cyan

# Verify resource group exists
Write-Host "`nVerifying Resource Group..." -ForegroundColor Yellow
$rg = az group show --name $ResourceGroupName 2>$null
if (!$rg) {
    Write-Host "ERROR: Resource group does not exist" -ForegroundColor Red
    exit 1
}
Write-Host "OK - Resource Group: $ResourceGroupName" -ForegroundColor Green

# 1. Create Container Registry
Write-Host "`n[1/5] Creating Container Registry..." -ForegroundColor Yellow
$acrName = "mcppocacr"
az acr create --resource-group $ResourceGroupName --name $acrName --sku Basic --admin-enabled true 2>&1 | Select-Object -First 3
Write-Host "OK - ACR: $acrName" -ForegroundColor Green

# 2. Create Key Vault
Write-Host "`n[2/5] Creating Key Vault..." -ForegroundColor Yellow
$kvName = "kvmcppoc$((Get-Random -Minimum 1000 -Maximum 9999))"
az keyvault create --resource-group $ResourceGroupName --name $kvName --location $Location --sku standard --enable-rbac-authorization 2>&1 | Select-Object -First 3
Write-Host "OK - Key Vault: $kvName" -ForegroundColor Green

# 3. Create App Service Plan
Write-Host "`n[3/5] Creating App Service Plan..." -ForegroundColor Yellow
$aspName = "asp-mcp-poc"
az appservice plan create --name $aspName --resource-group $ResourceGroupName --sku B1 --is-linux 2>&1 | Select-Object -First 3
Write-Host "OK - App Service Plan: $aspName" -ForegroundColor Green

# 4. Create Backend App Service
Write-Host "`n[4/5] Creating Backend App Service..." -ForegroundColor Yellow
$appName = "app-mcp-backend"
az webapp create --resource-group $ResourceGroupName --plan $aspName --name $appName --runtime "DOTNET:8" 2>&1 | Select-Object -First 3
$backendUrl = az webapp show --resource-group $ResourceGroupName --name $appName --query defaultHostName -o tsv
Write-Host "OK - Backend App: $appName" -ForegroundColor Green
Write-Host "    URL: https://$backendUrl" -ForegroundColor Cyan

# 5. Create APIM
Write-Host "`n[5/5] Creating Azure API Management..." -ForegroundColor Yellow
$apimName = "apim-mcp-poc"
az apim create --name $apimName --resource-group $ResourceGroupName --publisher-name "MCP POC Admin" --publisher-email "admin@example.com" --sku-name Developer 2>&1 | Select-Object -First 3
Write-Host "OK - APIM: $apimName (this may take 5-10 minutes)" -ForegroundColor Green

# Summary
Write-Host "`n=== Deployment Summary ===" -ForegroundColor Cyan
Write-Host "Resource Group:       $ResourceGroupName" -ForegroundColor Yellow
Write-Host "Container Registry:   $acrName (mcppocacr.azurecr.io)" -ForegroundColor Yellow
Write-Host "Key Vault:            $kvName" -ForegroundColor Yellow
Write-Host "App Service Plan:     $aspName" -ForegroundColor Yellow
Write-Host "Backend App Service:  $appName (https://$backendUrl)" -ForegroundColor Yellow
Write-Host "APIM:                 $apimName" -ForegroundColor Yellow

Write-Host "`nNext Steps:" -ForegroundColor Cyan
Write-Host "  1. Deploy backend application to App Service" -ForegroundColor White
Write-Host "  2. Configure Entra ID app registrations" -ForegroundColor White
Write-Host "  3. Setup APIM API endpoints and policies" -ForegroundColor White
Write-Host "  4. Deploy MCP Server" -ForegroundColor White
