#!/usr/bin/env bash
# ============================================================
# deploy-phase1.sh — Deploy Phase 1 infrastructure + backend
# Usage: ./scripts/deploy-phase1.sh [RESOURCE_GROUP] [LOCATION]
# ============================================================
set -euo pipefail

RG="${1:-rg-llm-gateway}"
LOCATION="${2:-canadaeast}"
BASE_NAME="llm-gateway"
DEPLOYMENT_NAME="phase1-$(date +%Y%m%d-%H%M%S)"

echo "============================================================"
echo "LLM Gateway — Phase 1 Deployment"
echo "Resource group : ${RG}"
echo "Location       : ${LOCATION}"
echo "Deployment     : ${DEPLOYMENT_NAME}"
echo "============================================================"

# ── Step 1: Resource group ──
echo ""
echo "[1/5] Creating resource group..."
az group create --name "${RG}" --location "${LOCATION}" --output none
echo "      ✓ Resource group ${RG} ready"

# ── Step 2: Deploy Phase 1 infrastructure ──
echo ""
echo "[2/5] Deploying Phase 1 Bicep (monitoring + app service + APIM + public API)..."
echo "      ⚠  APIM Developer SKU takes 30-45 minutes to provision."
az deployment group create \
  --resource-group "${RG}" \
  --name "${DEPLOYMENT_NAME}" \
  --template-file infra/phase1.bicep \
  --parameters @infra/phase1.parameters.json \
  --parameters location="${LOCATION}" \
  --output none

echo "      ✓ Infrastructure deployed"

# ── Step 3: Capture outputs ──
echo ""
echo "[3/5] Capturing deployment outputs..."
OUTPUTS=$(az deployment group show \
  --resource-group "${RG}" \
  --name "${DEPLOYMENT_NAME}" \
  --query properties.outputs)

APP_NAME=$(echo "${OUTPUTS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['appServiceName']['value'])")
APP_HOSTNAME=$(echo "${OUTPUTS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['appServiceHostname']['value'])")
APIM_NAME=$(echo "${OUTPUTS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['apimServiceName']['value'])")
APIM_URL=$(echo "${OUTPUTS}" | python3 -c "import sys,json; print(json.load(sys.stdin)['apimGatewayUrl']['value'])")

echo "      App Service  : ${APP_NAME} (${APP_HOSTNAME})"
echo "      APIM         : ${APIM_NAME} (${APIM_URL})"

# ── Step 4: Deploy backend code ──
echo ""
echo "[4/5] Packaging and deploying backend code..."
pushd backend > /dev/null
zip -r ../deploy-phase1.zip . -x ".venv/*" "__pycache__/*" ".env" "*.pyc" > /dev/null
popd > /dev/null

az webapp deploy \
  --resource-group "${RG}" \
  --name "${APP_NAME}" \
  --src-path deploy-phase1.zip \
  --type zip \
  --output none

rm -f deploy-phase1.zip
echo "      ✓ Backend deployed"

# ── Step 5: Verify health ──
echo ""
echo "[5/5] Waiting for App Service to start (30s)..."
sleep 30

HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" "https://${APP_HOSTNAME}/health")
if [ "${HTTP_CODE}" -eq 200 ]; then
  echo "      ✓ Health check passed (HTTP ${HTTP_CODE})"
else
  echo "      ⚠ Health check returned HTTP ${HTTP_CODE} — app may still be starting"
fi

echo ""
echo "============================================================"
echo "Phase 1 deployment complete"
echo ""
echo "Endpoints:"
echo "  Health  : https://${APP_HOSTNAME}/health"
echo "  APIM    : ${APIM_URL}/api/chat"
echo ""
echo "Next steps:"
echo "  1. Retrieve APIM subscription key (see below)"
echo "  2. Run: ./tests/test-phase1.sh ${APIM_URL} <SUB_KEY>"
echo ""
echo "Get subscription key:"
echo "  az rest --method POST \\"
echo "    --url \"https://management.azure.com\$(az apim show -g ${RG} -n ${APIM_NAME} --query id -o tsv)/subscriptions/master/listSecrets?api-version=2024-05-01\" \\"
echo "    --query primaryKey -o tsv"
echo "============================================================"
