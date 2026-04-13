# Internal LLM Gateway — Setup Guide

A step-by-step implementation guide and runbook for configuring the **internal LLM Gateway API** inside Azure API Management (APIM). This document covers both **Infrastructure as Code (Bicep)** and **Azure Portal** approaches.

---

## Table of contents

1. [Purpose and prerequisites](#1-purpose-and-prerequisites)
2. [High-level architecture](#2-high-level-architecture)
3. [Implementation options](#3-implementation-options)
4. [Step-by-step — Azure Portal guide](#4-step-by-step--azure-portal-guide)
5. [Step-by-step — Infrastructure as Code (Bicep)](#5-step-by-step--infrastructure-as-code-bicep)
6. [Detailed policy explanation](#6-detailed-policy-explanation)
7. [Round-robin and backend pool explanation](#7-round-robin-and-backend-pool-explanation)
8. [Required validation steps](#8-required-validation-steps)
9. [Troubleshooting](#9-troubleshooting)
10. [Example end-to-end request](#10-example-end-to-end-request)

---

## 1. Purpose and prerequisites

### What is the internal LLM Gateway?

The internal LLM Gateway is a **dedicated API inside APIM** (base path `/llm`) that acts as an intelligent routing layer between the Python backend and Azure OpenAI. It is not called by external users — it is called exclusively by the backend application code.

When the backend receives a chat completion request, it validates the payload and then forwards it to the LLM Gateway. The Gateway:

1. **Reads** the `model_family` field from the JSON body (e.g. `"gpt-4"`, `"gpt-4o"`)
2. **Routes** the request to the correct backend pool (e.g. `gpt4-pool`, `gpt4o-pool`)
3. **Distributes** traffic across multiple Azure OpenAI deployments using round-robin
4. **Isolates** traffic per model family — a GPT-4 request can never land on a GPT-4o deployment
5. **Authenticates** to Azure OpenAI by forwarding the backend's bearer JWT (no API keys stored)
6. **Retries** on transient failures (HTTP 429 rate limits, 5xx server errors)
7. **Adds observability headers** (`X-Backend-Pool`, `X-Correlation-Id`) for tracing

### How it differs from the Public API

| Aspect | Public Chat API (`/api/chat`) | Internal LLM Gateway (`/llm/chat`) |
|--------|-------------------------------|-------------------------------------|
| Called by | External clients | Python backend only |
| Purpose | Entry point — forwards to App Service | Routes to Azure OpenAI via backend pools |
| Routing logic | None — static backend | Dynamic — reads `model_family`, selects pool |
| Authentication to OpenAI | N/A | JWT forwarded from backend |
| Retry logic | None | 3 retries with exponential backoff |
| Service URL | Static (App Service hostname) | Dynamic (set by policy at runtime) |

### Why APIM matters here

Without APIM, the backend would need to know every Azure OpenAI endpoint, manage API keys, implement retry logic, and handle load balancing in application code. APIM centralises all of this:

- **Routing is configuration, not code.** Adding a new model deployment is a parameter change, not a code change.
- **Credentials stay in Azure.** The App Service managed identity acquires a JWT for Azure OpenAI. APIM forwards the token. No secrets are stored in the backend.
- **Resiliency is built-in.** Retry policies, timeouts, and pool-based distribution are handled at the gateway layer.
- **Observability is automatic.** APIM logs every request, backend selection, and latency to Application Insights.

### Prerequisites

Before configuring the LLM Gateway you need:

| Prerequisite | Details |
|-------------|---------|
| **APIM instance** | An existing Azure API Management service (Developer SKU is fine for PoC). Must have a system-assigned managed identity enabled. |
| **Azure OpenAI resource(s)** | One or more Azure OpenAI accounts with model deployments already created. In this PoC: `aoai-primary` (canadaeast) and `aoai-secondary` (eastus). |
| **Model deployments** | At least one deployment per model family. In this PoC: `gpt4-deployment-01`, `gpt4-deployment-02`, `gpt4o-deployment-01`, `gpt4o-deployment-02`. |
| **Backend application** | The Python FastAPI backend deployed on Azure App Service, configured with the APIM subscription key as an app setting. |
| **RBAC — Cognitive Services OpenAI User** | The **App Service** managed identity must be assigned the `Cognitive Services OpenAI User` role on each Azure OpenAI account. Without this, the forwarded JWT results in `403 Forbidden` from OpenAI. |
| **Azure CLI ≥ 2.61** | Required if deploying via Bicep. Includes the Bicep CLI (≥ 0.28). |
| **Bicep CLI** | Bundled with Azure CLI. Verify with `az bicep version`. |
| **Permissions** | Owner or Contributor + User Access Administrator on the target resource group. Owner is needed if Bicep creates role assignments. |

### What must already exist

The following are **not covered** in this guide (they are deployed separately):

- Resource group
- Log Analytics workspace + Application Insights
- App Service Plan + Web App (the Python backend)
- APIM service instance
- Azure OpenAI accounts and model deployments

This guide focuses only on configuring the **LLM Gateway API, backends, pools, and policies** inside APIM.

---

## 2. High-level architecture

### Architecture diagram

```mermaid
flowchart LR
    subgraph AppService["Azure App Service"]
        Backend["Python Backend<br/>POST /chat"]
    end

    subgraph APIM["Azure API Management"]
        LLMGW["LLM Gateway API<br/>POST /llm/chat"]
        subgraph Pools["Backend Pools"]
            P4["gpt4-pool"]
            P4o["gpt4o-pool"]
        end
    end

    subgraph OpenAI["Azure OpenAI"]
        D41["gpt4-deployment-01<br/>aoai-primary · canadaeast"]
        D42["gpt4-deployment-02<br/>aoai-secondary · eastus"]
        D4o1["gpt4o-deployment-01<br/>aoai-primary · canadaeast"]
        D4o2["gpt4o-deployment-02<br/>aoai-secondary · eastus"]
    end

    Backend -->|"POST /llm/chat<br/>+ subscription key"| LLMGW
    LLMGW -->|"model_family=gpt-4"| P4
    LLMGW -->|"model_family=gpt-4o"| P4o
    P4 ---|round-robin| D41
    P4 ---|round-robin| D42
    P4o ---|round-robin| D4o1
    P4o ---|round-robin| D4o2
```

### Step-by-step flow

```text
1. The Python backend receives a validated chat request from the Public API.

2. The backend calls APIM at POST /llm/chat, sending:
   - The APIM subscription key in the Ocp-Apim-Subscription-Key header
   - A JSON body containing model_family, messages, temperature, max_tokens

3. APIM matches the path /llm → LLM Gateway API, /chat → the LLM Chat
   Completion operation.

4. The operation-level inbound policy runs:
   a. Parse the JSON body and extract model_family
   b. Choose the backend pool:
      - "gpt-4"  → gpt4-pool
      - "gpt-4o" → gpt4o-pool
      - anything else → return 400 Bad Request
   c. Rewrite the URI to "/" (prevents APIM appending /chat to the
      backend URL that already contains /chat/completions)
   d. Inject the api-version query parameter (Azure OpenAI requires it)
   e. Strip model_family from the body (Azure OpenAI does not accept it)
   f. Validate that the caller sent an `Authorization: Bearer <JWT>` header (fail fast with 401 if missing)
      Forward the JWT as-is to Azure OpenAI

5. The backend section forwards the request to one member of the selected
   pool. If the response is 429 or 5xx, it retries up to 3 times with
   exponential backoff.

6. Azure OpenAI returns a chat completion response.

7. The outbound policy adds X-Backend-Pool and X-Correlation-Id headers
   to the response for observability.

8. The response flows back: Azure OpenAI → APIM → Python backend →
   Public API → external client.
```

---

## 3. Implementation options

There are two supported ways to configure the LLM Gateway:

### Option A — Infrastructure as Code (Bicep) — recommended

All APIM configuration is defined declaratively in Bicep templates and deployed with `az deployment group create`. This is the preferred approach because:

- **Repeatable.** Deploy the same configuration to dev, staging, and production.
- **Version-controlled.** All changes go through code review.
- **Idempotent.** Redeploying updates existing resources rather than creating duplicates.
- **Automatable.** Integrates with CI/CD pipelines.

Use this option when:

- You are setting up the environment for the first time
- You need to replicate the configuration across environments
- You want changes tracked in Git

### Option B — Azure Portal (manual)

All APIM configuration is done through the Azure Portal UI. This is useful when:

- You are learning APIM concepts and want to see each configuration screen
- You are troubleshooting a live issue and need to make a quick change
- You are validating a PoC before codifying the setup
- You want to visually inspect what Bicep created

> **Tip:** Even if you deploy with Bicep, use the Portal to verify the result. The two approaches are complementary, not exclusive.

---

## 4. Step-by-step — Azure Portal guide

This section walks through every click required to configure the LLM Gateway manually in the Azure Portal.

### Step 1 — Create the internal LLM Gateway API

1. Open the [Azure Portal](https://portal.azure.com) and navigate to your APIM instance (e.g. `apim-llm-gateway`).
2. In the left menu, click **APIs**.
3. Click **+ Add API**, then select **HTTP** (manually define an HTTP API).
4. Fill in the fields:

   | Field | Value | Explanation |
   |-------|-------|-------------|
   | Display name | `LLM Gateway API` | Human-readable label shown in the portal |
   | Name | `llm-gateway-api` | Internal identifier (no spaces, lowercase) |
   | Description | `Internal LLM routing gateway — called by the backend` | Optional but helpful |
   | Web service URL | *(leave blank)* | The policy sets the backend dynamically |
   | URL scheme | `HTTPS` | Always HTTPS for Azure OpenAI |
   | API URL suffix | `llm` | This becomes the base path: `https://<apim>/llm/...` |
   | Products | Select `llm-gateway-product` (or create one later) | Associates the API with a subscription key |

5. Check **Subscription required** — this ensures only callers with a valid key can use the API.
6. Click **Create**.

**What you just created:** An empty API container that listens on `/llm/...`. It has no operations, backends, or policies yet.

### Step 1b — Add the Chat Completion operation

1. Open the `LLM Gateway API` you just created.
2. Click **+ Add operation**.
3. Fill in:

   | Field | Value | Explanation |
   |-------|-------|-------------|
   | Display name | `LLM Chat Completion` | Label for this operation |
   | Name | `post-llm-chat` | Auto-generated from display name; you can override |
   | Method | `POST` | Chat completions are always POST |
   | URL template | `/chat` | Combined with the API prefix, the full path is `/llm/chat` |
   | Description | `Route chat completion to the correct model-family backend pool.` | Optional |

4. Click **Save**.

**What you just created:** A single operation that matches `POST /llm/chat`. When APIM receives this request, it will look for a policy to decide what to do.

### Step 2 — Create backend definitions

Each Azure OpenAI deployment needs a corresponding **backend** entry in APIM. A backend is a named URL that the policy can reference.

1. In the left menu, click **Backends**.
2. Click **+ Add**.
3. For the first backend:

   | Field | Value |
   |-------|-------|
   | Name | `gpt4-deployment-01` |
   | Type | `Custom URL` |
   | Runtime URL | `https://aoai-primary.openai.azure.com/openai/deployments/gpt4-deployment-01/chat/completions` |
   | Description | `GPT-4 deployment 01 on aoai-primary (canadaeast)` |

4. Under **Authorization**, leave it as-is — authentication is handled by the JWT forwarded from the backend, not on the backend definition.
5. Click **Create**.

Repeat for each deployment:

| Backend name | Runtime URL |
|-------------|-------------|
| `gpt4-deployment-01` | `https://aoai-primary.openai.azure.com/openai/deployments/gpt4-deployment-01/chat/completions` |
| `gpt4-deployment-02` | `https://aoai-secondary.openai.azure.com/openai/deployments/gpt4-deployment-02/chat/completions` |
| `gpt4o-deployment-01` | `https://aoai-primary.openai.azure.com/openai/deployments/gpt4o-deployment-01/chat/completions` |
| `gpt4o-deployment-02` | `https://aoai-secondary.openai.azure.com/openai/deployments/gpt4o-deployment-02/chat/completions` |

> **Important:** Backend URLs must **not** include query strings like `?api-version=2024-10-21`. APIM rejects backend URLs that contain query parameters. The `api-version` is injected by the policy using `<set-query-parameter>`.

**What you just created:** Four named URL references. The policy can now say "forward this request to `gpt4-deployment-01`" instead of hardcoding URLs.

### Step 3 — Create backend pools

A backend pool groups multiple individual backends so APIM can distribute traffic across them.

1. In the left menu, click **Backends**.
2. Click **+ Add**.
3. For the GPT-4 pool:

   | Field | Value |
   |-------|-------|
   | Name | `gpt4-pool` |
   | Type | `Pool` |
   | Description | `GPT-4 round-robin pool` |

4. Under **Pool members**, add:
   - `gpt4-deployment-01` — Priority: `1`, Weight: `1`
   - `gpt4-deployment-02` — Priority: `1`, Weight: `1`

5. Click **Create**.

Repeat for the GPT-4o pool:

| Pool | Members |
|------|---------|
| `gpt4-pool` | `gpt4-deployment-01`, `gpt4-deployment-02` |
| `gpt4o-pool` | `gpt4o-deployment-01`, `gpt4o-deployment-02` |

**How round-robin works:** When all members have `priority: 1` and `weight: 1`, APIM distributes requests evenly across them. Each member gets approximately the same number of requests over time. This is the round-robin equivalent.

**Traffic isolation:** Each pool only contains deployments of one model family. The routing policy selects which pool to use — there is no way for a GPT-4 request to end up on a GPT-4o deployment.

### Step 3b — Create a product and link APIs (OPTIONNAL FOR NOW)

A **product** in APIM is a container that groups one or more APIs and governs access through **subscriptions**. When a developer (or a backend service) wants to call an API, they subscribe to the product and receive a **subscription key**. Without a product, there is no subscription key to enforce.

#### Why products matter

- **Access control.** Only subscribers can call the APIs in the product.
- **Key management.** Each subscription gets a primary and secondary key. You can rotate keys independently.
- **Grouping.** You can put related APIs together (e.g. both the Public Chat API and the LLM Gateway) so one subscription key works for both. Or you can separate them into different products for tighter isolation.
- **Quotas and rate limits.** Products are where you configure call-rate limits and usage quotas.

#### Create the product

1. In the APIM left menu, click **Products**.
2. Click **+ Add**.
3. Fill in the fields:

   | Field | Value | Explanation |
   |-------|-------|-------------|
   | Display name | `LLM Gateway Product` | Human-readable label |
   | Id | `llm-gateway-product` | Internal identifier (auto-generated from display name; you can override) |
   | Description | `Bundles the Public Chat API and the LLM Gateway for the PoC.` | Optional |
   | State | **Published** | Must be Published for the APIs to be callable. Draft products are invisible to subscribers. |
   | Requires subscription | **Yes** (checked) | This is the critical setting — it means every API call must include a subscription key |
   | Requires approval | **No** (unchecked) | For PoC, subscriptions are auto-approved. In production, check this so an admin must approve each subscription. |

4. Click **Create**.

#### Link APIs to the product

1. Open the `LLM Gateway Product` you just created.
2. Click **APIs** in the left submenu.
3. Click **+ Add API**.
4. Select **LLM Gateway API** and click **Add**.
5. Repeat to add **Public Chat API** if it is not already linked.

Both APIs are now governed by the same product. Any subscription key for this product grants access to both `/api/chat` and `/llm/chat`.

> **Security note for production:** Consider creating **separate products** — one for external clients (containing only the Public Chat API) and one for the backend (containing only the LLM Gateway). This way, an external client's subscription key cannot be used to call `/llm/chat` directly. See the security hardening recommendations in the [Troubleshooting](#9-troubleshooting) section.

#### Create a subscription

1. In the APIM left menu, click **Subscriptions**.
2. Click **+ Add subscription**.
3. Fill in:

   | Field | Value | Explanation |
   |-------|-------|-------------|
   | Name | `llm-gateway-product-subscription` | An identifier for this subscription |
   | Display name | `LLM Gateway Subscription` | Human-readable label |
   | Product | `LLM Gateway Product` | The product to subscribe to |
   | Allow tracing | **Yes** | Enables API tracing for debugging (disable in production) |

4. Click **Create**.
5. After creation, click on the subscription to view its **Primary key** and **Secondary key**.

   > Copy the primary key — you will need it for the backend's `APIM_SUBSCRIPTION_KEY` app setting and for testing with curl.

#### How subscription enforcement works

When `subscriptionRequired: true` is set on an API (as we did in Step 1), APIM checks **every incoming request** for a valid subscription key:

1. The caller must send the key in the `Ocp-Apim-Subscription-Key` header (or as a `subscription-key` query parameter).
2. APIM validates the key belongs to an active subscription that includes the target API's product.
3. If the key is missing or invalid, APIM immediately returns `401 Unauthorized` with the message `"Access denied due to missing subscription key"`.
4. The request never reaches the backend or the policy.

This is the **minimum viable security** for any APIM API. It prevents anonymous access but does not verify caller identity (any holder of the key is treated equally).

### Step 4 — Set the API-level policy (passthrough)

The API-level policy must be a simple passthrough. All routing logic lives at the **operation** level.

> **Why?** If the routing policy (which reads the request body) is placed at both the API level and the operation level, APIM executes both. The API-level policy consumes the body first, and the operation-level policy finds an empty body, causing a `400 Bad Request`. Placing a passthrough at the API level and the routing logic at the operation level avoids this.

1. Navigate to **APIs** → **LLM Gateway API**.
2. Click on the **All operations** row (the top-level item, not an individual operation).
3. Click the **</>** (policy editor) icon in the **Inbound processing** section.
4. Replace the entire policy with:

```xml
<policies>
  <inbound>
    <base />
  </inbound>
  <backend>
    <base />
  </backend>
  <outbound>
    <base />
  </outbound>
  <on-error>
    <base />
  </on-error>
</policies>
```

5. Click **Save**.

### Step 5 — Configure the operation-level routing policy

This is the core of the LLM Gateway — the policy that reads `model_family`, chooses a pool, transforms the body, validates the bearer token, and adds observability headers.

1. Navigate to **APIs** → **LLM Gateway API** → **LLM Chat Completion** (the `POST /chat` operation).
2. Click the **</>** (policy editor) icon in the **Inbound processing** section.
3. Paste the full policy XML below.

> **Critical note on the editor:** When pasting, APIM may offer two formats. Use **XML** (not "Code View" or "Raw XML"). The `xml` format allows APIM to correctly interpret C# expressions with `<` and `>` characters. Using `rawxml` would double-encode these characters, breaking the policy.

Here is the complete policy to paste:

```xml
<policies>
  <inbound>
    <base />

    <!-- ── Extract model_family from the request body ── -->
    <set-variable name="requestBody"
                  value="@(context.Request.Body.As<JObject>(preserveContent: true))" />
    <set-variable name="modelFamily" value="@{
      var body = (JObject)context.Variables["requestBody"];
      return body["model_family"]?.ToString() ?? "";
    }" />

    <!-- ── Correlation ID ── -->
    <set-header name="X-Correlation-Id" exists-action="skip">
      <value>@(context.RequestId.ToString())</value>
    </set-header>

    <!-- ── Route to the correct backend pool ── -->
    <choose>
      <when condition="@(context.Variables.GetValueOrDefault<string>("modelFamily") == "gpt-4")">
        <set-backend-service backend-id="gpt4-pool" />
        <set-variable name="selectedPool" value="gpt4-pool" />
      </when>
      <when condition="@(context.Variables.GetValueOrDefault<string>("modelFamily") == "gpt-4o")">
        <set-backend-service backend-id="gpt4o-pool" />
        <set-variable name="selectedPool" value="gpt4o-pool" />
      </when>
      <otherwise>
        <return-response>
          <set-status code="400" reason="Bad Request" />
          <set-header name="Content-Type" exists-action="override">
            <value>application/json</value>
          </set-header>
          <set-body>@{
            var family = context.Variables.GetValueOrDefault<string>("modelFamily");
            return new JObject(
              new JProperty("error", new JObject(
                new JProperty("code", "invalid_model_family"),
                new JProperty("message",
                  $"model_family '{family}' is not supported. Allowed values: gpt-4, gpt-4o")
              ))
            ).ToString();
          }</set-body>
        </return-response>
      </otherwise>
    </choose>

    <!-- ── Rewrite URI so APIM does not append the operation suffix ── -->
    <rewrite-uri template="/" copy-unmatched-params="true" />

    <!-- ── Ensure api-version is present for Azure OpenAI ── -->
    <set-query-parameter name="api-version" exists-action="skip">
      <value>2024-10-21</value>
    </set-query-parameter>

    <!-- ── Strip model_family — Azure OpenAI does not expect it ── -->
    <set-body>@{
      var body = (JObject)context.Variables["requestBody"];
      body.Remove("model_family");
      return body.ToString();
    }</set-body>

    <!-- ── JWT FORWARDING ── -->
    <!-- The inbound Authorization: Bearer <JWT> header is preserved and
         forwarded to the Azure OpenAI backend as-is. -->
  </inbound>

  <backend>
    <!-- Retry on transient failures (429 / 5xx) -->
    <retry condition="@(context.Response.StatusCode == 429 || context.Response.StatusCode >= 500)"
           count="3"
           interval="1"
           max-interval="10"
           delta="2"
           first-fast-retry="true">
      <forward-request buffer-request-body="true" timeout="60" />
    </retry>
  </backend>

  <outbound>
    <base />
    <set-header name="X-Backend-Pool" exists-action="override">
      <value>@(context.Variables.GetValueOrDefault<string>("selectedPool", "unknown"))</value>
    </set-header>
    <set-header name="X-Correlation-Id" exists-action="override">
      <value>@(context.RequestId.ToString())</value>
    </set-header>
    <set-header name="X-Backend-Id" exists-action="override">
      <value>@(context.Request.Url.Host)</value>
    </set-header>
  </outbound>

  <on-error>
    <base />
    <set-header name="X-Correlation-Id" exists-action="override">
      <value>@(context.RequestId.ToString())</value>
    </set-header>
    <set-header name="X-Backend-Pool" exists-action="override">
      <value>@(context.Variables.GetValueOrDefault<string>("selectedPool", "unknown"))</value>
    </set-header>
    <return-response>
      <set-status code="502" reason="Bad Gateway" />
      <set-header name="Content-Type" exists-action="override">
        <value>application/json</value>
      </set-header>
      <set-body>@{
        return new JObject(
          new JProperty("error", new JObject(
            new JProperty("code", "llm_gateway_error"),
            new JProperty("message", "LLM gateway error: " + context.LastError.Message),
            new JProperty("pool",
              context.Variables.GetValueOrDefault<string>("selectedPool", "unknown"))
          ))
        ).ToString();
      }</set-body>
    </return-response>
  </on-error>
</policies>
```

4. Click **Save**.

### Step 6 — Assign RBAC (App Service managed identity → Azure OpenAI)

The policy forwards the backend's JWT to Azure OpenAI. For this to work, the **App Service managed identity** needs the **Cognitive Services OpenAI User** role on each Azure OpenAI account.

1. Navigate to each Azure OpenAI resource (e.g. `aoai-primary`).
2. Click **Access control (IAM)** → **+ Add** → **Add role assignment**.
3. Search for **Cognitive Services OpenAI User** and select it.
4. Click **Next**, choose **Managed identity**, then **+ Select members**.
5. Filter by **App Service**, select your App Service instance (`app-llm-gateway`), and click **Select**.
6. Click **Review + assign**.

Repeat for every Azure OpenAI account (`aoai-primary`, `aoai-secondary`).

Alternatively, use Azure CLI:

```bash
APP_MI=$(az webapp show -g rg-llm-gateway -n app-llm-gateway \
  --query identity.principalId -o tsv)

for AOAI_NAME in aoai-primary aoai-secondary; do
  AOAI_ID=$(az cognitiveservices account show -g rg-llm-gateway -n $AOAI_NAME --query id -o tsv)
  az role assignment create \
    --assignee-object-id "$APP_MI" \
    --assignee-principal-type ServicePrincipal \
    --role "Cognitive Services OpenAI User" \
    --scope "$AOAI_ID"
done
```

### Step 7 — Test the configuration

#### Using the APIM Test tab

1. Go to **APIs** → **LLM Gateway API** → **LLM Chat Completion**.
2. Click the **Test** tab.
3. Add the header: `Content-Type: application/json`.
4. In the **Request body**, paste:

```json
{
  "model_family": "gpt-4",
  "messages": [
    {"role": "user", "content": "Say hello."}
  ],
  "temperature": 0.2,
  "max_tokens": 50
}
```

5. Click **Send**.
6. Check the response:
   - **200 OK** with a chat completion → success.
   - Check response headers for `X-Backend-Pool: gpt4-pool`.

#### Enabling APIM Tracing

Tracing gives you a detailed step-by-step breakdown of what the policy did.

1. In the **Test** tab, check **Enable tracing** (or add the header `Ocp-Apim-Trace: true`).
2. Send the request.
3. In the response section, click the **Trace** tab.
4. Look for:
   - `set-variable` — confirms `modelFamily` was extracted correctly.
   - `set-backend-service` — confirms the correct pool was selected.
   - `forward-request` — shows which backend member received the request.
   - The `Authorization` header — should show the Bearer token forwarded from the backend.

#### Using curl

```bash
APIM_URL="https://apim-llm-gateway.azure-api.net"
SUB_KEY="<your-subscription-key>"

curl -s -D - -X POST "${APIM_URL}/llm/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d '{
    "model_family": "gpt-4",
    "messages": [{"role": "user", "content": "Hello"}],
    "temperature": 0.2,
    "max_tokens": 50
  }'
```

Check the response headers for `X-Backend-Pool: gpt4-pool`.

---

## 5. Step-by-step — Infrastructure as Code (Bicep)

This section explains how to implement the same LLM Gateway configuration using Bicep. All resources are already implemented in this repository.

### Repository file structure

```text
infra/
├── main.bicep                    # Orchestration — wires all modules and parameters
├── main.parameters.json          # Deployment parameters (backends, pools, models)
└── modules/
    ├── monitoring.bicep           # Log Analytics + App Insights
    ├── app-service.bicep          # App Service Plan + Web App
    ├── apim.bicep                 # APIM service instance
    ├── apim-apis.bicep            # APIs, operations, policies ← LLM Gateway defined here
    ├── apim-backends.bicep        # Backend entries + backend pools
    ├── openai.bicep               # Azure OpenAI accounts + model deployments
    └── identity.bicep             # RBAC role assignments (App Service → OpenAI)

policies/
├── public-api-policy.xml          # Policy for the Public Chat API
└── llm-gateway-policy.xml         # Policy for the LLM Gateway ← routing logic lives here
```

**Why this structure?** Each Bicep module has a single responsibility. The `main.bicep` orchestrator wires them together with explicit dependencies. Policy XML files are stored separately so they can be reviewed and edited without touching Bicep. The `loadTextContent()` function in Bicep loads the XML at deployment time.

### Step-by-step Bicep walkthrough

#### 5.1 — Define the LLM Gateway API and operation

**File:** `infra/modules/apim-apis.bicep`

The API is defined as a Bicep resource of type `Microsoft.ApiManagement/service/apis`:

```bicep
resource llmGatewayApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apimService
  name: 'llm-gateway-api'
  properties: {
    displayName: 'LLM Gateway API'
    path: 'llm'                      // Base path → /llm/...
    protocols: ['https']
    subscriptionRequired: true
    subscriptionKeyParameterNames: {
      header: 'Ocp-Apim-Subscription-Key'
      query: 'subscription-key'
    }
    // No serviceUrl — the policy selects the backend at runtime
  }
}
```

Key points:

- **`path: 'llm'`** — all operations under this API sit at `/llm/...`.
- **No `serviceUrl`** — unlike the Public API (which points to the App Service), the LLM Gateway has no static destination. The policy selects the backend pool dynamically.
- **`subscriptionRequired: true`** — the backend must send a subscription key.

The operation is a child resource:

```bicep
resource llmChatOp 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: llmGatewayApi
  name: 'post-llm-chat'
  properties: {
    displayName: 'LLM Chat Completion'
    method: 'POST'
    urlTemplate: '/chat'              // Full path: POST /llm/chat
    description: 'Route chat completion to the correct model-family backend pool.'
  }
}
```

#### 5.2 — Apply the API-level passthrough policy

A passthrough policy at the API level ensures no logic runs before the operation-level policy:

```bicep
resource llmGatewayApiPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: llmGatewayApi
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><base /></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
  }
}
```

This is critical. Without this, APIM inherits any product-level or global policies and may execute them at the API level. The explicit passthrough ensures only `<base />` runs.

#### 5.3 — Apply the operation-level routing policy

The actual routing policy is loaded from a file:

```bicep
resource llmChatOpPolicy 'Microsoft.ApiManagement/service/apis/operations/policies@2024-05-01' = {
  parent: llmChatOp
  name: 'policy'
  properties: {
    format: 'xml'                      // NOT 'rawxml' — see note below
    value: loadTextContent('../../policies/llm-gateway-policy.xml')
  }
}
```

> **Critical: `format: 'xml'` vs `format: 'rawxml'`.**
> The policy XML contains C# expressions with `<` and `>` operators (e.g. `Body.As<JObject>`, `GetValueOrDefault<string>`). When using `rawxml`, Bicep passes these characters as-is and APIM may double-encode them (`<` → `&lt;` → `&amp;lt;`), breaking the expressions. Using `xml` tells APIM to interpret the content as a policy document and handle encoding correctly.

**File:** `policies/llm-gateway-policy.xml` — see the full policy in [Step 5 of the Portal guide](#step-5--configure-the-operation-level-routing-policy) above. The file used in this repository is identical.

#### 5.4 — Define backends

**File:** `infra/modules/apim-backends.bicep`

Each Azure OpenAI deployment is registered as an individual backend:

```bicep
resource backendResources 'Microsoft.ApiManagement/service/backends@2024-05-01' = [
  for backend in backends: {
    parent: apimService
    name: backend.name
    properties: {
      url: backend.url               // e.g. https://aoai-primary.openai.../chat/completions
      protocol: 'http'               // Protocol type, not the scheme (HTTPS is still used)
      description: backend.description
      type: 'Single'
      tls: {
        validateCertificateChain: true
        validateCertificateName: true
      }
    }
  }
]
```

The actual backend definitions are passed as parameters from `main.parameters.json`:

```json
{
  "name": "gpt4-deployment-01",
  "url": "https://aoai-primary.openai.azure.com/openai/deployments/gpt4-deployment-01/chat/completions",
  "modelFamily": "gpt-4",
  "description": "gpt-4.1 — gpt4-deployment-01 on aoai-primary"
}
```

> **No query strings in URLs.** The backend URL ends at `/chat/completions` — the `?api-version=` is injected by the policy. APIM rejects backend registration if the URL contains query parameters.

#### 5.5 — Define backend pools

Pools are also backend resources, but with `type: 'Pool'`:

```bicep
resource poolResources 'Microsoft.ApiManagement/service/backends@2024-05-01' = [
  for pool in backendPools: {
    parent: apimService
    name: pool.name
    properties: {
      description: pool.description
      type: 'Pool'
      pool: {
        services: [
          for memberName in pool.members: {
            id: resourceId(
              'Microsoft.ApiManagement/service/backends',
              apimServiceName,
              memberName
            )
            priority: 1              // Same priority = all active
            weight: 1                // Same weight = equal distribution
          }
        ]
      }
    }
    dependsOn: [backendResources]    // Pools reference individual backends
  }
]
```

Pool definitions in `main.parameters.json`:

```json
{
  "name": "gpt4-pool",
  "description": "GPT-4 round-robin pool",
  "members": ["gpt4-deployment-01", "gpt4-deployment-02"]
}
```

#### 5.5b — Define the product, link APIs, and require subscriptions

A **product** groups APIs and enforces subscription-key access. In Bicep, you create the product, then create child resources that link each API to it.

**File:** `infra/modules/apim-apis.bicep`

##### Create the product

```bicep
resource product 'Microsoft.ApiManagement/service/products@2024-05-01' = {
  parent: apimService
  name: 'llm-gateway-product'
  properties: {
    displayName: 'LLM Gateway Product'
    description: 'Bundles the Public Chat API and the LLM Gateway for the PoC.'
    subscriptionRequired: true        // ← Callers MUST send a subscription key
    approvalRequired: false           // Auto-approve subscriptions (PoC only)
    state: 'published'                // Must be 'published' for APIs to be callable
  }
}
```

| Property | Meaning |
|----------|----------|
| `subscriptionRequired: true` | Every request to any API in this product must include an `Ocp-Apim-Subscription-Key` header. Without a valid key, APIM returns `401 Unauthorized`. |
| `approvalRequired: false` | New subscriptions are automatically active. Set to `true` in production so an admin must approve each subscription. |
| `state: 'published'` | The product (and its APIs) are live and callable. Use `'notPublished'` to hide APIs during development. |

##### Link APIs to the product

Create a `products/apis` child resource for each API you want to include:

```bicep
resource productPublicLink 'Microsoft.ApiManagement/service/products/apis@2024-05-01' = {
  parent: product
  name: publicApi.name               // Links the Public Chat API to this product
}

resource productLlmLink 'Microsoft.ApiManagement/service/products/apis@2024-05-01' = {
  parent: product
  name: llmGatewayApi.name            // Links the LLM Gateway API to this product
}
```

Once linked, any subscription key for this product grants access to both APIs. The product acts as the single point of access control.

##### How subscription enforcement flows through Bicep

Subscription enforcement is configured at **two levels** that work together:

1. **Product level — `subscriptionRequired: true`** on the product resource. This declares the product's policy: all APIs inside require a key.
2. **API level — `subscriptionRequired: true`** on each API resource (already set in section 5.1). This is a per-API override. Even if an API is added to a product that does not require subscriptions, the API itself still demands one.

Both are set to `true` in this PoC, providing defense in depth. If someone accidentally removes the API from the product, the API-level setting still blocks anonymous access.

##### Creating a subscription via CLI (post-deployment)

Bicep creates the product but does **not** create a subscription with keys (there is no declarative way to generate secret keys). After deployment, create one using the ARM REST API:

```bash
APIM_ID=$(az apim show -g rg-llm-gateway -n apim-llm-gateway --query id -o tsv)

# Create a subscription
az rest --method put \
  --url "${APIM_ID}/subscriptions/llm-gateway-sub?api-version=2024-05-01" \
  --body '{
    "properties": {
      "scope": "'"${APIM_ID}"'/products/llm-gateway-product",
      "displayName": "LLM Gateway Subscription",
      "state": "active"
    }
  }'

# Retrieve the primary key
az rest --method post \
  --url "${APIM_ID}/subscriptions/llm-gateway-sub/listSecrets?api-version=2024-05-01" \
  --query primaryKey -o tsv
```

Store the primary key as the App Service `APIM_SUBSCRIPTION_KEY` setting:

```bash
az webapp config appsettings set -g rg-llm-gateway -n app-llm-gateway \
  --settings APIM_SUBSCRIPTION_KEY="<the-key-from-above>"
```

> **Security note for production:** Create **two separate products** — one for external clients (Public Chat API only) and one for the backend (LLM Gateway only). This ensures an external client's subscription key cannot reach `/llm/chat` directly.

#### 5.6 — RBAC role assignments

**File:** `infra/modules/identity.bicep`

```bicep
var cognitiveServicesOpenAIUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'     // Built-in role GUID
)

resource appServiceRoleAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for (accountId, idx) in openaiAccountResourceIds: {
    name: guid(accountId, appServicePrincipalId, cognitiveServicesOpenAIUserRoleId)
    scope: resourceGroup()
    properties: {
      principalId: appServicePrincipalId
      roleDefinitionId: cognitiveServicesOpenAIUserRoleId
      principalType: 'ServicePrincipal'
    }
  }
]
```

> **Known issue:** Bicep role assignments may fail with `RequestConflict` if the assignment already exists (e.g. from a previous deployment). This is a transient conflict. Workaround: assign roles manually using `az role assignment create` (see Step 6 in the Portal guide).

#### 5.7 — Deploy

```bash
# Navigate to the infra directory
cd infra

# Deploy all resources (including the LLM Gateway)
az deployment group create \
  --resource-group rg-llm-gateway \
  --template-file main.bicep \
  --parameters @main.parameters.json \
  --parameters apimPublisherEmail='admin@example.com'
```

What this command does:

- Reads `main.bicep` and all referenced modules.
- Substitutes parameter values from `main.parameters.json`.
- Compares the desired state with existing resources in Azure.
- Creates new resources or updates existing ones (idempotent).
- Output includes `apimGatewayUrl`, `apimServiceName`, and OpenAI endpoints.

To deploy only a single module (e.g. just the APIs and policies):

```bash
# This is NOT recommended — modules have dependencies.
# Always deploy from main.bicep to ensure correct ordering.
```

The `main.bicep` orchestrator ensures modules deploy in the right order via `dependsOn`:

```text
monitoring → appService → apim → apimBackends → apimApis → identity
```

---

## 6. Detailed policy explanation

This section explains every part of the LLM Gateway policy in beginner-friendly terms. The policy lives in `policies/llm-gateway-policy.xml`.

### Policy structure overview

Every APIM policy has four sections that execute in order:

```text
┌──────────────┐
│   INBOUND    │  Runs BEFORE the request reaches the backend.
│              │  This is where routing, body parsing, and auth happen.
├──────────────┤
│   BACKEND    │  Controls HOW the request is sent to the backend.
│              │  This is where retry logic lives.
├──────────────┤
│   OUTBOUND   │  Runs AFTER the backend responds, BEFORE the response
│              │  reaches the caller. Used for adding headers.
├──────────────┤
│   ON-ERROR   │  Runs if anything throws an exception.
│              │  Returns a structured JSON error.
└──────────────┘
```

### 6.1 — Request parsing (`<set-variable>`)

```xml
<set-variable name="requestBody"
              value="@(context.Request.Body.As<JObject>(preserveContent: true))" />
<set-variable name="modelFamily" value="@{
  var body = (JObject)context.Variables["requestBody"];
  return body["model_family"]?.ToString() ?? "";
}" />
```

**What this does:**

1. `context.Request.Body.As<JObject>()` reads the raw JSON body and parses it into a C# `JObject` (like a dictionary). The `preserveContent: true` parameter is critical — without it, reading the body here would consume it and later steps (like `<set-body>`) would find the body empty.
2. The second variable extracts the `model_family` field. If the field is missing, it defaults to an empty string (which will fall through to the `<otherwise>` error branch).

### 6.2 — Routing logic (`<choose>`)

```xml
<choose>
  <when condition="@(... == "gpt-4")">
    <set-backend-service backend-id="gpt4-pool" />
    <set-variable name="selectedPool" value="gpt4-pool" />
  </when>
  <when condition="@(... == "gpt-4o")">
    <set-backend-service backend-id="gpt4o-pool" />
    <set-variable name="selectedPool" value="gpt4o-pool" />
  </when>
  <otherwise>
    <return-response> ... 400 error ... </return-response>
  </otherwise>
</choose>
```

**What this does:**

The `<choose>` block works like an `if / else if / else` chain:

- If `modelFamily` is `"gpt-4"` → route to `gpt4-pool`.
- If `modelFamily` is `"gpt-4o"` → route to `gpt4o-pool`.
- If neither matches → immediately return a `400 Bad Request` error. The request never reaches any backend.

The `selectedPool` variable is saved for later use in response headers (observability).

### 6.3 — Backend assignment (`<set-backend-service>`)

```xml
<set-backend-service backend-id="gpt4-pool" />
```

**What this does:**

This single directive tells APIM: *"For this request, instead of using the default service URL, use the backend named `gpt4-pool`."*

Since `gpt4-pool` is a **pool** (not a single backend), APIM automatically selects one member from the pool based on priority and weight settings. The caller (the policy) does not need to know which specific member is chosen.

### 6.4 — URI rewriting (`<rewrite-uri>`)

```xml
<rewrite-uri template="/" copy-unmatched-params="true" />
```

**What this does:**

When the request arrives at `POST /llm/chat`, APIM knows the API base path is `/llm` and the operation template is `/chat`. By default, APIM appends the operation suffix (`/chat`) to the backend URL. But the backend URL already ends with `/chat/completions`. Without rewriting, the final URL would be:

```text
https://aoai-primary.../chat/completions/chat  ← WRONG (404)
```

The `<rewrite-uri template="/" />` directive tells APIM: *"Replace the path suffix with just `/`."* The final URL becomes:

```text
https://aoai-primary.../chat/completions       ← CORRECT
```

### 6.5 — Query parameter injection (`<set-query-parameter>`)

```xml
<set-query-parameter name="api-version" exists-action="skip">
  <value>2024-10-21</value>
</set-query-parameter>
```

**What this does:**

Azure OpenAI requires `?api-version=2024-10-21` on every request. Since backend URLs cannot contain query strings (APIM rejects them), the policy injects it. The `exists-action="skip"` means: if the caller already included `api-version`, keep their value; otherwise add ours.

### 6.6 — Body transformation (`<set-body>`)

```xml
<set-body>@{
  var body = (JObject)context.Variables["requestBody"];
  body.Remove("model_family");
  return body.ToString();
}</set-body>
```

**What this does:**

Azure OpenAI's chat completions API does not accept a `model_family` field. If you send it, Azure OpenAI returns a `400` error. This directive removes `model_family` from the body before forwarding. The remaining fields (`messages`, `temperature`, `max_tokens`) pass through unchanged.

### 6.7 — Authentication (JWT forwarding)

The policy validates that the caller sent an `Authorization: Bearer <JWT>` header and forwards it to Azure OpenAI unchanged.

```xml
<!-- Validate bearer token presence -->
<set-variable name="inboundAuthHeader"
              value="@(context.Request.Headers.GetValueOrDefault(&quot;Authorization&quot;, &quot;&quot;))" />
<choose>
  <when condition="@(!((string)context.Variables[&quot;inboundAuthHeader&quot;])
        .StartsWith(&quot;Bearer &quot;, StringComparison.OrdinalIgnoreCase))">
    <return-response>
      <set-status code="401" reason="Unauthorized" />
      <!-- ... error body ... -->
    </return-response>
  </when>
</choose>
<!-- The Authorization header passes through to the backend unchanged -->
```

**What this does:**

The Python backend acquires a JWT for `https://cognitiveservices.azure.com` using its App Service managed identity and sends it in the `Authorization` header. APIM validates the header is present (returning `401` if missing) and forwards it to Azure OpenAI. This means:

- No API keys for Azure OpenAI are stored anywhere.
- Authentication is handled by the calling service's identity — if the App Service MI is deleted or the role assignment is removed, requests fail with `403`.
- The token is acquired and cached by `DefaultAzureCredential` in the backend code.

### 6.8 — Retry logic (`<retry>`)

```xml
<retry condition="@(context.Response.StatusCode == 429 || context.Response.StatusCode >= 500)"
       count="3" interval="1" max-interval="10" delta="2" first-fast-retry="true">
  <forward-request buffer-request-body="true" timeout="60" />
</retry>
```

**What this does:**

| Parameter | Value | Meaning |
|-----------|-------|---------|
| `condition` | `429 or >= 500` | Retry only on rate limits (429) or server errors (5xx) |
| `count` | 3 | Maximum 3 retry attempts |
| `interval` | 1s | First retry after 1 second |
| `max-interval` | 10s | No retry waits longer than 10 seconds |
| `delta` | 2s | Each subsequent wait increases by 2 seconds |
| `first-fast-retry` | true | The very first retry happens immediately (no wait) |
| `buffer-request-body` | true | Keeps the body in memory so it can be re-sent on retries |
| `timeout` | 60s | Each individual attempt times out after 60 seconds |

Retry sequence: immediate → 1s → 3s → (give up).

### 6.9 — Response headers (outbound)

```xml
<set-header name="X-Backend-Pool" exists-action="override">
  <value>@(context.Variables.GetValueOrDefault<string>("selectedPool", "unknown"))</value>
</set-header>
<set-header name="X-Correlation-Id" exists-action="override">
  <value>@(context.RequestId.ToString())</value>
</set-header>
<set-header name="X-Backend-Id" exists-action="override">
  <value>@(context.Request.Url.Host)</value>
</set-header>
```

**What this does:**

Three headers are added to every response:

| Header | Purpose |
|--------|---------|
| `X-Backend-Pool` | Which pool was selected (e.g. `gpt4-pool`). Use this to verify routing. |
| `X-Correlation-Id` | Unique ID for this request. Use for end-to-end tracing in Application Insights. |
| `X-Backend-Id` | The hostname of the backend that handled the request. Useful for identifying which OpenAI deployment was used. |

### 6.10 — Error handling (on-error)

```xml
<on-error>
  <return-response>
    <set-status code="502" reason="Bad Gateway" />
    <set-body>@{
      return new JObject(
        new JProperty("error", new JObject(
          new JProperty("code", "llm_gateway_error"),
          new JProperty("message", "LLM gateway error: " + context.LastError.Message),
          new JProperty("pool", context.Variables.GetValueOrDefault<string>("selectedPool", "unknown"))
        ))
      ).ToString();
    }</set-body>
  </return-response>
</on-error>
```

**What this does:**

If any unhandled exception occurs (e.g. backend timeout, network error, invalid policy expression), this block catches it and returns a structured JSON error with:

- HTTP status `502 Bad Gateway`.
- Error code: `llm_gateway_error`.
- The actual error message from APIM (`context.LastError.Message`).
- The pool that was being used when the error occurred.

This ensures the backend always receives a parseable JSON error, never a raw APIM HTML error page.

---

## 7. Round-robin and backend pool explanation

### What is a backend pool?

A backend pool is a logical grouping of individual backends that serve the same purpose. Instead of the policy saying *"send this request to gpt4-deployment-01"*, it says *"send this request to gpt4-pool"* — and APIM picks one member automatically.

### What is round-robin?

Round-robin is a distribution strategy where requests are spread evenly across pool members. Request 1 goes to member A, request 2 to member B, then back to A, and so on.

APIM does not implement strict round-robin. Instead it uses **weight-based distribution**:

```
priority: 1, weight: 1   →   ≈50% of traffic
priority: 1, weight: 1   →   ≈50% of traffic
```

When all members have the same priority and weight, each gets approximately the same number of requests over time. For practical purposes, this behaves like round-robin.

### Pool member configuration

```mermaid
graph TD
    subgraph "gpt4-pool (2 members)"
        G4A["gpt4-deployment-01<br/>aoai-primary · canadaeast<br/>priority: 1, weight: 1"]
        G4B["gpt4-deployment-02<br/>aoai-secondary · eastus<br/>priority: 1, weight: 1"]
    end

    subgraph "gpt4o-pool (2 members)"
        G4OA["gpt4o-deployment-01<br/>aoai-primary · canadaeast<br/>priority: 1, weight: 1"]
        G4OB["gpt4o-deployment-02<br/>aoai-secondary · eastus<br/>priority: 1, weight: 1"]
    end

    LLM["APIM LLM Gateway<br/>reads model_family"]
    LLM -->|"gpt-4"| G4A
    LLM -->|"gpt-4"| G4B
    LLM -->|"gpt-4o"| G4OA
    LLM -->|"gpt-4o"| G4OB
```

### Why pools improve resiliency

1. **Load distribution.** Each Azure OpenAI deployment has its own rate limit (TPM — tokens per minute). Spreading traffic across two deployments in different regions doubles the total available throughput.

2. **Regional resilience.** If the Canada East region has a transient issue, the East US deployment in the same pool can continue serving requests. Combined with the retry policy, a failed request to one member can succeed on retry against another.

3. **Abstraction.** The Python backend has no idea how many deployments exist. It just sends `model_family: "gpt-4"` and APIM handles the rest. You can add a third member to `gpt4-pool` by updating `main.parameters.json` — zero code changes.

### Traffic isolation

A critical design rule: **GPT-4 requests never go to GPT-4o deployments, and vice versa.**

| If `model_family` is... | APIM selects pool... | Which only contains... |
|------------------------|---------------------|----------------------|
| `gpt-4` | `gpt4-pool` | GPT-4 deployments |
| `gpt-4o` | `gpt4o-pool` | GPT-4o deployments |

This isolation is enforced by the `<choose>` block. There is no configuration path where a GPT-4 request could accidentally land on a GPT-4o deployment.

### Customising distribution

**Unequal weights:** If one deployment has a higher TPM quota (e.g. 20K vs 10K), set its weight to `2` while others remain `1`. That member receives approximately double the traffic.

**Active-passive:** Use different priority values. Priority `1` members are preferred. Priority `2` members are used only when all priority `1` members fail. This is useful for cross-region failover.

---

## 8. Required validation steps

Use this checklist after completing the configuration (whether via Portal or Bicep):

### API and operation

- [ ] LLM Gateway API exists in APIM (name: `llm-gateway-api`, path: `/llm`)
- [ ] POST `/chat` operation exists under the API
- [ ] API has `subscriptionRequired: true`
- [ ] API has no `serviceUrl` (backend is set dynamically by policy)

### Backends and pools

- [ ] Individual backends exist: `gpt4-deployment-01`, `gpt4-deployment-02`, `gpt4o-deployment-01`, `gpt4o-deployment-02`
- [ ] Backend URLs end at `/chat/completions` (no `?api-version=...` query string)
- [ ] `gpt4-pool` exists with members: `gpt4-deployment-01`, `gpt4-deployment-02`
- [ ] `gpt4o-pool` exists with members: `gpt4o-deployment-01`, `gpt4o-deployment-02`
- [ ] All pool members have `priority: 1` and `weight: 1`

### Policies

- [ ] API-level policy is a passthrough (`<base />` only in all sections)
- [ ] Operation-level policy contains the full routing logic (from `llm-gateway-policy.xml`)
- [ ] Policy format is `xml` (not `rawxml`) when deployed via Bicep

### RBAC

- [ ] App Service managed identity has `Cognitive Services OpenAI User` role on `aoai-primary`
- [ ] App Service managed identity has `Cognitive Services OpenAI User` role on `aoai-secondary`

### Connectivity

- [ ] `POST /llm/chat` with `model_family: "gpt-4"` returns `200` with a completion
- [ ] `POST /llm/chat` with `model_family: "gpt-4o"` returns `200` with a completion
- [ ] `POST /llm/chat` with `model_family: "invalid"` returns `400` with error JSON
- [ ] Response headers include `X-Backend-Pool` matching the expected pool
- [ ] Response headers include `X-Correlation-Id`

### Observability

- [ ] APIM traces show correct pool selection (enable tracing in the Test tab)
- [ ] Application Insights receives `ApiManagementGatewayLogs`
- [ ] Sending multiple requests distributes across pool members (verify in KQL or traces)

---

## 9. Troubleshooting

### Policy syntax error on save

**Symptoms:** APIM returns a validation error when you save the policy in the Portal, or Bicep deployment fails with a policy error.

**Likely cause:** XML entities are double-encoded. Expressions like `Body.As<JObject>` contain `<` and `>` which conflict with XML syntax.

**Fix:**
- **Portal:** The Portal editor handles encoding automatically. Paste the policy as-is.
- **Bicep:** Use `format: 'xml'`, not `format: 'rawxml'`. With `rawxml`, Bicep passes the content verbatim and APIM double-encodes `&lt;` to `&amp;lt;`, breaking expressions.

---

### 400 Bad Request — empty body or missing model_family

**Symptoms:** The policy returns `{"error":{"code":"invalid_model_family","message":"model_family '' is not supported"}}`.

**Likely cause:** The routing policy is applied at **both** the API level and the operation level. The API-level policy reads and consumes the body first; the operation-level policy finds the body empty.

**Fix:** Ensure the API-level policy is a simple passthrough (`<base />` only). The routing logic must exist only at the operation level.

---

### 404 Not Found from Azure OpenAI

**Symptoms:** Azure OpenAI returns `404`. The APIM trace shows the forwarded URL has an extra `/chat` suffix.

**Likely cause:** The backend URL already contains `/chat/completions`, but APIM appends the operation path `/chat` after it, producing `.../chat/completions/chat`.

**Fix:** Add `<rewrite-uri template="/" copy-unmatched-params="true" />` to the inbound policy. This replaces the appended suffix with `/`, so the full URL stays as `...//chat/completions`.

---

### Backend URL rejected during registration

**Symptoms:** Creating or updating a backend fails with an error about the URL format.

**Likely cause:** The backend URL contains a query string (e.g. `?api-version=2024-10-21`).

**Fix:** Remove the query string from the backend URL. Inject `api-version` via `<set-query-parameter>` in the policy instead.

---

### 403 Forbidden from Azure OpenAI

**Symptoms:** APIM receives `403` when forwarding to Azure OpenAI. The completion never returns.

**Likely cause:** The App Service managed identity does not have the `Cognitive Services OpenAI User` role on the target Azure OpenAI account.

**Fix:**

```bash
# Get the App Service managed identity principal ID
APP_MI=$(az webapp show -g rg-llm-gateway -n app-llm-gateway \
  --query identity.principalId -o tsv)

# Verify existing assignments
az role assignment list --assignee "$APP_MI" -o table

# Assign the role if missing
az role assignment create \
  --assignee-object-id "$APP_MI" \
  --assignee-principal-type ServicePrincipal \
  --role "Cognitive Services OpenAI User" \
  --scope $(az cognitiveservices account show -g rg-llm-gateway -n aoai-primary --query id -o tsv)
```

---

### 401 Unauthorized — subscription key missing or invalid

**Symptoms:** APIM returns `401` with `"Access denied due to missing subscription key"`.

**Likely cause:** The backend is not sending the `Ocp-Apim-Subscription-Key` header, or the key is invalid.

**Fix:**
1. Retrieve the subscription key:
   ```bash
   # Using az rest (ARM REST API)
   APIM_ID=$(az apim show -g rg-llm-gateway -n apim-llm-gateway --query id -o tsv)
   az rest --method post \
     --url "${APIM_ID}/subscriptions/llm-gateway-product-subscription/listSecrets?api-version=2024-05-01" \
     --query primaryKey -o tsv
   ```
2. Set it as an App Service app setting:
   ```bash
   az webapp config appsettings set -g rg-llm-gateway -n app-llm-gateway \
     --settings APIM_SUBSCRIPTION_KEY="<the-key>"
   ```

---

### Pool not selected — request goes to wrong backend

**Symptoms:** `X-Backend-Pool` header shows an unexpected pool, or the header is missing.

**Likely cause:**
1. The `model_family` value in the request body does not exactly match the `<when>` conditions (case-sensitive).
2. The `<choose>` block has a typo in a pool name.

**Fix:**
1. Enable APIM tracing and inspect the `set-variable` step to see what value `modelFamily` holds.
2. Verify the `<when>` conditions match the exact strings your backend sends.

---

### Azure OpenAI deployment not found

**Symptoms:** Azure OpenAI returns `404` — the deployment name in the URL does not exist.

**Fix:**
1. List actual deployments:
   ```bash
   az cognitiveservices account deployment list -g rg-llm-gateway -n aoai-primary -o table
   ```
2. Verify the deployment name in `main.parameters.json` exactly matches what exists.
3. Redeploy if names were corrected.

---

### APIM trace does not appear

**Symptoms:** You enable tracing but the Trace tab is empty.

**Likely cause:** Tracing requires an active subscription. The built-in `all-access` subscription or a product subscription must be used.

**Fix:**
1. In the Test tab, ensure a subscription is selected from the dropdown.
2. If using curl, pass the subscription key. Tracing data is visible in the Portal Test tab, not in curl responses.
3. Check **APIM** → **Settings** → **Tracing** to ensure tracing is enabled.

---

## 10. Example end-to-end request

This section traces a single request through every step of the system.

### The request

The Python backend sends this request to the LLM Gateway:

```json
{
  "model_family": "gpt-4",
  "messages": [
    {"role": "system", "content": "You are a helpful assistant."},
    {"role": "user", "content": "Explain zero trust in simple terms."}
  ],
  "temperature": 0.2,
  "max_tokens": 800
}
```

### Step-by-step trace

**1. Request arrives at APIM.**

```
POST https://apim-llm-gateway.azure-api.net/llm/chat
Headers:
  Content-Type: application/json
  Ocp-Apim-Subscription-Key: abc123...
```

APIM matches `/llm` → LLM Gateway API, `/chat` → LLM Chat Completion operation.

**2. API-level policy runs.**

The passthrough policy executes `<base />` — nothing happens. Control passes to the operation-level policy.

**3. Inbound policy — parse body.**

```
set-variable "requestBody" = { model_family: "gpt-4", messages: [...], ... }
set-variable "modelFamily"  = "gpt-4"
```

**4. Inbound policy — add correlation ID.**

```
set-header "X-Correlation-Id" = "a1b2c3d4-5678-..."
```

**5. Inbound policy — choose backend pool.**

```
condition: modelFamily == "gpt-4" → TRUE
set-backend-service: backend-id = "gpt4-pool"
set-variable "selectedPool" = "gpt4-pool"
```

**6. Inbound policy — rewrite URI.**

The operation suffix `/chat` is replaced with `/`. The request path becomes just `/` relative to the backend URL.

**7. Inbound policy — inject api-version.**

```
Query string: ?api-version=2024-10-21
```

**8. Inbound policy — strip model_family.**

```json
{
  "messages": [
    {"role": "system", "content": "You are a helpful assistant."},
    {"role": "user", "content": "Explain zero trust in simple terms."}
  ],
  "temperature": 0.2,
  "max_tokens": 800
}
```

**9. Inbound policy — validate bearer token.**

APIM validates that the `Authorization: Bearer <JWT>` header is present (returns `401` if missing). The JWT, originally acquired by the App Service for `https://cognitiveservices.azure.com`, is forwarded as-is.

**10. Backend — forward request.**

APIM selects `gpt4-deployment-01` from `gpt4-pool` (round-robin) and sends:

```
POST https://aoai-primary.openai.azure.com/openai/deployments/gpt4-deployment-01/chat/completions?api-version=2024-10-21
Headers:
  Authorization: Bearer eyJ0...
  Content-Type: application/json
  X-Correlation-Id: a1b2c3d4-5678-...
Body: { messages: [...], temperature: 0.2, max_tokens: 800 }
```

**11. Azure OpenAI responds.**

```json
{
  "id": "chatcmpl-abc123",
  "object": "chat.completion",
  "model": "gpt-4.1",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": "Zero trust is a security model that assumes no one..."
      },
      "finish_reason": "stop"
    }
  ],
  "usage": { "prompt_tokens": 30, "completion_tokens": 120, "total_tokens": 150 }
}
```

**12. Outbound policy — add response headers.**

```
X-Backend-Pool: gpt4-pool
X-Correlation-Id: a1b2c3d4-5678-...
X-Backend-Id: aoai-primary.openai.azure.com
```

**13. Response returned to the Python backend.**

The backend receives the full Azure OpenAI response plus the observability headers. It forwards the response (or a transformation of it) to the Public API, which returns it to the external client.

---

## Appendix — Quick reference

### Repository files related to the LLM Gateway

| File | Purpose |
|------|---------|
| `policies/llm-gateway-policy.xml` | The routing policy XML |
| `infra/modules/apim-apis.bicep` | API + operation + policy Bicep definitions |
| `infra/modules/apim-backends.bicep` | Backend + pool Bicep definitions |
| `infra/modules/identity.bicep` | RBAC role assignments |
| `infra/main.parameters.json` | All parameterised values (backends, pools, models) |
| `backend/app/clients/apim_client.py` | Python code that calls the LLM Gateway |

### Key APIM resource names

| Resource | Name |
|----------|------|
| API | `llm-gateway-api` |
| Operation | `post-llm-chat` |
| Backend pool (GPT-4) | `gpt4-pool` |
| Backend pool (GPT-4o) | `gpt4o-pool` |
| Product | `llm-gateway-product` |

### Azure CLI cheat sheet

```bash
# List APIM APIs
az apim api list -g rg-llm-gateway -n apim-llm-gateway -o table

# List APIM backends
az rest --method get \
  --url "$(az apim show -g rg-llm-gateway -n apim-llm-gateway --query id -o tsv)/backends?api-version=2024-05-01" \
  --query "value[].{name:name, type:properties.type, url:properties.url}" -o table

# Show operation policy
az apim api operation policy show \
  -g rg-llm-gateway -n apim-llm-gateway \
  --api-id llm-gateway-api --operation-id post-llm-chat \
  --policy-id policy

# Get App Service managed identity principal ID
APP_MI=$(az webapp show -g rg-llm-gateway -n app-llm-gateway --query identity.principalId -o tsv)

# List role assignments for the App Service identity
az role assignment list --assignee "$APP_MI" -o table
```
