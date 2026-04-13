#!/usr/bin/env bash
# ============================================================
# test-curl.sh — Basic smoke tests for each model family
# Usage: ./tests/test-curl.sh <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>
# ============================================================
set -euo pipefail

APIM_URL="${1:?Usage: $0 <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>}"
SUB_KEY="${2:?Usage: $0 <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>}"

echo "============================================================"
echo "Internal LLM Gateway — curl smoke tests"
echo "APIM URL: $APIM_URL"
echo "============================================================"

for MODEL_FAMILY in gpt-4 gpt-4o; do
  echo ""
  echo "---- Testing model_family: ${MODEL_FAMILY} ----"
  HTTP_CODE=$(curl -s -o /tmp/gc_response.json -w "%{http_code}" \
    -X POST "${APIM_URL}/api/chat" \
    -H "Content-Type: application/json" \
    -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
    -d @- <<EOF
{
  "model_family": "${MODEL_FAMILY}",
  "messages": [
    {"role": "system", "content": "You are a helpful assistant."},
    {"role": "user", "content": "Say hello and identify yourself briefly."}
  ],
  "temperature": 0.2,
  "max_tokens": 100
}
EOF
  )

  echo "HTTP Status: ${HTTP_CODE}"
  echo "Response:"
  cat /tmp/gc_response.json | python3 -m json.tool 2>/dev/null || cat /tmp/gc_response.json
  echo ""

  if [ "${HTTP_CODE}" -ge 200 ] && [ "${HTTP_CODE}" -lt 300 ]; then
    echo "✅ ${MODEL_FAMILY} — PASS"
  else
    echo "❌ ${MODEL_FAMILY} — FAIL (HTTP ${HTTP_CODE})"
  fi
done

echo ""
echo "============================================================"
echo "Smoke tests complete"
echo "============================================================"
