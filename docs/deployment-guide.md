# Deployment Guide — Internal LLM Gateway PoC

## Prerequisites

| Requirement | Details |
|---|---|
| Azure CLI | ≥ 2.61 |
| Bicep CLI | ≥ 0.28 (bundled with Azure CLI) |
| Azure subscription | Owner or Contributor + User Access Administrator |
| Resource providers | `Microsoft.Web`, `Microsoft.ApiManagement`, `Microsoft.CognitiveServices`, `Microsoft.Insights`, `Microsoft.OperationalInsights` must be registered |
| Model access | Confirm GPT-4 (gpt-4.1), GPT-4o are available in the target region(s). Request access via Azure Portal if needed |
| Python 3.11+ | For local development / testing |

## Step 1 — Create resource group

```bash
az group create \
  --name rg-llm-gateway \
  --location canadaeast
```

## Step 2 — Deploy infrastructure

```bash
cd infra

az deployment group create \
  --resource-group rg-llm-gateway \
  --template-file main.bicep \
  --parameters @main.parameters.json \
  --parameters apimPublisherEmail='admin@example.com'
```

> **Note:** APIM Developer SKU takes 30-45 minutes to provision.

Capture outputs:

```bash
az deployment group show \
  --resource-group rg-llm-gateway \
  --name main \
  --query properties.outputs
```

## Step 3 — Post-deployment: APIM subscription key

After APIM provisions, retrieve a subscription key from the `llm-gateway-product` product:

```bash
# List subscriptions
az apim product subscription list \
  --resource-group rg-llm-gateway \
  --service-name apim-llm-gateway \
  --product-id llm-gateway-product \
  --output table

# Or create a new one
az rest --method PUT \
  --url "https://management.azure.com/subscriptions/{sub-id}/resourceGroups/rg-llm-gateway/providers/Microsoft.ApiManagement/service/apim-llm-gateway/subscriptions/poc-test-sub?api-version=2024-05-01" \
  --body '{"properties":{"displayName":"PoC Test","scope":"/products/llm-gateway-product","state":"active"}}'
```

Then update the App Service setting:

```bash
az webapp config appsettings set \
  --resource-group rg-llm-gateway \
  --name app-llm-gateway \
  --settings APIM_SUBSCRIPTION_KEY="<the-key>"
```

## Step 4 — Verify role assignments

The Bicep template assigns `Cognitive Services OpenAI User` to the APIM managed identity.  
Verify:

```bash
az role assignment list \
  --assignee $(az apim show -g rg-llm-gateway -n apim-llm-gateway --query identity.principalId -o tsv) \
  --scope /subscriptions/{sub-id}/resourceGroups/rg-llm-gateway \
  --output table
```

If the role assignment failed (e.g., insufficient permissions during deployment), manually assign:

```bash
APIM_MI=$(az apim show -g rg-llm-gateway -n apim-llm-gateway --query identity.principalId -o tsv)

for AOAI in aoai-primary aoai-secondary; do
  az role assignment create \
    --assignee-object-id "$APIM_MI" \
    --assignee-principal-type ServicePrincipal \
    --role "Cognitive Services OpenAI User" \
    --scope $(az cognitiveservices account show -g rg-llm-gateway -n $AOAI --query id -o tsv)
done
```

## Step 5 — Deploy backend code

```bash
cd backend
zip -r ../deploy.zip . -x ".venv/*" "__pycache__/*" ".env" "*.pyc"

az webapp deploy \
  --resource-group rg-llm-gateway \
  --name app-llm-gateway \
  --src-path ../deploy.zip \
  --type zip
```

Wait for the app to restart, then check health:

```bash
curl https://app-llm-gateway.azurewebsites.net/health
```

## Step 6 — Smoke test

```bash
APIM_URL="https://apim-llm-gateway.azure-api.net"
SUB_KEY="<your-key>"

curl -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d '{
    "model_family": "gpt-4o",
    "messages": [{"role":"user","content":"Hello, what model are you?"}],
    "temperature": 0.2,
    "max_tokens": 100
  }'
```

## Step 7 — Run test suites

```bash
chmod +x tests/*.sh
./tests/test-curl.sh "$APIM_URL" "$SUB_KEY"
./tests/test-routing.sh "$APIM_URL" "$SUB_KEY"
./tests/test-negative.sh "$APIM_URL" "$SUB_KEY"
./tests/test-load-distribution.sh "$APIM_URL" "$SUB_KEY" gpt-4o 10
```

## Teardown

```bash
az group delete --name rg-llm-gateway --yes --no-wait
```
