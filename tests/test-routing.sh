#!/usr/bin/env bash
# ============================================================
# test-routing.sh — Verify traffic isolation per model family
# Sends requests and checks X-Backend-Pool response header
# Usage: ./tests/test-routing.sh <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>
# ============================================================
set -euo pipefail

APIM_URL="${1:?Usage: $0 <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>}"
SUB_KEY="${2:?Usage: $0 <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>}"

echo "============================================================"
echo "Routing isolation validation"
echo "============================================================"

PASS=0
FAIL=0

declare -A EXPECTED_POOLS
EXPECTED_POOLS["gpt-4"]="gpt4-pool"
EXPECTED_POOLS["gpt-4o"]="gpt4o-pool"

for MODEL_FAMILY in gpt-4 gpt-4o; do
  EXPECTED="${EXPECTED_POOLS[${MODEL_FAMILY}]}"
  echo ""
  echo "---- model_family=${MODEL_FAMILY} → expect pool=${EXPECTED} ----"

  HEADERS=$(curl -s -D - -o /dev/null \
    -X POST "${APIM_URL}/llm/chat" \
    -H "Content-Type: application/json" \
    -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
    -d @- <<EOF
{
  "model_family": "${MODEL_FAMILY}",
  "messages": [
    {"role": "user", "content": "ping"}
  ],
  "temperature": 0.0,
  "max_tokens": 5
}
EOF
  )

  ACTUAL_POOL=$(echo "$HEADERS" | grep -i "X-Backend-Pool" | tr -d '\r' | awk '{print $2}')
  echo "X-Backend-Pool: ${ACTUAL_POOL:-<not present>}"

  if [ "${ACTUAL_POOL}" == "${EXPECTED}" ]; then
    echo "✅ PASS — routed to correct pool"
    ((PASS++))
  else
    echo "❌ FAIL — expected ${EXPECTED}, got ${ACTUAL_POOL:-<missing>}"
    ((FAIL++))
  fi
done

echo ""
echo "============================================================"
echo "Results: ${PASS} passed, ${FAIL} failed"
echo "============================================================"
exit $FAIL
