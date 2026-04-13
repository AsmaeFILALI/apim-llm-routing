#!/usr/bin/env bash
# ============================================================
# test-phase1.sh — Phase 1 end-to-end validation
#
# Tests the complete path: Client → APIM Public API → App Service
# Backend is in stub mode and returns echo responses.
#
# Usage: ./tests/test-phase1.sh <APIM_GATEWAY_URL> <SUBSCRIPTION_KEY>
#    or: ./tests/test-phase1.sh <APP_SERVICE_URL>   (direct, no key)
# ============================================================
set -euo pipefail

TARGET_URL="${1:?Usage: $0 <URL> [SUBSCRIPTION_KEY]}"
SUB_KEY="${2:-}"

PASS=0
FAIL=0
TOTAL=0

run_test() {
  local TEST_NAME="$1" EXPECTED_CODE="$2" ACTUAL_CODE="$3"
  ((TOTAL++))
  if [ "${ACTUAL_CODE}" == "${EXPECTED_CODE}" ]; then
    echo "  ✅ ${TEST_NAME} — HTTP ${ACTUAL_CODE}"
    ((PASS++))
  else
    echo "  ❌ ${TEST_NAME} — HTTP ${ACTUAL_CODE} (expected ${EXPECTED_CODE})"
    ((FAIL++))
  fi
}

# Build headers depending on whether we have a subscription key
HEADERS=(-H "Content-Type: application/json")
if [ -n "${SUB_KEY}" ]; then
  HEADERS+=(-H "Ocp-Apim-Subscription-Key: ${SUB_KEY}")
  CHAT_URL="${TARGET_URL}/api/chat"
  HEALTH_URL="${TARGET_URL}/../health"
  # If the URL already ends with the APIM path, health goes directly to app service
  # For APIM we test chat only; health is on the backend directly
  echo "Mode: APIM test (subscription key provided)"
  echo "Chat endpoint: ${CHAT_URL}"
else
  CHAT_URL="${TARGET_URL}/chat"
  HEALTH_URL="${TARGET_URL}/health"
  echo "Mode: Direct App Service test (no subscription key)"
  echo "Chat endpoint: ${CHAT_URL}"
fi

echo ""
echo "============================================================"
echo "Phase 1 — End-to-End Validation"
echo "============================================================"

# ------- Test 1: Health check (direct to App Service) -------
echo ""
echo "── 1. Health check ──"
if [ -z "${SUB_KEY}" ]; then
  CODE=$(curl -s -o /tmp/phase1_health.json -w "%{http_code}" "${HEALTH_URL}")
  run_test "GET /health" "200" "${CODE}"
  echo "  Response: $(cat /tmp/phase1_health.json)"
else
  echo "  (Skipped — health endpoint tested directly on App Service, not through APIM)"
fi

# ------- Test 2: Valid gpt-4o request -------
echo ""
echo "── 2. Valid chat request (gpt-4o) ──"
CODE=$(curl -s -o /tmp/phase1_resp.json -w "%{http_code}" \
  -X POST "${CHAT_URL}" \
  "${HEADERS[@]}" \
  -d '{
    "model_family": "gpt-4o",
    "messages": [
      {"role": "system", "content": "You are a helpful assistant."},
      {"role": "user", "content": "Explain zero trust in simple terms."}
    ],
    "temperature": 0.2,
    "max_tokens": 800
  }')
run_test "POST /chat (gpt-4o)" "200" "${CODE}"
echo "  Response:"
python3 -m json.tool /tmp/phase1_resp.json 2>/dev/null || cat /tmp/phase1_resp.json
STUB_CHECK=$(python3 -c "import json; d=json.load(open('/tmp/phase1_resp.json')); print('STUB' in d.get('choices',[{}])[0].get('message',{}).get('content',''))" 2>/dev/null || echo "false")
if [ "${STUB_CHECK}" == "True" ]; then
  echo "  ✅ Stub mode confirmed — response contains [STUB] marker"
else
  echo "  ⚠  Could not confirm stub mode marker in response"
fi

# ------- Test 3: Valid gpt-4o request -------
echo ""
echo "── 3. Valid chat request (gpt-4o) ──"
CODE=$(curl -s -o /tmp/phase1_resp2.json -w "%{http_code}" \
  -X POST "${CHAT_URL}" \
  "${HEADERS[@]}" \
  -d '{
    "model_family": "gpt-4o",
    "messages": [{"role": "user", "content": "Hello"}],
    "temperature": 0.5,
    "max_tokens": 100
  }')
run_test "POST /chat (gpt-4o)" "200" "${CODE}"

# ------- Test 4: Valid gpt-4 request -------
echo ""
echo "── 4. Valid chat request (gpt-4) ──"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${CHAT_URL}" \
  "${HEADERS[@]}" \
  -d '{
    "model_family": "gpt-4",
    "messages": [{"role": "user", "content": "Hello"}],
    "temperature": 0.3,
    "max_tokens": 200
  }')
run_test "POST /chat (gpt-4)" "200" "${CODE}"

# ------- Test 5: Invalid model_family -------
echo ""
echo "── 5. Invalid model_family ──"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${CHAT_URL}" \
  "${HEADERS[@]}" \
  -d '{"model_family": "gpt-99", "messages": [{"role": "user", "content": "hi"}]}')
run_test "POST /chat (invalid model_family → 422)" "422" "${CODE}"

# ------- Test 6: Missing messages -------
echo ""
echo "── 6. Missing messages field ──"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${CHAT_URL}" \
  "${HEADERS[@]}" \
  -d '{"model_family": "gpt-4"}')
run_test "POST /chat (missing messages → 422)" "422" "${CODE}"

# ------- Test 7: Empty messages array -------
echo ""
echo "── 7. Empty messages array ──"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${CHAT_URL}" \
  "${HEADERS[@]}" \
  -d '{"model_family": "gpt-4", "messages": []}')
run_test "POST /chat (empty messages → 422)" "422" "${CODE}"

# ------- Test 8: Invalid JSON -------
echo ""
echo "── 8. Invalid JSON body ──"
CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -X POST "${CHAT_URL}" \
  "${HEADERS[@]}" \
  -d 'NOT VALID JSON')
run_test "POST /chat (bad JSON → 422)" "422" "${CODE}"

# ------- Test 9: Correlation ID header (APIM only) -------
if [ -n "${SUB_KEY}" ]; then
  echo ""
  echo "── 9. X-Correlation-Id header present ──"
  CORR=$(curl -s -D - -o /dev/null \
    -X POST "${CHAT_URL}" \
    "${HEADERS[@]}" \
    -d '{"model_family":"gpt-4o","messages":[{"role":"user","content":"test"}]}' \
    | grep -i "X-Correlation-Id" | tr -d '\r')
  if [ -n "${CORR}" ]; then
    echo "  ✅ ${CORR}"
    ((PASS++)); ((TOTAL++))
  else
    echo "  ❌ X-Correlation-Id header not found in response"
    ((FAIL++)); ((TOTAL++))
  fi
fi

# ------- Test 10: APIM rejects missing subscription key (APIM only) -------
if [ -n "${SUB_KEY}" ]; then
  echo ""
  echo "── 10. Missing subscription key → 401 ──"
  CODE=$(curl -s -o /dev/null -w "%{http_code}" \
    -X POST "${TARGET_URL}/api/chat" \
    -H "Content-Type: application/json" \
    -d '{"model_family":"gpt-4o","messages":[{"role":"user","content":"test"}]}')
  run_test "POST /chat (no sub key → 401)" "401" "${CODE}"
fi

echo ""
echo "============================================================"
echo "Phase 1 Validation Results: ${PASS}/${TOTAL} passed, ${FAIL} failed"
echo "============================================================"
if [ "${FAIL}" -gt 0 ]; then
  exit 1
fi
