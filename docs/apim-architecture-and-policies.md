# Azure API Management — Architecture and Policies Guide

## Purpose of this document

This document explains how Azure API Management (APIM) is configured and used in the **Internal LLM Gateway PoC**. It is written for someone who has never worked with APIM before and needs to understand:

- what APIM does in this project
- why APIM appears **twice** in the request flow
- how the routing, backend pools, and policies work together
- how the Python backend interacts with APIM
- how to troubleshoot and observe what is happening

Every concept is explained before it is used. All examples come directly from this repository.

---

## 1. Architecture overview — the big picture

Before diving into APIM specifics, here is the full journey of a single user request through the system. Read this section carefully — every section that follows explains one piece of this flow in detail.

### The end-to-end request flow

```
Step 1 → The external user (or client application) sends a POST request
         to the public APIM endpoint at /api/chat. The request body
         contains a "model_family" field (for example "gpt-4") along
         with the chat messages.

Step 2 → APIM receives the request. It checks the subscription key,
         adds tracking headers (like X-Correlation-Id), and forwards
         the entire request to the Python backend running on Azure
         App Service.

Step 3 → The Python backend receives the request. It validates the
         payload using Pydantic (checking that model_family is one of
         the allowed values, that messages are present, and that
         temperature/max_tokens are within range). It reads the
         model_family value from the request body.

Step 4 → The Python backend makes a second HTTP call — this time to
         APIM's internal LLM Gateway API at /llm/chat. It sends the
         validated payload (including model_family) along with an
         APIM subscription key.

Step 5 → APIM's LLM Gateway API receives this internal request. Its
         policy reads the model_family from the JSON body and uses a
         choose/when block (like a switch statement) to select the
         correct backend pool: gpt4-pool or gpt4o-pool.

Step 6 → APIM forwards the request to one member of the selected
         pool. Each pool contains multiple Azure OpenAI deployments
         across different regions. APIM distributes requests across
         pool members using equal weight and priority (round-robin
         equivalent behavior).

Step 7 → The selected Azure OpenAI deployment processes the chat
         completion and returns the response.

Step 8 → The response flows back: Azure OpenAI → APIM LLM Gateway
         (which adds observability headers) → Python backend → APIM
         Public API (which adds correlation headers) → external user.
```

### High-level flow diagram

```mermaid
sequenceDiagram
    participant Client as External Client
    participant PubAPI as APIM — Public Chat API<br/>/api/chat
    participant Backend as Python Backend<br/>(App Service)
    participant LLMGW as APIM — LLM Gateway<br/>/llm/chat
    participant Pool as Backend Pool<br/>(e.g. gpt4-pool)
    participant AOAI as Azure OpenAI<br/>Deployment

    Client->>PubAPI: POST /api/chat<br/>+ subscription key
    PubAPI->>Backend: Forward request<br/>+ X-Correlation-Id
    Backend->>Backend: Validate request<br/>Read model_family
    Backend->>LLMGW: POST /llm/chat<br/>+ subscription key
    LLMGW->>LLMGW: Read model_family<br/>Select backend pool
    LLMGW->>Pool: Route to pool
    Pool->>AOAI: Forward to one<br/>pool member
    AOAI-->>Pool: Chat completion response
    Pool-->>LLMGW: Response
    LLMGW-->>Backend: Response<br/>+ X-Backend-Pool header
    Backend-->>PubAPI: Response
    PubAPI-->>Client: Response<br/>+ X-Correlation-Id
```

---

## 2. Why APIM is used twice

This is the single most important architectural decision to understand. In this PoC, a **single APIM instance** hosts **two separate logical APIs**:

| Role | API name | Path | Called by | Forwards to |
|------|----------|------|-----------|-------------|
| **Public entry point** | Public Chat API | `/api/chat` | External users/clients | Python backend on App Service |
| **Internal LLM gateway** | LLM Gateway API | `/llm/chat` | Python backend (internally) | Azure OpenAI via backend pools |

### Why not call Azure OpenAI directly from the backend?

You could. But centralizing the Azure OpenAI routing inside APIM provides these benefits:

**Separation of concerns.** The Python backend is responsible for request validation, business logic, and response formatting. APIM is responsible for model routing, load balancing, authentication to Azure OpenAI, and retry/resilience logic. Neither needs to know the details of the other's job.

**Simpler backend code.** The Python code does not need to know how many Azure OpenAI deployments exist, which regions they are in, or how to distribute traffic. It sends one HTTP request to `/llm/chat` with the `model_family` field, and APIM handles everything else. If you add a new Azure OpenAI deployment tomorrow, you update APIM configuration — not Python code.

**Centralized policies.** Authentication to Azure OpenAI (via JWT forwarding from the backend), retry logic on HTTP 429 (rate limiting) and 5xx errors, and observability headers are all defined once in the APIM policy rather than being implemented in every backend that might need to call Azure OpenAI.

**Load balancing and resiliency.** APIM natively supports backend pools that distribute traffic across multiple endpoints. This is harder to implement correctly and maintain inside application code.

**Governance and observability.** Both the external-facing API and the internal LLM gateway are visible in APIM's analytics, logging, and monitoring dashboards. You get a single pane of glass for all API traffic.

### Diagram — APIM's two roles

```mermaid
graph LR
    subgraph "External boundary"
        Client([External<br/>Client])
    end

    subgraph "Azure API Management (single instance)"
        PubAPI["Public Chat API<br/>/api/chat<br/>── Role 1: Entry Point ──"]
        LLMGW["LLM Gateway API<br/>/llm/chat<br/>── Role 2: LLM Router ──"]
    end

    subgraph "Compute"
        Backend["Python Backend<br/>(App Service)"]
    end

    subgraph "AI"
        Pool2["gpt4-pool"]
        Pool3["gpt4o-pool"]
    end

    Client -->|"POST /api/chat"| PubAPI
    PubAPI -->|"Forward"| Backend
    Backend -->|"POST /llm/chat"| LLMGW
    LLMGW -->|"gpt-4"| Pool2
    LLMGW -->|"gpt-4o"| Pool3
```

---

## 3. APIM concepts for beginners

If you have never used Azure API Management, this section explains the building blocks. Every concept is illustrated with a concrete example from this project.

### What is an APIM API?

An **API** in APIM is a logical container that represents a set of related endpoints you want to expose or manage. Think of it as a "folder" that groups related operations under a common base path.

In this PoC, there are two APIs:

- **Public Chat API** — base path `/api`, exposes the chat endpoint to external users
- **LLM Gateway API** — base path `/llm`, exposes the internal model-routing endpoint

Each API has its own settings: display name, protocols (HTTPS), whether a subscription key is required, and which backend it talks to.

> **Repository file:** The two APIs are defined in `infra/modules/apim-apis.bicep`.

### What is an APIM operation?

An **operation** is a single endpoint within an API. It has a specific HTTP method and URL path.

In this PoC:

| API | Operation | Method | URL template | Full path |
|-----|-----------|--------|-------------|-----------|
| Public Chat API | Chat Completion | POST | `/chat` | `/api/chat` |
| LLM Gateway API | LLM Chat Completion | POST | `/chat` | `/llm/chat` |

When APIM receives `POST https://apim-llm-gateway.azure-api.net/api/chat`, it matches the `/api` base path to the Public Chat API, then matches `/chat` to the Chat Completion operation.

### What is a backend?

A **backend** in APIM is a named reference to an actual HTTP endpoint. Instead of hardcoding URLs everywhere, you register a backend once and refer to it by name.

In this PoC, each Azure OpenAI deployment is registered as an individual backend. For example:

| Backend name | URL |
|-------------|-----|
| `gpt4-deployment-01` | `https://aoai-primary.openai.azure.com/openai/deployments/gpt4-deployment-01/chat/completions` |
| `gpt4-deployment-02` | `https://aoai-secondary.openai.azure.com/openai/deployments/gpt4-deployment-02/chat/completions` |
| `gpt4o-deployment-01` | `https://aoai-primary.openai.azure.com/openai/deployments/gpt4o-deployment-01/chat/completions` |

There are **4 individual backends** total in this PoC — one for each Azure OpenAI deployment.

> **Repository file:** Backends are defined in `infra/modules/apim-backends.bicep`. The actual URLs and names come from `infra/main.parameters.json` (the `apimBackendDefinitions` parameter).

### What is a backend pool?

A **backend pool** groups multiple individual backends together so that APIM can distribute traffic across them. When a policy says "use the gpt4-pool backend," APIM picks one of the pool members for each request.

In this PoC there are two pools:

| Pool name | Model family | Members |
|-----------|-------------|---------|
| `gpt4-pool` | GPT-4 | `gpt4-deployment-01`, `gpt4-deployment-02` |
| `gpt4o-pool` | GPT-4o | `gpt4o-deployment-01`, `gpt4o-deployment-02` |

Each pool member has `priority: 1` and `weight: 1`, which means APIM treats all members equally and distributes requests evenly across them. This is the round-robin equivalent behavior; more on this in section 7.

> **Repository file:** Pools are defined in `infra/modules/apim-backends.bicep` (the `poolResources` section). The pool membership lists come from `infra/main.parameters.json` (the `apimPoolDefinitions` parameter).

### What is a policy?

A **policy** is a piece of configuration (written in XML) that tells APIM what to do with a request at different stages of processing. Policies are the mechanism for everything that is not just "pass the request through unchanged":

- reading values from the request body
- choosing which backend pool to use
- adding or removing headers
- forwarding the caller's bearer token to the AI backend
- implementing retry logic
- returning custom error responses

Think of a policy as a small program that runs inside APIM for every request.

> **Repository files:** `policies/public-api-policy.xml` and `policies/llm-gateway-policy.xml`.

### What are named values?

**Named values** (sometimes called "named value pairs" or "properties") are key-value pairs stored in APIM that can be referenced in policies. They work like environment variables — they allow you to avoid hardcoding configuration inside policy XML.

In this PoC, there is one named value:

| Name | Value |
|------|-------|
| `app-service-backend-url` | `https://app-llm-gateway.azurewebsites.net` |

This allows policies or API configurations to reference the App Service URL without repeating it.

### What are the four policy sections?

Every APIM policy has four sections that execute at different stages:

```
┌──────────────────────────────────────────────────┐
│                   APIM Policy                     │
│                                                    │
│  ┌─────────┐    Request arrives from caller       │
│  │ inbound │ ── Runs BEFORE the request is sent   │
│  └────┬────┘    to the backend                    │
│       │                                            │
│  ┌────▼────┐    Request is being forwarded        │
│  │ backend │ ── Controls HOW the request goes     │
│  └────┬────┘    to the backend (retries, timeout) │
│       │                                            │
│  ┌────▼─────┐   Response has come back            │
│  │ outbound │ ── Runs AFTER the backend responds  │
│  └────┬─────┘   (add headers, transform body)     │
│       │                                            │
│  ┌────▼────┐    If any error occurs               │
│  │on-error │ ── Runs ONLY when something fails    │
│  └─────────┘    (return friendly error response)  │
│                                                    │
└──────────────────────────────────────────────────┘
```

**inbound** — Executes when the request arrives but before it reaches the backend. This is where you read the request body, pick the right backend, add headers, and authenticate.

**backend** — Controls how the request is forwarded. In simple cases, it just says `<base />` (use default forwarding). In the LLM Gateway, this section contains retry logic.

**outbound** — Executes after the backend has responded. Used to add response headers (like `X-Backend-Pool` for observability).

**on-error** — Executes only if an error occurs at any stage. Used to return a structured JSON error response instead of a raw APIM error page.

---

## 4. Public Chat API — configuration in detail

The Public Chat API is the **external-facing door** into the system. It is the only API that external clients interact with directly.

### How it is configured

| Property | Value | Explanation |
|----------|-------|-------------|
| API name | `public-chat-api` | Internal APIM identifier |
| Display name | Public Chat API | Human-readable label |
| Base path | `/api` | All operations in this API sit under `/api/...` |
| Operation | `POST /chat` | Full path becomes `/api/chat` |
| Protocol | HTTPS only | No plaintext HTTP |
| Subscription required | Yes | Every request must include an `Ocp-Apim-Subscription-Key` header |
| Service URL | `https://app-llm-gateway.azurewebsites.net` | The App Service backend |

### What happens when a request arrives

1. A client sends `POST https://apim-llm-gateway.azure-api.net/api/chat` with a valid subscription key.
2. APIM matches the path `/api` → Public Chat API, and `/chat` → the Chat Completion operation.
3. APIM checks the subscription key. If it is missing or invalid, APIM immediately returns `401 Unauthorized` — the request never reaches the backend.
4. The **inbound policy** runs:
   - Adds an `X-Forwarded-Host` header with the original hostname, so the App Service backend knows which host the client originally called.
   - Adds an `X-Correlation-Id` header (using APIM's internal request ID) for end-to-end tracing.
5. The **backend section** uses the default behavior (`<base />`), which simply forwards the request to the service URL configured on the API.
6. The App Service backend processes the request and returns a JSON response.
7. The **outbound policy** runs and ensures the `X-Correlation-Id` header is included in the response sent back to the client.
8. If anything goes wrong, the **on-error policy** returns a structured JSON error with a `502 Bad Gateway` status code instead of a raw APIM error.

### Where is validation?

APIM does **not** validate the request body in this PoC. Validation happens in the Python backend using Pydantic models. The backend checks that:

- `model_family` is one of `"gpt-4"` or `"gpt-4o"`
- `messages` is a non-empty list with valid `role` and `content` fields
- `temperature` is between 0.0 and 2.0
- `max_tokens` is between 1 and 128000

If validation fails, the backend returns `422 Unprocessable Entity` with details about what was wrong.

### Policy file walkthrough

> **File:** `policies/public-api-policy.xml`

Here is what this policy does in plain language:

```
INBOUND:
  1. Add X-Forwarded-Host = the original host the client called
  2. Add X-Correlation-Id = a unique ID for this request

BACKEND:
  (default behavior — forward to the App Service)

OUTBOUND:
  1. Set X-Correlation-Id on the response (so the client can use it for tracing)

ON-ERROR:
  1. Set X-Correlation-Id on the error response
  2. Return a JSON error body:
     {
       "error": {
         "code": "bad_gateway",
         "message": "The backend service is unavailable. <error details>"
       }
     }
```

---

## 5. Internal LLM Gateway API — configuration in detail

The LLM Gateway API is the **intelligent routing layer**. It is not called by external users — it is called by the Python backend when the backend needs to get a chat completion from Azure OpenAI.

### How it is configured

| Property | Value | Explanation |
|----------|-------|-------------|
| API name | `llm-gateway-api` | Internal APIM identifier |
| Display name | LLM Gateway API | Human-readable label |
| Base path | `/llm` | All operations sit under `/llm/...` |
| Operation | `POST /chat` | Full path becomes `/llm/chat` |
| Protocol | HTTPS only | |
| Subscription required | Yes | The Python backend must include a subscription key |
| Service URL | (none — set dynamically by policy) | The policy selects the backend pool at runtime |

Notice that unlike the Public Chat API, the LLM Gateway API has **no static service URL**. The destination is chosen dynamically by the policy based on the `model_family` in the request body.

### What happens when the backend calls it

1. The Python backend sends `POST https://apim-llm-gateway.azure-api.net/llm/chat` with:
   - The subscription key in the `Ocp-Apim-Subscription-Key` header
   - A JSON body containing `model_family`, `messages`, `temperature`, and `max_tokens`
2. APIM matches `/llm` → LLM Gateway API, `/chat` → the LLM Chat Completion operation.
3. The **inbound policy** runs. This is where the complex routing logic lives:
   - **Read the body.** The policy parses the JSON request body and extracts the `model_family` value. It uses `preserveContent: true` to keep the body available for later steps.
   - **Choose the pool.** A `<choose>` block (like an if/else-if chain) checks the value of `model_family`:
     - `"gpt-4"` → use `gpt4-pool`
     - `"gpt-4o"` → use `gpt4o-pool`
     - anything else → immediately return a `400 Bad Request` error
   - **Strip model_family.** Azure OpenAI's chat completions API does not accept a `model_family` field. The policy removes it from the body before forwarding.
   - **Authenticate.** The policy validates that the caller sent an `Authorization: Bearer <JWT>` header and forwards it to Azure OpenAI as-is. The JWT must be issued for the `https://cognitiveservices.azure.com` audience. No API keys for Azure OpenAI are stored anywhere — authentication is handled by the calling service's identity (the App Service managed identity).
   - **Add a correlation ID** for tracing.
4. The **backend section** implements retry logic:
   - If Azure OpenAI returns `429 Too Many Requests` (rate limited) or any `5xx` error, APIM retries up to 3 times with exponential backoff (1s, up to 10s).
   - Each retry attempt has a 60-second timeout.
   - The request body is buffered so it can be sent again on retry.
5. APIM forwards the (transformed) request to one member of the selected pool.
6. Azure OpenAI responds with a chat completion.
7. The **outbound policy** adds `X-Backend-Pool` and `X-Correlation-Id` headers to the response.
8. The **on-error policy** returns a structured JSON error with the pool name and error message if anything fails.

### Policy file walkthrough

> **File:** `policies/llm-gateway-policy.xml`

Here is what this policy does in plain language:

```
INBOUND:
  1. Read the JSON request body and store it in a variable called "requestBody"
  2. Extract model_family from the body and store it in a variable called "modelFamily"
  3. Add X-Correlation-Id header
  4. IF modelFamily == "gpt-4"  → set backend to gpt4-pool, record "gpt4-pool"
     ELIF modelFamily == "gpt-4o" → set backend to gpt4o-pool, record "gpt4o-pool"
     ELSE → return 400 error: "model_family '<value>' is not supported"
  5. Remove model_family from the body (Azure OpenAI does not expect it)
  6. Validate that the caller sent Authorization: Bearer <JWT> (fail fast with 401 if missing)
     Forward the JWT as-is to Azure OpenAI (no managed identity token acquisition)

BACKEND:
  Retry up to 3 times if response is 429 or >= 500
    Backoff: start at 1s, max 10s, delta 2s
    First retry is immediate (first-fast-retry = true)
    Each attempt times out at 60s
    Buffer the request body (so it can be resent on retry)

OUTBOUND:
  1. Add X-Backend-Pool = the name of the pool that was selected
  2. Add X-Correlation-Id for tracing

ON-ERROR:
  1. Add X-Correlation-Id and X-Backend-Pool to the error response
  2. Return HTTP 502 with a JSON body:
     {
       "error": {
         "code": "llm_gateway_error",
         "message": "LLM gateway error: <error details>",
         "pool": "<selected pool name>"
       }
     }
```

---

## 6. Backends and backend pools

### Individual backends

Each Azure OpenAI deployment is registered as its own APIM backend. A backend is essentially a named URL:

```
"gpt4-deployment-01"
  → https://aoai-primary.openai.azure.com/openai/deployments/gpt4-deployment-01/chat/completions

"gpt4-deployment-02"
  → https://aoai-secondary.openai.azure.com/openai/deployments/gpt4-deployment-02/chat/completions
```

Notice that each backend points to a **different Azure OpenAI resource** in a **different region** (canadaeast, eastus). This is by design — it provides geographic distribution and isolates rate limits per resource.

The full list of backends in this PoC:

| Backend | Azure OpenAI Resource | Region | Model Family |
|---------|-----------------------|--------|-------------|
| `gpt4-deployment-01` | `aoai-primary` | canadaeast | gpt-4 |
| `gpt4-deployment-02` | `aoai-secondary` | eastus | gpt-4 |
| `gpt4o-deployment-01` | `aoai-primary` | canadaeast | gpt-4o |
| `gpt4o-deployment-02` | `aoai-secondary` | eastus | gpt-4o |

> **Repository file:** Backend URLs are defined in `infra/main.parameters.json` under the `apimBackendDefinitions` parameter. The Bicep module that creates them is `infra/modules/apim-backends.bicep`.

### Backend pools

Backends that serve the same model family are grouped into a **pool**. When APIM is told to "use gpt4-pool," it looks at all the members inside that pool and picks one.

```mermaid
graph TD
    subgraph "gpt4-pool (2 members)"
        G4A["gpt4-deployment-01<br/>aoai-primary · canadaeast"]
        G4B["gpt4-deployment-02<br/>aoai-secondary · eastus"]
    end

    subgraph "gpt4o-pool (2 members)"
        G4OA["gpt4o-deployment-01<br/>aoai-primary · canadaeast"]
        G4OB["gpt4o-deployment-02<br/>aoai-secondary · eastus"]
    end

    LLM["APIM LLM Gateway<br/>reads model_family"]
    LLM -->|"gpt-4"| G4A
    LLM -->|"gpt-4"| G4B
    LLM -->|"gpt-4o"| G4OA
    LLM -->|"gpt-4o"| G4OB
```

### Why pools help

**Load distribution.** Instead of hitting one deployment with all traffic for a model family, the load is spread across two deployments. Each deployment has its own rate limit (TPM — tokens per minute), so spreading traffic means you can handle more total throughput.

**Resiliency.** If one Azure OpenAI deployment is temporarily unavailable or rate-limited, the retry policy combined with the pool means APIM can try another member on the next attempt.

**Abstraction.** The Python backend has no idea how many deployments exist. It just says "I need gpt-4" and APIM figures out the rest. You can add or remove deployments by updating the APIM configuration (Bicep parameters) without changing any code.

> **Repository file:** Pool definitions are in `infra/main.parameters.json` under the `apimPoolDefinitions` parameter.

---

## 7. Round-robin and traffic distribution

### What round-robin means

Round-robin is a simple distribution strategy: send the first request to member A, the second to member B, the third to member C, then start over at A.

In this PoC, APIM achieves equivalent behavior through the **weight and priority** settings on each pool member.

### How it works in APIM

Each pool member is configured with:

```
priority: 1
weight: 1
```

When all members have the **same priority**, APIM distributes traffic among them. When all members have the **same weight**, each member gets an equal share of traffic. This produces behavior equivalent to round-robin — each deployment receives approximately the same number of requests over time.

It is important to note that APIM does not guarantee strict alternating order (request 1 → A, request 2 → B, request 3 → C). Instead, it provides **statistically even distribution** across pool members with the same weight and priority. For all practical purposes in this PoC, this achieves the same outcome as round-robin.

### Pool isolation by model family

A critical design rule: **Requests for one model family never go to another family's deployments.** The pools are completely separated:

| If model_family is... | APIM selects pool... | Which only contains... |
|----------------------|---------------------|----------------------|
| `gpt-4` | `gpt4-pool` | GPT-4 deployments |
| `gpt-4o` | `gpt4o-pool` | GPT-4o deployments |

This isolation is enforced by the `<choose>` block in the LLM Gateway policy. There is no way for a GPT-4 request to accidentally land on a GPT-4o deployment.

### What if you want unequal distribution?

If you later want one deployment to receive more traffic (perhaps because it has a higher TPM quota), you can increase its weight. For example, setting `weight: 2` on one member while others have `weight: 1` means that member gets approximately double the traffic.

If you want some members to be used only when others are unavailable (active-passive), you can use different **priority** values. Lower priority values are preferred; higher values are used as fallback.

---

## 8. Policies — detailed explanation

Policies are the most powerful feature of APIM and the most complex part of this PoC. This section goes deep.

### Why policies matter

Without policies, APIM is just a reverse proxy — it forwards requests and responses unchanged. Policies are what make APIM intelligent:

- They read and transform request bodies
- They make routing decisions
- They authenticate with backend services
- They add observability headers
- They implement retry and resilience patterns
- They return structured error responses

In this PoC, **the entire model-family routing logic lives in an APIM policy.** There is no routing code in Python.

### Policy 1: Public Chat API policy

> **File:** `policies/public-api-policy.xml`

**Purpose:** Light-touch forwarding from external clients to the Python backend.

This is the simpler of the two policies. It mostly passes requests through, with a few additions:

#### Inbound section

**`set-header: X-Forwarded-Host`** — When APIM receives a request, the original `Host` header (e.g., `apim-llm-gateway.azure-api.net`) is replaced with the backend's host during forwarding. This header preserves the original host so the backend can use it if needed (for example, to build self-referencing URLs).

```xml
<set-header name="X-Forwarded-Host" exists-action="skip">
  <value>@(context.Request.OriginalUrl.Host)</value>
</set-header>
```

The `exists-action="skip"` means: if the header already exists (perhaps set by a previous proxy), don't overwrite it.

**`set-header: X-Correlation-Id`** — Assigns a unique identifier to every request for end-to-end tracing.

```xml
<set-header name="X-Correlation-Id" exists-action="skip">
  <value>@(context.RequestId.ToString())</value>
</set-header>
```

`context.RequestId` is a GUID that APIM generates automatically for every request.

#### Backend section

```xml
<backend>
  <base />
</backend>
```

`<base />` means "use the default behavior" — forward the request to the service URL configured on the API (the App Service URL).

#### Outbound section

Sets the `X-Correlation-Id` on the response so the client can match the response to its request.

#### On-error section

Returns a consistent JSON error structure:

```json
{
  "error": {
    "code": "bad_gateway",
    "message": "The backend service is unavailable. <error details>"
  }
}
```

This is important because without it, APIM's default error pages are HTML, which is confusing for API consumers.

---

### Policy 2: LLM Gateway policy

> **File:** `policies/llm-gateway-policy.xml`

**Purpose:** Read the model family from the request, route to the correct backend pool, transform the body, authenticate, and implement retry logic.

This is the heart of the routing system. Let's go through each piece.

#### Inbound: Extract model_family

```xml
<set-variable name="requestBody"
  value="@(context.Request.Body.As<JObject>(preserveContent: true))" />
<set-variable name="modelFamily" value="@{
  var body = (JObject)context.Variables["requestBody"];
  return body["model_family"]?.ToString() ?? "";
}" />
```

**What this does:** Parses the JSON request body into a JObject (a .NET type for JSON manipulation) and stores it in a variable called `requestBody`. Then extracts the `model_family` string into another variable.

**Why `preserveContent: true`?** Normally, when you read the request body in APIM, it is consumed (like reading a stream). Setting `preserveContent: true` keeps the body available for later steps — which is essential because we need to modify and re-send the body.

#### Inbound: Choose the backend pool

```xml
<choose>
  <when condition="@(... "modelFamily" == "gpt-4")">
    <set-backend-service backend-id="gpt4-pool" />
    <set-variable name="selectedPool" value="gpt4-pool" />
  </when>
  <when condition="@(... "modelFamily" == "gpt-4o")">
    <set-backend-service backend-id="gpt4o-pool" />
    <set-variable name="selectedPool" value="gpt4o-pool" />
  </when>
  <otherwise>
    <return-response>
      <set-status code="400" reason="Bad Request" />
      <!-- Return JSON error: "model_family 'x' is not supported..." -->
    </return-response>
  </otherwise>
</choose>
```

**What this does:** Acts like a switch/case statement. Based on the `modelFamily` variable, it calls `<set-backend-service>` to tell APIM which backend pool to use for this request. It also stores the pool name in `selectedPool` for later observability.

**`<set-backend-service backend-id="gpt4-pool" />`** — This is the critical directive. It dynamically changes the backend that APIM will forward the request to. Without this, APIM would not know where to send the request (recall that the LLM Gateway API has no static service URL).

**The `<otherwise>` block** catches any unexpected `model_family` value and returns a `400 Bad Request` without ever calling Azure OpenAI.

#### Inbound: Strip model_family

```xml
<set-body>@{
  var body = (JObject)context.Variables["requestBody"];
  body.Remove("model_family");
  return body.ToString();
}</set-body>
```

**What this does:** Removes the `model_family` field from the JSON body. Azure OpenAI's chat completions API expects fields like `messages`, `temperature`, and `max_tokens` — but **not** `model_family`. If we sent it, Azure OpenAI might reject the request with a validation error.

After this step, the body that goes to Azure OpenAI looks like:

```json
{
  "messages": [...],
  "temperature": 0.2,
  "max_tokens": 800
}
```

#### Inbound: Validate and forward the caller's bearer token

The policy **validates** that the inbound request includes an `Authorization: Bearer <JWT>` header and **forwards it** to the Azure OpenAI backend.

```xml
<!-- Validate bearer token presence (fail fast with 401 if missing) -->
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

**What this does:** Ensures the request carries a bearer token before reaching any backend. APIM does not acquire its own token — it forwards the one sent by the caller (the Python backend). The JWT must be issued for audience `https://cognitiveservices.azure.com`.

**Why this matters:** The calling service (App Service) authenticates as itself. No secrets are stored in APIM. The App Service managed identity is granted the `Cognitive Services OpenAI User` role on each Azure OpenAI account (defined in `infra/modules/identity.bicep`).

#### Backend: Retry logic

```xml
<backend>
  <retry condition="@(context.Response.StatusCode == 429 || context.Response.StatusCode >= 500)"
         count="3"
         interval="1"
         max-interval="10"
         delta="2"
         first-fast-retry="true">
    <forward-request buffer-request-body="true" timeout="60" />
  </retry>
</backend>
```

**What this does:** If Azure OpenAI returns:
- `429 Too Many Requests` (rate limited)
- Any `5xx` error (internal server error, service unavailable, etc.)

Then APIM retries the request up to 3 more times. The retry intervals grow exponentially:
- First retry: immediate (`first-fast-retry="true"`)
- Second retry: after ~1 second
- Third retry: after ~3 seconds (capped at 10 seconds max)

`buffer-request-body="true"` ensures the request body is kept in memory so it can be resent on each retry.

Each attempt has a 60-second timeout.

#### Outbound: Observability headers

```xml
<set-header name="X-Backend-Pool" exists-action="override">
  <value>@(context.Variables.GetValueOrDefault<string>("selectedPool", "unknown"))</value>
</set-header>
<set-header name="X-Correlation-Id" exists-action="override">
  <value>@(context.RequestId.ToString())</value>
</set-header>
```

**What this does:** Adds two headers to the response:
- `X-Backend-Pool` — tells the caller (the Python backend) which pool handled the request. Useful for logging, testing, and debugging.
- `X-Correlation-Id` — preserves the trace ID.

#### On-error: Structured error response

If anything goes wrong, the policy returns:

```json
{
  "error": {
    "code": "llm_gateway_error",
    "message": "LLM gateway error: <detailed error>",
    "pool": "gpt4-pool"
  }
}
```

Including the pool name in the error response helps debugging — you can immediately tell which routing path was being attempted when the error occurred.

---

## 9. External vs. internal calls — a comparison

This section directly compares the two API paths to reinforce the distinction.

### External call path

| Aspect | Details |
|--------|---------|
| **Who calls it** | External users, client applications, or testing tools (curl, Postman) |
| **Endpoint** | `POST https://apim-llm-gateway.azure-api.net/api/chat` |
| **Authentication** | Subscription key in `Ocp-Apim-Subscription-Key` header |
| **What APIM does** | Validates subscription key → adds tracing headers → forwards to App Service |
| **Backend target** | Static — always the Python backend on App Service |
| **Body transformation** | None — body is passed through unchanged |
| **Policy complexity** | Low — mostly passthrough with header additions |

### Internal backend-to-APIM path

| Aspect | Details |
|--------|---------|
| **Who calls it** | The Python backend (using the `ApimClient` class in `backend/app/clients/apim_client.py`) |
| **Endpoint** | `POST https://apim-llm-gateway.azure-api.net/llm/chat` |
| **Authentication** | Subscription key in `Ocp-Apim-Subscription-Key` header |
| **What APIM does** | Validates subscription key → validates Bearer token → reads model_family → selects pool → strips model_family → forwards JWT to Azure OpenAI → forwards to pool member → retries on failure |
| **Backend target** | Dynamic — chosen at runtime based on `model_family` |
| **Body transformation** | Yes — `model_family` field is removed before forwarding |
| **Policy complexity** | High — conditional routing, body transformation, JWT forwarding, retry logic |

### Why they are separate APIs

Even though both APIs live in the **same APIM instance**, they are separate logical objects because:

1. They have different responsibilities (passthrough vs. intelligent routing).
2. They have different backend targets (App Service vs. Azure OpenAI pools).
3. They have very different policies.
4. In production, you might want different rate limits, access controls, or monitoring for each.
5. They can have different subscription key requirements (in production, the internal API might use a separate subscription or even certificate-based auth instead of a key).

---

## 10. Relationship with the Python backend code

### What the backend does

The Python backend is a FastAPI application running on Azure App Service. Its responsibilities are:

1. **Receive requests** from the Public Chat API (via APIM forwarding).
2. **Validate requests** using Pydantic v2 models — enforce that `model_family`, `messages`, `temperature`, and `max_tokens` are valid before any backend call.
3. **Forward requests** to the APIM LLM Gateway (using the `ApimClient` class).
4. **Return responses** from Azure OpenAI back through the chain.

### What the backend does NOT do

- It does **not** choose which Azure OpenAI deployment to call.
- It does **not** know how many deployments exist.
- It does **not** manage authentication to Azure OpenAI.
- It does **not** implement retry logic for Azure OpenAI failures.
- It does **not** know anything about backend pools.

All of that is handled by APIM.

### Key backend files

| File | Purpose |
|------|---------|
| `backend/app/clients/apim_client.py` | HTTP client that calls the APIM LLM Gateway at `/llm/chat`. Sends the subscription key and the full payload (including `model_family`). |
| `backend/app/services/llm_gateway.py` | Service layer that sits between the route handler and the `ApimClient`. In Phase 1 (stub mode), it returns an echo response. In Phase 2+, it forwards to the `ApimClient`. |
| `backend/app/routes/chat.py` | FastAPI route handler for `POST /chat`. Calls `LlmGatewayService.process_chat()` and maps httpx errors to HTTP 502/504 responses. |
| `backend/app/config/settings.py` | Loads configuration from environment variables, including `APIM_GATEWAY_BASE_URL`, `APIM_LLM_CHAT_PATH`, and `APIM_SUBSCRIPTION_KEY`. |
| `backend/app/models/schemas.py` | Pydantic models for request/response validation: `ChatRequest`, `ChatResponse`, `ChatMessage`, etc. |

### The division of responsibility

| Concern | Handled by |
|---------|-----------|
| Request validation | Python backend (Pydantic) |
| Business logic / orchestration | Python backend |
| Subscription key enforcement | APIM (both APIs) |
| Model-family routing | APIM (LLM Gateway policy) |
| Body transformation | APIM (strip `model_family`) |
| Azure OpenAI authentication | App Service MI (JWT forwarded through APIM) |
| Retry on rate limiting | APIM (retry policy) |
| Load balancing across deployments | APIM (backend pools) |
| Error mapping | Both — APIM returns structured errors, backend maps httpx errors |
| Observability headers | APIM (policies) |

---

## 11. Security and configuration

### No hardcoded Azure OpenAI URLs in code

The Python backend does not contain any Azure OpenAI endpoint URLs. It only knows the APIM gateway URL (`https://apim-llm-gateway.azure-api.net`) and the path `/llm/chat`. The real Azure OpenAI URLs are registered as APIM backends and referenced only through backend pool names in policies.

This matters because:
- If you add, remove, or replace an Azure OpenAI deployment, you update APIM configuration — not code.
- The backend code does not need to be redeployed when the AI infrastructure changes.
- Secrets (like Azure OpenAI API keys, if they were used) are never in application code.

### JWT forwarding authentication

The Python backend authenticates to Azure OpenAI using its **App Service system-assigned managed identity**. It acquires a JWT for `https://cognitiveservices.azure.com` and sends it to APIM in the `Authorization` header. APIM forwards the token as-is to the Azure OpenAI backend. This is configured in two places:

1. **App Service identity** — The App Service is created with `identity: { type: 'SystemAssigned' }` (in `infra/modules/app-service.bicep`). This gives the backend its own Azure AD identity.
2. **Role assignment** — The App Service identity is granted the `Cognitive Services OpenAI User` role on each Azure OpenAI account (in `infra/modules/identity.bicep`).

With this setup, the backend can call Azure OpenAI without any API keys. The APIM policy validates that the `Authorization: Bearer` header is present and forwards it unchanged.

### Subscription keys

Both APIM APIs require subscription keys. In this PoC, both APIs are bundled into a single **product** called `llm-gateway-product`, so one subscription key works for both the Public API and the LLM Gateway.

The subscription key is:
- Required for the external call from clients to `/api/chat`
- Required for the internal call from the backend to `/llm/chat`
- Stored in the App Service's `APIM_SUBSCRIPTION_KEY` environment variable (injected during deployment)

### Named values

APIM **named values** store configuration that policies or API definitions can reference. In this PoC:

| Named value | Value | Used for |
|---|---|---|
| `app-service-backend-url` | `https://app-llm-gateway.azurewebsites.net` | Stores the App Service URL in a reusable location |

Named values can be marked as **secret** (encrypted at rest and hidden in the portal) — useful for sensitive configuration like API keys, though this PoC uses managed identity instead.

### Why centralizing policy is useful

Consider what would happen without APIM policies:

- The Python backend would need to manage Azure OpenAI API keys or tokens.
- The backend would need retry logic with exponential backoff for rate limiting.
- The backend would need to know all deployment URLs and implement its own round-robin.
- Every change to retry behavior, authentication, or routing would require a code change and redeployment.

With APIM policies, all of this is **configuration** — changeable in the Azure portal or by redeploying Bicep, without touching application code.

---

## 12. Observability and troubleshooting

### Headers to look for

When troubleshooting, the custom headers added by policies are your primary diagnostic tool:

| Header | Set by | Found in | Purpose |
|--------|--------|----------|---------|
| `X-Correlation-Id` | Both policies | Request and response | Unique ID to trace a request end-to-end |
| `X-Backend-Pool` | LLM Gateway policy | Response from `/llm/chat` | Which pool handled the request (e.g., `gpt4-pool`) |
| `X-Forwarded-Host` | Public API policy | Request to App Service | Original hostname the client called |

### Where to check logs

**APIM Gateway Logs** — APIM sends gateway logs to Log Analytics (configured in `infra/modules/apim.bicep`). These logs show every request that passed through APIM, including:
- Which API and operation were called
- The response status code
- The backend response time
- Whether the request was forwarded or short-circuited by policy

To query these logs, go to the Log Analytics workspace and run a KQL query:

```
ApiManagementGatewayLogs
| where TimeGenerated > ago(1h)
| project TimeGenerated, OperationId, ApiId, ResponseCode, BackendTime
| order by TimeGenerated desc
```

**Application Insights** — APIM also logs to Application Insights via the configured logger. This provides:
- Request traces
- Dependency tracking (if configured)
- End-to-end transaction view when combined with the correlation ID

**App Service Logs** — The Python backend logs to App Service diagnostics (console logs + HTTP logs). Look for:
- `Processing chat request | model_family=gpt-4 | messages=2 | stub_mode=False` — confirms the backend received and is processing the request
- `Calling APIM LLM Gateway | url=/llm/chat | model_family=gpt-4` — confirms the backend is calling the LLM Gateway
- `Response served by backend: <id>` — shows which backend responded

### Troubleshooting common issues

**"401 Unauthorized" from APIM**
- Missing or invalid subscription key. Verify the key with:
  ```bash
  az apim subscription keys list -g rg-llm-gateway -n apim-llm-gateway --subscription-id llm-gateway-sub
  ```

**"400 Bad Request" from LLM Gateway**
- Invalid `model_family` value. APIM returns a clear error message saying which families are allowed (`gpt-4`, `gpt-4o`).

**"502 Bad Gateway" from LLM Gateway**
- Azure OpenAI is unavailable or APIM cannot reach it. Check:
  - RBAC: Does the App Service managed identity have `Cognitive Services OpenAI User` on the Azure OpenAI account?
  - Networking: Is the Azure OpenAI endpoint publicly accessible?
  - Deployment state: Is the model deployment in a `Succeeded` state?

**"429 Too Many Requests" after retries exhausted**
- All retries were consumed and Azure OpenAI is still rate-limiting. Either:
  - Increase the TPM quota on the deployment
  - Add more deployments to the pool
  - Reduce request volume

**"504 Gateway Timeout" from the backend**
- The APIM call to Azure OpenAI took longer than 60 seconds. Check if:
  - The `max_tokens` value is very high (large responses take longer)
  - Azure OpenAI is under heavy load

### How to verify which pool was selected

From the response headers of the `/llm/chat` call:

```bash
curl -sI -X POST "https://apim-llm-gateway.azure-api.net/llm/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: <key>" \
  -d '{"model_family":"gpt-4","messages":[{"role":"user","content":"hi"}]}' \
  | grep -i x-backend-pool
```

Expected output: `X-Backend-Pool: gpt4-pool`

---

## 13. Example request flow — step by step

Let's walk through a complete request. The client sends:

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

### Step 1: Client → APIM Public Chat API

The client sends a POST request:

```
POST https://apim-llm-gateway.azure-api.net/api/chat
Headers:
  Content-Type: application/json
  Ocp-Apim-Subscription-Key: abc123...
Body:
  { "model_family": "gpt-4", "messages": [...], "temperature": 0.2, "max_tokens": 800 }
```

APIM matches the path `/api/chat` to the **Public Chat API** → **Chat Completion** operation.

### Step 2: APIM Public API policy (inbound)

The Public API inbound policy:
1. Adds `X-Forwarded-Host: apim-llm-gateway.azure-api.net`
2. Adds `X-Correlation-Id: a1b2c3d4-...` (a GUID)

The request body is **not modified**.

### Step 3: APIM Public API → Python backend

APIM forwards the request to:

```
POST https://app-llm-gateway.azurewebsites.net/chat
Headers:
  Content-Type: application/json
  X-Forwarded-Host: apim-llm-gateway.azure-api.net
  X-Correlation-Id: a1b2c3d4-...
Body:
  { "model_family": "gpt-4", "messages": [...], "temperature": 0.2, "max_tokens": 800 }
```

### Step 4: Python backend validates and forwards

The FastAPI backend:
1. Deserializes the body into a `ChatRequest` Pydantic model — validating all fields.
2. Since `stub_mode` is `false` (Phase 2+), it builds a payload for the APIM LLM Gateway.
3. The `ApimClient` sends:

```
POST https://apim-llm-gateway.azure-api.net/llm/chat
Headers:
  Content-Type: application/json
  Ocp-Apim-Subscription-Key: abc123...
Body:
  { "model_family": "gpt-4", "messages": [...], "temperature": 0.2, "max_tokens": 800 }
```

### Step 5: APIM LLM Gateway policy (inbound)

The LLM Gateway inbound policy:
1. Parses the JSON body → extracts `model_family = "gpt-4"`
2. `<choose>` block matches `"gpt-4"` → `<set-backend-service backend-id="gpt4-pool" />`
3. Records `selectedPool = "gpt4-pool"`
4. Removes `model_family` from the body
5. Validates that the caller sent `Authorization: Bearer <JWT>` and forwards the token as-is
6. Adds `X-Correlation-Id`

Now the body is:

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

### Step 6: APIM → gpt4-pool → Azure OpenAI

APIM looks at `gpt4-pool`. It has two members:
- `gpt4-deployment-01` (canadaeast)
- `gpt4-deployment-02` (eastus)

All have `priority: 1` and `weight: 1`. APIM picks one — let's say `gpt4-deployment-02`:

```
POST https://aoai-secondary.openai.azure.com/openai/deployments/gpt4-deployment-02/chat/completions
Headers:
  Content-Type: application/json
  Authorization: Bearer <managed-identity-token>
Body:
  { "messages": [...], "temperature": 0.2, "max_tokens": 800 }
```

### Step 7: Azure OpenAI responds

Azure OpenAI processes the request and returns:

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
        "content": "Zero trust is a security approach where you never automatically trust anyone or anything..."
      },
      "finish_reason": "stop"
    }
  ],
  "usage": {
    "prompt_tokens": 35,
    "completion_tokens": 120,
    "total_tokens": 155
  }
}
```

### Step 8: Response flows back

1. **APIM LLM Gateway outbound policy** adds headers:
   - `X-Backend-Pool: gpt4-pool`
   - `X-Correlation-Id: a1b2c3d4-...`
2. **Python backend** receives the response and returns it to its caller (APIM Public API).
3. **APIM Public API outbound policy** adds:
   - `X-Correlation-Id: a1b2c3d4-...`
4. **Client** receives the final response with the chat completion.

### The complete chain

```
Client
  ↓ POST /api/chat + subscription key
APIM Public Chat API
  ↓ Forward to App Service (+ X-Forwarded-Host, X-Correlation-Id)
Python Backend (validate, read model_family)
  ↓ POST /llm/chat + subscription key
APIM LLM Gateway (read model_family → select gpt4-pool → strip model_family → validate JWT)
  ↓ Forward to pool member (+ caller's JWT)
Azure OpenAI gpt4-deployment-02 (eastus)
  ↑ Chat completion response
APIM LLM Gateway (+ X-Backend-Pool)
  ↑
Python Backend (return response)
  ↑
APIM Public Chat API (+ X-Correlation-Id)
  ↑
Client (receives final response)
```

---

## 14. APIM objects diagram

This diagram shows how all the APIM objects in this PoC relate to each other:

```mermaid
graph TD
    subgraph "APIM Instance: apim-llm-gateway"
        subgraph "Product: llm-gateway-product"
            API1["API: Public Chat API<br/>path: /api"]
            API2["API: LLM Gateway API<br/>path: /llm"]
        end

        OP1["Operation: POST /chat<br/>(on Public Chat API)"]
        OP2["Operation: POST /chat<br/>(on LLM Gateway API)"]

        POL1["Policy: public-api-policy.xml<br/>Passthrough + headers"]
        POL2["Policy: llm-gateway-policy.xml<br/>Routing + auth + retry"]

        NV["Named Value:<br/>app-service-backend-url"]

        subgraph "Backends (individual)"
            B4["gpt4-deployment-01"]
            B5["gpt4-deployment-02"]
            B6["gpt4o-deployment-01"]
            B7["gpt4o-deployment-02"]
        end

        subgraph "Backend Pools"
            P2["gpt4-pool"]
            P3["gpt4o-pool"]
        end
    end

    API1 --> OP1
    API2 --> OP2
    OP1 -.-> POL1
    OP2 -.-> POL2
    POL2 -->|"model_family=gpt-4"| P2
    POL2 -->|"model_family=gpt-4o"| P3
    P2 --> B4
    P2 --> B5
    P3 --> B6
    P3 --> B7
```

---

## 15. Key takeaways

1. **APIM serves two roles** in this architecture: external API gateway (Public Chat API) and internal intelligent router (LLM Gateway API). Both live in the same APIM instance.

2. **Routing is declarative, not coded.** The Python backend does not know how to reach Azure OpenAI. It sends `model_family` to APIM, and the LLM Gateway policy handles the rest.

3. **Backend pools provide load distribution.** Multiple Azure OpenAI deployments are grouped by model family. APIM distributes traffic evenly using equal weights and priorities.

4. **Policies are where the intelligence lives.** The LLM Gateway policy reads the request body, makes routing decisions, transforms the payload, validates and forwards the caller's JWT, and implements retry logic — all in declarative XML configuration.

5. **JWT forwarding eliminates secrets.** The App Service authenticates to Azure OpenAI using its own managed identity. The JWT is forwarded through APIM. No API keys are stored anywhere. The role assignment (`Cognitive Services OpenAI User`) is managed in Bicep.

6. **Observability is built in.** Custom headers (`X-Correlation-Id`, `X-Backend-Pool`), structured error responses, and APIM gateway logs make it possible to trace any request from client to Azure OpenAI and back.

7. **The architecture is extensible.** Adding a new Azure OpenAI deployment means adding a backend entry and updating the pool membership — no code changes. Adding a new model family means adding a `<when>` block to the policy and creating a new pool.

---

## Repository reference

| File | Relevance |
|------|-----------|
| `policies/public-api-policy.xml` | Public Chat API policy (passthrough + headers) |
| `policies/llm-gateway-policy.xml` | LLM Gateway policy (routing, auth, retry) |
| `infra/modules/apim.bicep` | APIM service instance, logger, diagnostics |
| `infra/modules/apim-apis.bicep` | Both APIs, operations, named values, product, policies |
| `infra/modules/apim-backends.bicep` | Individual backends and backend pools |
| `infra/modules/identity.bicep` | RBAC role assignment (App Service MI → Azure OpenAI) |
| `infra/main.parameters.json` | Backend URLs, pool definitions, deployment config |
| `backend/app/clients/apim_client.py` | Python HTTP client for the APIM LLM Gateway |
| `backend/app/services/llm_gateway.py` | Service layer (stub mode vs. real forwarding) |
| `backend/app/config/settings.py` | Environment-based configuration |
| `backend/app/models/schemas.py` | Request/response Pydantic models |
