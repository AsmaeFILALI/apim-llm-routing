# ============================================================
# deploy-phase2-3.ps1 — Deploy Phase 2-3 (full stack)
#
# Phase 2: Backend → APIM LLM Gateway (stub_mode=false)
# Phase 3: Azure OpenAI resources + deployments + pools + RBAC
#
# Usage: .\scripts\deploy-phase2-3.ps1 [-RG "rg-llm-gateway"] [-Location "canadaeast"]
#
# This is a 2-pass deployment:
#   Pass 1 — Deploy all infrastructure (APIM, OpenAI, backends,
#            pools, identity). Backend starts with empty sub key.
#   Pass 2 — Retrieve the APIM product subscription key, update
#            the App Service config, and restart.
# ============================================================
param(
    [string]$RG = "rg-llm-gateway",
    [string]$Location = "canadaeast",
    [string]$BaseName = "llm-gateway"
)

$ErrorActionPreference = "Stop"
$DeploymentName = "phase2-3-$(Get-Date -Format 'yyyyMMdd-HHmmss')"

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "LLM Gateway — Phase 2-3 Deployment (full stack)"
Write-Host "Resource group : $RG"
Write-Host "Location       : $Location"
Write-Host "Deployment     : $DeploymentName"
Write-Host "============================================================" -ForegroundColor Cyan

# ── Step 1: Resource group ──
Write-Host "`n[1/10] Creating resource group..." -ForegroundColor Yellow
az group create --name $RG --location $Location --output none
if ($LASTEXITCODE -ne 0) { throw "Failed to create resource group" }
Write-Host "       ✓ Resource group $RG ready" -ForegroundColor Green

# ── Step 2: Deploy full infrastructure ──
Write-Host "`n[2/10] Deploying main.bicep (monitoring + App Service + APIM + OpenAI + backends + pools + RBAC)..." -ForegroundColor Yellow
Write-Host "       ⚠  APIM Developer SKU takes 30-45 min on first provision." -ForegroundColor DarkYellow
Write-Host "       ⚠  Azure OpenAI deployments may take 5-10 min." -ForegroundColor DarkYellow
Write-Host "       ⚠  If APIM already exists from Phase 1, this step is much faster (~5-15 min)." -ForegroundColor DarkYellow

az deployment group create `
    --resource-group $RG `
    --name $DeploymentName `
    --template-file infra/main.bicep `
    --parameters "@infra/main.parameters.json" `
    --parameters location=$Location `
    --output none

if ($LASTEXITCODE -ne 0) { throw "Bicep deployment failed" }
Write-Host "       ✓ Infrastructure deployed" -ForegroundColor Green

# ── Step 3: Capture outputs ──
Write-Host "`n[3/10] Capturing deployment outputs..." -ForegroundColor Yellow
$Outputs = az deployment group show `
    --resource-group $RG `
    --name $DeploymentName `
    --query properties.outputs | ConvertFrom-Json

$AppName     = "app-$BaseName"
$AppHostname = $Outputs.appServiceHostname.value
$ApimName    = $Outputs.apimServiceName.value
$ApimUrl     = $Outputs.apimGatewayUrl.value

Write-Host "       App Service  : $AppName ($AppHostname)"
Write-Host "       APIM         : $ApimName ($ApimUrl)"

# Show OpenAI endpoints
$OpenAiEndpoints = $Outputs.openaiEndpoints.value
foreach ($ep in $OpenAiEndpoints) {
    Write-Host "       OpenAI       : $($ep.name) -> $($ep.endpoint)"
}

# ── Step 4: Verify Azure OpenAI deployments ──
Write-Host "`n[4/10] Verifying Azure OpenAI deployments..." -ForegroundColor Yellow
$AllDeploymentsOk = $true
foreach ($ep in $OpenAiEndpoints) {
    $Deployments = az cognitiveservices account deployment list `
        --resource-group $RG `
        --name $ep.name `
        --query "[].{name:name, status:properties.provisioningState}" -o json | ConvertFrom-Json

    foreach ($dep in $Deployments) {
        if ($dep.status -eq "Succeeded") {
            Write-Host "       ✓ $($ep.name)/$($dep.name) — Succeeded" -ForegroundColor Green
        } else {
            Write-Host "       ⚠ $($ep.name)/$($dep.name) — $($dep.status)" -ForegroundColor DarkYellow
            $AllDeploymentsOk = $false
        }
    }
}

if (-not $AllDeploymentsOk) {
    Write-Host "       ⚠ Some deployments are not ready. Continuing — they may finish shortly." -ForegroundColor DarkYellow
}

# ── Step 5: Verify RBAC (APIM MI → Azure OpenAI) ──
Write-Host "`n[5/10] Verifying RBAC role assignments..." -ForegroundColor Yellow
$ApimPrincipalId = az apim show `
    --resource-group $RG `
    --name $ApimName `
    --query identity.principalId -o tsv

foreach ($ep in $OpenAiEndpoints) {
    $AccountId = az cognitiveservices account show `
        --resource-group $RG `
        --name $ep.name `
        --query id -o tsv

    $Roles = az role assignment list `
        --assignee $ApimPrincipalId `
        --scope $AccountId `
        --query "[].roleDefinitionName" -o tsv 2>$null

    if ($Roles -match "Cognitive Services OpenAI User") {
        Write-Host "       ✓ APIM MI has 'Cognitive Services OpenAI User' on $($ep.name)" -ForegroundColor Green
    } else {
        Write-Host "       ✗ Missing role assignment on $($ep.name)" -ForegroundColor Red
        throw "RBAC not configured. APIM managed identity cannot call Azure OpenAI."
    }
}

# ── Step 6: Create/retrieve APIM subscription key ──
# Uses az rest instead of az apim subscription (extension not always available)
Write-Host "`n[6/10] Retrieving APIM product subscription key..." -ForegroundColor Yellow

$SubscriptionId = az account show --query id -o tsv
$ApimSubUri = "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$RG/providers/Microsoft.ApiManagement/service/$ApimName/subscriptions/llm-gateway-sub"
$ApiVersion = "api-version=2024-05-01"

# Try to retrieve existing subscription secrets
$SubKey = $null
try {
    $KeysJson = az rest --method POST --uri "$ApimSubUri/listSecrets?$ApiVersion" 2>$null
    $SubKey = ($KeysJson | ConvertFrom-Json).primaryKey
} catch { }

if (-not $SubKey) {
    Write-Host "       Creating APIM subscription for llm-gateway-product..." -ForegroundColor Yellow
    $bodyFile = [System.IO.Path]::GetTempFileName()
    '{"properties":{"displayName":"LLM Gateway Subscription","scope":"/products/llm-gateway-product","state":"active"}}' | Set-Content -Path $bodyFile -Encoding utf8
    az rest --method PUT --uri "$ApimSubUri`?$ApiVersion" --body "@$bodyFile" --output none
    Remove-Item $bodyFile -ErrorAction SilentlyContinue
    if ($LASTEXITCODE -ne 0) { throw "Failed to create APIM subscription" }

    $KeysJson = az rest --method POST --uri "$ApimSubUri/listSecrets?$ApiVersion"
    $SubKey = ($KeysJson | ConvertFrom-Json).primaryKey
}

if (-not $SubKey) { throw "Failed to retrieve APIM subscription key" }
Write-Host "       ✓ Subscription key retrieved" -ForegroundColor Green

# ── Step 7: Update App Service config ──
Write-Host "`n[7/10] Updating App Service config (STUB_MODE=false, APIM_SUBSCRIPTION_KEY)..." -ForegroundColor Yellow
az webapp config appsettings set `
    --resource-group $RG `
    --name $AppName `
    --settings `
        STUB_MODE=false `
        APIM_SUBSCRIPTION_KEY=$SubKey `
    --output none

if ($LASTEXITCODE -ne 0) { throw "Failed to update App Service settings" }
Write-Host "       ✓ App settings updated" -ForegroundColor Green

# ── Step 8: Deploy backend code ──
Write-Host "`n[8/10] Packaging and deploying backend code..." -ForegroundColor Yellow
$ZipPath = Join-Path $PSScriptRoot "..\deploy-phase2-3.zip"
if (Test-Path $ZipPath) { Remove-Item $ZipPath }

$BackendPath = Join-Path $PSScriptRoot "..\backend"
Compress-Archive -Path "$BackendPath\*" -DestinationPath $ZipPath -Force

az webapp deploy `
    --resource-group $RG `
    --name $AppName `
    --src-path $ZipPath `
    --type zip `
    --output none

if ($LASTEXITCODE -ne 0) { throw "Backend deployment failed" }
Remove-Item $ZipPath -ErrorAction SilentlyContinue
Write-Host "       ✓ Backend deployed" -ForegroundColor Green

# ── Step 9: Restart App Service ──
Write-Host "`n[9/10] Restarting App Service..." -ForegroundColor Yellow
az webapp restart --resource-group $RG --name $AppName --output none
Write-Host "       Waiting 30s for startup..."
Start-Sleep -Seconds 30
Write-Host "       ✓ App Service restarted" -ForegroundColor Green

# ── Step 10: Verify end-to-end ──
Write-Host "`n[10/10] Running verification checks..." -ForegroundColor Yellow

# Health check
try {
    $Health = Invoke-RestMethod -Uri "https://$AppHostname/health" -TimeoutSec 15
    Write-Host "       ✓ Health check passed: $($Health.status)" -ForegroundColor Green
} catch {
    Write-Host "       ⚠ Health check failed — app may still be starting" -ForegroundColor DarkYellow
}

# STUB_MODE check
$StubSetting = az webapp config appsettings list `
    --resource-group $RG `
    --name $AppName `
    --query "[?name=='STUB_MODE'].value | [0]" -o tsv

if ($StubSetting -eq "false" -or $StubSetting -eq "False") {
    Write-Host "       ✓ STUB_MODE = false (live mode)" -ForegroundColor Green
} else {
    Write-Host "       ⚠ STUB_MODE = $StubSetting (expected false)" -ForegroundColor DarkYellow
}

# End-to-end test via APIM
Write-Host "       Testing full round-trip (gpt-4o)..." -ForegroundColor Yellow
try {
    $TestBody = @{
        model_family = "gpt-4o"
        messages     = @(@{ role = "user"; content = "Reply with exactly: Phase 2-3 OK" })
        temperature  = 0
        max_tokens   = 20
    } | ConvertTo-Json -Depth 5

    $Response = Invoke-RestMethod -Method Post `
        -Uri "$ApimUrl/api/chat" `
        -Headers @{
            "Content-Type"              = "application/json"
            "Ocp-Apim-Subscription-Key" = $SubKey
        } `
        -Body $TestBody `
        -TimeoutSec 90

    if ($Response.choices -and $Response.choices.Count -gt 0) {
        $Content = $Response.choices[0].message.content
        if ($Content -match "\[STUB\]") {
            Write-Host "       ⚠ Got stub response — STUB_MODE may still be active" -ForegroundColor DarkYellow
        } else {
            Write-Host "       ✓ Got live Azure OpenAI response: $($Content.Substring(0, [Math]::Min(60, $Content.Length)))..." -ForegroundColor Green
        }
    } else {
        Write-Host "       ⚠ Unexpected response structure" -ForegroundColor DarkYellow
    }
} catch {
    Write-Host "       ⚠ End-to-end test failed: $($_.Exception.Message)" -ForegroundColor DarkYellow
    Write-Host "       This may be normal if Azure OpenAI deployments are still propagating." -ForegroundColor DarkYellow
}

# ── Summary ──
Write-Host "`n============================================================" -ForegroundColor Cyan
Write-Host "Phase 2-3 deployment complete!" -ForegroundColor Green
Write-Host ""
Write-Host "Endpoints:"
Write-Host "  Health       : https://$AppHostname/health"
Write-Host "  Public API   : $ApimUrl/api/chat"
Write-Host "  LLM Gateway  : $ApimUrl/llm/chat  (internal, called by backend)"
Write-Host ""
Write-Host "Subscription Key: $SubKey"
Write-Host ""
Write-Host "Azure OpenAI Accounts:"
foreach ($ep in $OpenAiEndpoints) {
    Write-Host "  $($ep.name) -> $($ep.endpoint)"
}
Write-Host ""
Write-Host "Test with:" -ForegroundColor Yellow
Write-Host @"
  `$body = '{"model_family":"gpt-4o","messages":[{"role":"user","content":"Hello from LLM Gateway"}]}'
  Invoke-RestMethod -Method Post -Uri "$ApimUrl/api/chat" ``
    -Headers @{ "Ocp-Apim-Subscription-Key" = "$SubKey"; "Content-Type" = "application/json" } ``
    -Body `$body
"@
Write-Host ""
Write-Host "Rollback to stub mode:" -ForegroundColor Yellow
Write-Host "  az webapp config appsettings set -g $RG -n $AppName --settings STUB_MODE=true"
Write-Host "  az webapp restart -g $RG -n $AppName"
Write-Host "============================================================" -ForegroundColor Cyan
