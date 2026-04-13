#!/usr/bin/env bash
# ============================================================
# deploy-phase2-3.sh — Deploy Phase 2-3 (full stack)
#
# Phase 2: Backend → APIM LLM Gateway (stub_mode=false)
# Phase 3: Azure OpenAI resources + deployments + pools + RBAC
#
# Usage: ./scripts/deploy-phase2-3.sh [RESOURCE_GROUP] [LOCATION]
#
# This is a 2-pass deployment:
#   Pass 1 — Deploy all infrastructure (APIM, OpenAI, backends,
#            pools, identity). Backend starts with empty sub key.
#   Pass 2 — Retrieve the APIM product subscription key, update
#            the App Service config, and restart.
# ============================================================
set -euo pipefail

RG="${1:-rg-llm-gateway}"
LOCATION="${2:-canadaeast}"
BASE_NAME="llm-gateway"
DEPLOYMENT_NAME="phase2-3-$(date +%Y%m%d-%H%M%S)"

echo "============================================================"
echo "LLM Gateway — Phase 2-3 Deployment (full stack)"
echo "Resource group : ${RG}"
echo "Location       : ${LOCATION}"
echo "Deployment     : ${DEPLOYMENT_NAME}"
echo "============================================================"

# ── Step 1: Resource group ──
echo ""
echo "[1/8] Creating resource group..."
az group create --name "${RG}" --location "${LOCATION}" --output none
echo "      ✓ Resource group ${RG} ready"

# ── Step 2: Deploy full infrastructure ──
echo ""
echo "[2/8] Deploying main.bicep (monitoring + App Service + APIM + OpenAI + backends + pools + RBAC)..."
echo "      ⚠  APIM Developer SKU takes 30-45 min on first provision."
echo "      ⚠  Azure OpenAI deployments may take 5-10 min."
az deployment group create \
  --resource-group "${RG}" \
  --name "${DEPLOYMENT_NAME}" \
  --template-file infra/main.bicep \
  --parameters @infra/main.parameters.json \
  --parameters location="${LOCATION}" \
  --output none

echo "      ✓ Infrastructure deployed"

# ── Step 3: Capture outputs ──
echo ""
echo "[3/8] Capturing deployment outputs..."
OUTPUTS=$(az deployment group show \
  --resource-group "${RG}" \
  --name "${DEPLOYMENT_NAME}" \
  --query properties.outputs)

APP_NAME=$(echo "${OUTPUTS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['appServiceHostname']['value'].split('.')[0])")
APP_HOSTNAME=$(echo "${OUTPUTS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['appServiceHostname']['value'])")
APIM_NAME=$(echo "${OUTPUTS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['apimServiceName']['value'])")
APIM_URL=$(echo "${OUTPUTS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['apimGatewayUrl']['value'])")
APP_NAME="app-${BASE_NAME}"

echo "      App Service  : ${APP_NAME} (${APP_HOSTNAME})"
echo "      APIM         : ${APIM_NAME} (${APIM_URL})"

OPENAI_ENDPOINTS=$(echo "${OUTPUTS}" | python3 -c "
import sys, json
eps = json.load(sys.stdin).get('openaiEndpoints', {}).get('value', [])
for e in eps:
    print(f\"      OpenAI       : {e['name']} → {e['endpoint']}\")
")
echo "${OPENAI_ENDPOINTS}"

# ── Step 4: Retrieve APIM subscription key ──
echo ""
echo "[4/8] Retrieving APIM product subscription key..."
# The product subscription is auto-created by APIM for the llm-gateway-product
SUB_ID=$(az apim product subscription list \
  --resource-group "${RG}" \
  --service-name "${APIM_NAME}" \
  --product-id "llm-gateway-product" \
  --query "[0].name" -o tsv 2>/dev/null || true)

if [ -z "${SUB_ID}" ]; then
  echo "      Creating APIM subscription for llm-gateway-product..."
  az apim subscription create \
    --resource-group "${RG}" \
    --service-name "${APIM_NAME}" \
    --subscription-id "llm-gateway-sub" \
    --display-name "LLM Gateway Backend Subscription" \
    --scope "/products/llm-gateway-product" \
    --state active \
    --output none
  SUB_ID="llm-gateway-sub"
fi

APIM_SUB_KEY=$(az apim subscription keys list \
  --resource-group "${RG}" \
  --service-name "${APIM_NAME}" \
  --subscription-id "${SUB_ID}" \
  --query "primaryKey" -o tsv)

echo "      ✓ Subscription key retrieved"

# ── Step 5: Update App Service with subscription key + disable stub mode ──
echo ""
echo "[5/8] Updating App Service config (STUB_MODE=false, APIM_SUBSCRIPTION_KEY)..."
az webapp config appsettings set \
  --resource-group "${RG}" \
  --name "${APP_NAME}" \
  --settings \
    STUB_MODE=false \
    APIM_SUBSCRIPTION_KEY="${APIM_SUB_KEY}" \
  --output none

echo "      ✓ App settings updated"

# ── Step 6: Deploy backend code ──
echo ""
echo "[6/8] Packaging and deploying backend code..."
pushd backend > /dev/null
zip -r ../deploy-phase2-3.zip . -x ".venv/*" "__pycache__/*" ".env" "*.pyc" > /dev/null
popd > /dev/null

az webapp deploy \
  --resource-group "${RG}" \
  --name "${APP_NAME}" \
  --src-path deploy-phase2-3.zip \
  --type zip \
  --output none

rm -f deploy-phase2-3.zip
echo "      ✓ Backend deployed"

# ── Step 7: Restart App Service to pick up new config ──
echo ""
echo "[7/8] Restarting App Service..."
az webapp restart --resource-group "${RG}" --name "${APP_NAME}" --output none
sleep 30
echo "      ✓ App Service restarted"

# ── Step 8: Verify health ──
echo ""
echo "[8/8] Running health check..."
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "https://${APP_HOSTNAME}/health")
if [ "${HTTP_CODE}" -eq 200 ]; then
  echo "      ✓ Health check passed (HTTP ${HTTP_CODE})"
else
  echo "      ⚠ Health check returned HTTP ${HTTP_CODE} — app may still be starting"
fi

echo ""
echo "============================================================"
echo "Phase 2-3 deployment complete"
echo ""
echo "Endpoints:"
echo "  Health       : https://${APP_HOSTNAME}/health"
echo "  Public API   : ${APIM_URL}/api/chat"
echo "  LLM Gateway  : ${APIM_URL}/llm/chat  (internal)"
echo ""
echo "APIM Subscription Key: ${APIM_SUB_KEY}"
echo ""
echo "Test with:"
echo "  curl -X POST ${APIM_URL}/api/chat \\"
echo "    -H 'Content-Type: application/json' \\"
echo "    -H 'Ocp-Apim-Subscription-Key: ${APIM_SUB_KEY}' \\"
echo "    -d '{\"model_family\":\"gpt-4o\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}'"
echo "============================================================"
