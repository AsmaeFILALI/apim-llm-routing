# Testing Guide

## Test matrix

| Category | Script | What it validates |
|---|---|---|
| Smoke | `tests/test-curl.sh` | Each model family returns a valid chat completion |
| Routing isolation | `tests/test-routing.sh` | `X-Backend-Pool` header matches expected pool per model family |
| Load distribution | `tests/test-load-distribution.sh` | Multiple backends receive traffic (KQL verification) |
| Negative / error | `tests/test-negative.sh` | Invalid inputs, missing fields, auth failures return correct HTTP codes |

## Running tests

All scripts accept `<APIM_GATEWAY_URL>` and `<SUBSCRIPTION_KEY>` as positional arguments:

```bash
APIM_URL="https://apim-llm-gateway.azure-api.net"
SUB_KEY="<your-subscription-key>"

./tests/test-curl.sh "$APIM_URL" "$SUB_KEY"
./tests/test-routing.sh "$APIM_URL" "$SUB_KEY"
./tests/test-negative.sh "$APIM_URL" "$SUB_KEY"
./tests/test-load-distribution.sh "$APIM_URL" "$SUB_KEY" gpt-4o 10
```

## Routing validation details

The LLM Gateway policy sets `X-Backend-Pool` in the response header. The routing test sends one request per model family directly to `/llm/chat` and verifies:

| model_family | Expected X-Backend-Pool |
|---|---|
| `gpt-4` | `gpt4-pool` |
| `gpt-4o` | `gpt4o-pool` |

## Load distribution verification

APIM does not expose the exact backend *member* in a response header. To verify round-robin:

### Method 1 — KQL query (recommended)

After running `test-load-distribution.sh`, open **Application Insights → Logs** or **Log Analytics** and run:

```kql
ApiManagementGatewayLogs
| where TimeGenerated > ago(15m)
| where ApiId == "llm-gateway-api"
| summarize requestCount = count() by BackendUrl
| order by requestCount desc
```

You should see multiple distinct `BackendUrl` values with roughly equal counts.

### Method 2 — APIM Trace

Enable APIM developer tracing (via `Ocp-Apim-Trace: true` header) and inspect the trace output.  
The trace shows which backend was resolved by the pool.

> **Note:** Tracing requires the request to come from a subscription that has tracing enabled.

### Method 3 — Azure OpenAI response metadata

Compare the `model` field in the Azure OpenAI response across multiple requests.  
If deployments are on different resources, the response may vary slightly.

## Negative test cases

| # | Test case | Expected HTTP code |
|---|---|---|
| 1 | Invalid `model_family` (`gpt-99`) | 422 |
| 2 | Missing `model_family` field | 422 |
| 3 | Missing `messages` field | 422 |
| 4 | Empty `messages` array | 422 |
| 5 | Invalid JSON body | 422 |
| 6 | Missing APIM subscription key | 401 |
| 7 | Wrong HTTP method (GET) | 405 |
| 8 | Temperature out of range (>2.0) | 422 |

> **Notes on expected codes:**
> - 422 errors are returned by FastAPI Pydantic validation.
> - 401 is returned by APIM when subscription key is missing.
> - When testing directly against `/llm/chat` (bypassing the backend), invalid `model_family` returns 400 from the APIM policy.
