#!/usr/bin/env bash
# ============================================================
# test-load-distribution.sh — Verify round-robin distribution
# Sends N requests to one model family and checks if multiple
# backends were selected (via APIM traces / App Insights).
#
# Because APIM does not expose the exact backend member in a
# response header by default, this script:
#   1. Sends 10 requests rapidly
#   2. Provides a KQL query you can run in App Insights to
#      verify that multiple backend URLs were hit.
#
# Usage: ./tests/test-load-distribution.sh <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>
# ============================================================
set -euo pipefail

APIM_URL="${1:?Usage: $0 <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>}"
SUB_KEY="${2:?Usage: $0 <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>}"
MODEL_FAMILY="${3:-gpt-4o}"
REQUEST_COUNT="${4:-10}"

echo "============================================================"
echo "Load distribution test"
echo "model_family: ${MODEL_FAMILY}"
echo "requests:     ${REQUEST_COUNT}"
echo "============================================================"

for i in $(seq 1 "${REQUEST_COUNT}"); do
  echo -n "Request ${i}/${REQUEST_COUNT}... "
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    -X POST "${APIM_URL}/api/chat" \
    -H "Content-Type: application/json" \
    -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
    -d @- <<EOF
{
  "model_family": "${MODEL_FAMILY}",
  "messages": [
    {"role": "user", "content": "Say the number ${i}"}
  ],
  "temperature": 0.0,
  "max_tokens": 10
}
EOF
  )
  echo "HTTP ${HTTP_CODE}"
  sleep 0.3
done

echo ""
echo "============================================================"
echo "Requests sent. To verify round-robin distribution, run this"
echo "KQL query in Application Insights → Logs:"
echo "============================================================"
cat <<'KQL'

// KQL — verify round-robin distribution across backend pool members
requests
| where timestamp > ago(10m)
| where url has "/llm/chat"
| extend backendUrl = tostring(customDimensions["BackendUrl"])
| summarize requestCount = count() by backendUrl
| order by requestCount desc

// Alternative: check APIM gateway logs in Log Analytics
ApiManagementGatewayLogs
| where TimeGenerated > ago(10m)
| where OperationId != ""
| where ApiId == "llm-gateway-api"
| summarize count() by BackendUrl
| order by count_ desc

KQL

echo ""
echo "If you see multiple distinct BackendUrl values with similar"
echo "counts, round-robin is working correctly."
echo "============================================================"
