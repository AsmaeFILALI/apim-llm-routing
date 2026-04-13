#!/usr/bin/env bash
# ============================================================
# test-negative.sh — Negative / error-path tests
# Usage: ./tests/test-negative.sh <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>
# ============================================================
set -euo pipefail

APIM_URL="${1:?Usage: $0 <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>}"
SUB_KEY="${2:?Usage: $0 <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>}"

PASS=0
FAIL=0

assert_status() {
  local TEST_NAME="$1" EXPECTED="$2" ACTUAL="$3"
  if [ "${ACTUAL}" == "${EXPECTED}" ]; then
    echo "  ✅ ${TEST_NAME} — HTTP ${ACTUAL} (expected ${EXPECTED})"
    ((PASS++))
  else
    echo "  ❌ ${TEST_NAME} — HTTP ${ACTUAL} (expected ${EXPECTED})"
    ((FAIL++))
  fi
}

echo "============================================================"
echo "Negative test suite"
echo "============================================================"

# ------- 1. Invalid model_family -------
echo ""
echo "1. Invalid model_family"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d '{"model_family":"gpt-99","messages":[{"role":"user","content":"hi"}],"temperature":0.2,"max_tokens":50}')
assert_status "invalid model_family" "422" "${CODE}"

# ------- 2. Missing model_family field -------
echo ""
echo "2. Missing model_family"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d '{"messages":[{"role":"user","content":"hi"}],"temperature":0.2,"max_tokens":50}')
assert_status "missing model_family" "422" "${CODE}"

# ------- 3. Missing messages field -------
echo ""
echo "3. Missing messages"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d '{"model_family":"gpt-4","temperature":0.2,"max_tokens":50}')
assert_status "missing messages" "422" "${CODE}"

# ------- 4. Empty messages array -------
echo ""
echo "4. Empty messages array"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d '{"model_family":"gpt-4","messages":[],"temperature":0.2,"max_tokens":50}')
assert_status "empty messages" "422" "${CODE}"

# ------- 5. Invalid JSON body -------
echo ""
echo "5. Invalid JSON body"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d 'NOT JSON')
assert_status "invalid JSON" "422" "${CODE}"

# ------- 6. No subscription key -------
echo ""
echo "6. Missing subscription key"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -d '{"model_family":"gpt-4","messages":[{"role":"user","content":"hi"}],"temperature":0.2,"max_tokens":50}')
assert_status "missing subscription key" "401" "${CODE}"

# ------- 7. Wrong HTTP method -------
echo ""
echo "7. GET instead of POST"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X GET "${APIM_URL}/api/chat" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}")
assert_status "wrong HTTP method" "405" "${CODE}"

# ------- 8. Temperature out of range -------
echo ""
echo "8. Temperature out of range (>2.0)"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d '{"model_family":"gpt-4","messages":[{"role":"user","content":"hi"}],"temperature":5.0,"max_tokens":50}')
assert_status "temperature out of range" "422" "${CODE}"

echo ""
echo "============================================================"
echo "Results: ${PASS} passed, ${FAIL} failed"
echo "============================================================"
exit $FAIL
