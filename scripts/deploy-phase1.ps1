# ============================================================
# deploy-phase1.ps1 — Deploy Phase 1 infrastructure + backend
# Usage: .\scripts\deploy-phase1.ps1 [-RG "rg-llm-gateway"] [-Location "canadaeast"]
# ============================================================
param(
    [string]$RG = "rg-llm-gateway",
    [string]$Location = "canadaeast",
    [string]$BaseName = "llm-gateway"
)

$ErrorActionPreference = "Stop"
$DeploymentName = "phase1-$(Get-Date -Format 'yyyyMMdd-HHmmss')"

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "LLM Gateway — Phase 1 Deployment"
Write-Host "Resource group : $RG"
Write-Host "Location       : $Location"
Write-Host "Deployment     : $DeploymentName"
Write-Host "============================================================" -ForegroundColor Cyan

# ── Step 1: Resource group ──
Write-Host "`n[1/7] Creating resource group..." -ForegroundColor Yellow
az group create --name $RG --location $Location --output none
if ($LASTEXITCODE -ne 0) { throw "Failed to create resource group" }
Write-Host "      ✓ Resource group $RG ready" -ForegroundColor Green

# ── Step 2: Deploy Phase 1 infrastructure ──
Write-Host "`n[2/7] Deploying Phase 1 Bicep (monitoring + App Service + APIM + public API)..." -ForegroundColor Yellow
Write-Host "      ⚠  APIM Developer SKU takes 30-45 minutes on first provision." -ForegroundColor DarkYellow
az deployment group create `
    --resource-group $RG `
    --name $DeploymentName `
    --template-file infra/phase1.bicep `
    --parameters "@infra/phase1.parameters.json" `
    --parameters location=$Location `
    --output none

if ($LASTEXITCODE -ne 0) { throw "Bicep deployment failed" }
Write-Host "      ✓ Infrastructure deployed" -ForegroundColor Green

# ── Step 3: Capture outputs ──
Write-Host "`n[3/7] Capturing deployment outputs..." -ForegroundColor Yellow
$Outputs = az deployment group show `
    --resource-group $RG `
    --name $DeploymentName `
    --query properties.outputs | ConvertFrom-Json

$AppName     = $Outputs.appServiceName.value
$AppHostname = $Outputs.appServiceHostname.value
$ApimName    = $Outputs.apimServiceName.value
$ApimUrl     = $Outputs.apimGatewayUrl.value

Write-Host "      App Service  : $AppName ($AppHostname)"
Write-Host "      APIM         : $ApimName ($ApimUrl)"

# ── Step 4: Deploy backend code ──
Write-Host "`n[4/7] Packaging backend code..." -ForegroundColor Yellow
$ZipPath = Join-Path $PSScriptRoot "..\deploy-phase1.zip"
if (Test-Path $ZipPath) { Remove-Item $ZipPath }

$BackendPath = Join-Path $PSScriptRoot "..\backend"
Compress-Archive -Path "$BackendPath\*" -DestinationPath $ZipPath -Force

Write-Host "      Deploying to App Service..."
az webapp deploy `
    --resource-group $RG `
    --name $AppName `
    --src-path $ZipPath `
    --type zip `
    --output none

if ($LASTEXITCODE -ne 0) { throw "Backend deployment failed" }
Remove-Item $ZipPath -ErrorAction SilentlyContinue
Write-Host "      ✓ Backend deployed" -ForegroundColor Green

# ── Step 5: Create APIM subscription ──
Write-Host "`n[5/7] Creating APIM product subscription..." -ForegroundColor Yellow
az apim subscription create `
    --resource-group $RG `
    --service-name $ApimName `
    --subscription-id "llm-gateway-sub" `
    --display-name "LLM Gateway Subscription" `
    --scope "/products/llm-gateway-product" `
    --state active `
    --output none 2>$null

$SubKey = az apim subscription keys list `
    --resource-group $RG `
    --service-name $ApimName `
    --subscription-id "llm-gateway-sub" `
    --query "primaryKey" -o tsv

Write-Host "      ✓ Subscription key retrieved" -ForegroundColor Green

# ── Step 6: Wait for App Service to start ──
Write-Host "`n[6/7] Waiting for App Service to start (30s)..." -ForegroundColor Yellow
Start-Sleep -Seconds 30

# ── Step 7: Verify ──
Write-Host "[7/7] Running health check..." -ForegroundColor Yellow
try {
    $Health = Invoke-RestMethod -Uri "https://$AppHostname/health" -TimeoutSec 15
    Write-Host "      ✓ Health check passed: $($Health.status)" -ForegroundColor Green
} catch {
    Write-Host "      ⚠ Health check failed — app may still be starting. Retry in 60s." -ForegroundColor DarkYellow
}

# ── Summary ──
Write-Host "`n============================================================" -ForegroundColor Cyan
Write-Host "Phase 1 deployment complete!" -ForegroundColor Green
Write-Host ""
Write-Host "Endpoints:"
Write-Host "  Health      : https://$AppHostname/health"
Write-Host "  Public API  : $ApimUrl/api/chat"
Write-Host ""
Write-Host "Subscription Key: $SubKey"
Write-Host ""
Write-Host "Test with:" -ForegroundColor Yellow
Write-Host @"
  Invoke-RestMethod -Method Post -Uri "$ApimUrl/api/chat" ``
    -Headers @{ "Ocp-Apim-Subscription-Key" = "$SubKey"; "Content-Type" = "application/json" } ``
    -Body '{"model_family":"gpt-4o","messages":[{"role":"user","content":"Hello"}]}'
"@
Write-Host "============================================================" -ForegroundColor Cyan
