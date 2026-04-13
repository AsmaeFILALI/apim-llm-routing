# Troubleshooting

## Common issues

### APIM returns 401 — subscription key

**Symptom:** All requests to APIM return `{ "statusCode": 401, "message": "Access denied due to missing subscription key" }`.

**Fix:**
1. Retrieve the subscription key from the `llm-gateway-product`:
   ```bash
   az rest --method POST \
     --url "https://management.azure.com/subscriptions/{sub}/resourceGroups/rg-llm-gateway/providers/Microsoft.ApiManagement/service/apim-llm-gateway/subscriptions/poc-test-sub/listSecrets?api-version=2024-05-01"
   ```
2. Pass it as `Ocp-Apim-Subscription-Key` header.

### Backend returns 502 / 504

**Symptom:** APIM forwards to App Service but gets an error.

**Checks:**
- App Service health: `curl https://app-llm-gateway.azurewebsites.net/health`
- App Service logs: `az webapp log tail -g rg-llm-gateway -n app-llm-gateway`
- Verify `APIM_GATEWAY_BASE_URL` and `APIM_SUBSCRIPTION_KEY` are set:
  ```bash
  az webapp config appsettings list -g rg-llm-gateway -n app-llm-gateway -o table
  ```

### LLM Gateway returns 400 — invalid model_family

**Symptom:** The LLM Gateway policy returns `{"error":{"code":"invalid_model_family",...}}`.

**Fix:** Ensure `model_family` in the request body is one of `gpt-4`, `gpt-4o`.

### Azure OpenAI returns 403 — identity not authorized

**Symptom:** APIM to Azure OpenAI returns 403.

**Fix:** Confirm the APIM managed identity has `Cognitive Services OpenAI User` role:
```bash
APIM_MI=$(az apim show -g rg-llm-gateway -n apim-llm-gateway --query identity.principalId -o tsv)
az role assignment list --assignee "$APIM_MI" --output table
```

If missing, assign manually:
```bash
az role assignment create \
  --assignee-object-id "$APIM_MI" \
  --assignee-principal-type ServicePrincipal \
  --role "Cognitive Services OpenAI User" \
  --scope $(az cognitiveservices account show -g rg-llm-gateway -n aoai-primary --query id -o tsv)
```

### Azure OpenAI returns 404 — deployment not found

**Symptom:** APIM backend URL points to a deployment name that does not exist.

**Fix:**
1. List actual deployments:
   ```bash
   az cognitiveservices account deployment list -g rg-llm-gateway -n aoai-primary -o table
   ```
2. Verify the deployment name in `main.parameters.json` matches.
3. Re-deploy if names were changed.

### APIM provisioning is slow

APIM Developer SKU provisioning takes **30-45 minutes**. This is normal.
Monitor with:
```bash
az deployment group show -g rg-llm-gateway -n main --query properties.provisioningState
```

### Model not available in region

**Symptom:** Bicep deployment fails with "The model is not available in region 'canadaeast'".

**Fix:**
1. Check model availability:
   ```bash
   az cognitiveservices model list --location canadaeast -o table
   ```
2. Update the `location` field in `main.parameters.json` for the affected Azure OpenAI resource.
3. Re-deploy.

## Logging and diagnostics

### App Service logs
```bash
az webapp log tail -g rg-llm-gateway -n app-llm-gateway
```

### APIM gateway logs (KQL in Log Analytics)
```kql
ApiManagementGatewayLogs
| where TimeGenerated > ago(1h)
| project TimeGenerated, ApiId, OperationId, ResponseCode, BackendUrl, TotalTime
| order by TimeGenerated desc
```

### Application Insights — end-to-end transaction
Open **Application Insights → Transaction Search** and filter by the `X-Correlation-Id` header value.
