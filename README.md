# Internal LLM Gateway — Azure API Management PoC

An **internal LLM gateway** built on **Azure API Management (APIM)** that routes chat completion requests across multiple Azure OpenAI deployments using backend pools with round-robin load balancing.

## Why an Internal LLM Gateway?

Organizations often have multiple Azure OpenAI deployments across regions or model families. This project demonstrates how APIM can act as a **policy-driven LLM gateway** that:

- **Abstracts backend complexity** — callers send a single request with a `model_family` field; the gateway routes to the correct pool.
- **Load-balances across deployments** — round-robin distribution across multiple Azure OpenAI backends to spread token consumption.
- **Centralizes authentication** — the backend acquires a JWT via managed identity; APIM forwards it to Azure OpenAI (JWT forwarding pattern).
- **Adds resilience** — automatic retries on 429/5xx, timeout controls, and pool-level failover.
- **Decouples model management** — swap models, add regions, or rebalance capacity without changing application code.

## Architecture

```mermaid
flowchart LR
    Client([Client])
    subgraph APIM["Azure API Management"]
        PubAPI["Public API<br/>/api/chat"]
        LLMGW["LLM Gateway<br/>/llm/chat"]
        subgraph Pools["Backend Pools"]
            P4["gpt4-pool"]
            P4o["gpt4o-pool"]
        end
    end
    subgraph AppSvc["App Service (Linux)"]
        FastAPI["FastAPI Backend<br/>POST /chat"]
    end
    subgraph OpenAI["Azure OpenAI"]
        D41["gpt4-deployment-01<br/>Region A"]
        D42["gpt4-deployment-02<br/>Region B"]
        D4o1["gpt4o-deployment-01<br/>Region A"]
        D4o2["gpt4o-deployment-02<br/>Region B"]
    end

    Client -->|"POST + sub-key"| PubAPI
    PubAPI -->|forward| FastAPI
    FastAPI -->|"POST + Bearer JWT"| LLMGW
    LLMGW -->|"model_family=gpt-4"| P4
    LLMGW -->|"model_family=gpt-4o"| P4o
    P4 ---|round-robin| D41
    P4 ---|round-robin| D42
    P4o ---|round-robin| D4o1
    P4o ---|round-robin| D4o2
```

### Request Flow

1. **Client** sends `POST /api/chat` with a subscription key and a `model_family` field.
2. **APIM Public API** forwards the request to the **FastAPI backend** on App Service.
3. **Backend** validates the request, acquires a bearer JWT for `https://cognitiveservices.azure.com` via managed identity, and calls the **APIM LLM Gateway** (`/llm/chat`).
4. **LLM Gateway policy** reads `model_family`, selects the correct backend pool, strips `model_family`, rewrites the URI, and forwards the request with the JWT to **Azure OpenAI**.
5. The response flows back through the same chain to the client.

## Features

| Feature | Description |
|---|---|
| **Backend pool routing** | Requests routed by `model_family` to dedicated pools (`gpt4-pool`, `gpt4o-pool`) |
| **Round-robin load balancing** | Equal-weight distribution across pool members |
| **JWT forwarding** | Backend MI acquires token; APIM forwards it unchanged to Azure OpenAI |
| **Bearer token validation** | APIM policy validates `Authorization: Bearer` presence (401 if missing) |
| **Retry / resilience** | 3 retries on 429 / 5xx with exponential backoff |
| **Model-family abstraction** | Callers specify `gpt-4` or `gpt-4o`; backend URLs are managed in APIM |
| **Phased deployment** | Phase 1 (stub) → Phase 2-3 (live) with automated scripts |
| **Full Bicep IaC** | All Azure resources defined in parameterized Bicep templates |
| **Observability** | Application Insights + Log Analytics with APIM diagnostics |

## Repository Structure

```
├── README.md
├── backend/
│   ├── app/
│   │   ├── main.py                   # FastAPI entry-point
│   │   ├── config/settings.py        # Env-based configuration
│   │   ├── routes/chat.py            # POST /chat handler
│   │   ├── services/llm_gateway.py   # Business logic
│   │   ├── clients/apim_client.py    # APIM HTTP client + JWT acquisition
│   │   ├── models/schemas.py         # Pydantic schemas
│   │   └── utils/logging.py          # Structured logging
│   ├── requirements.txt
│   ├── startup.sh
│   ├── .env.example
│   └── README.md
├── infra/
│   ├── main.bicep                    # Full-stack orchestration
│   ├── main.parameters.json          # Sample parameters (edit before deploying)
│   ├── phase1.bicep                  # Phase 1 only (APIM + App Service)
│   ├── phase1.parameters.json
│   └── modules/
│       ├── monitoring.bicep          # Log Analytics + App Insights
│       ├── app-service.bicep         # App Service Plan + Web App
│       ├── openai.bicep              # Azure OpenAI accounts + deployments
│       ├── apim.bicep                # APIM service
│       ├── apim-apis.bicep           # APIM APIs + operations + policies
│       ├── apim-apis-phase1.bicep    # Phase 1 public API only
│       ├── apim-backends.bicep       # APIM backends + pools
│       └── identity.bicep            # RBAC role assignments
├── policies/
│   ├── public-api-policy.xml         # APIM policy for /api/chat
│   └── llm-gateway-policy.xml        # APIM policy for /llm/chat (routing + JWT)
├── scripts/
│   ├── deploy-phase1.sh / .ps1       # Phase 1 deployment automation
│   └── deploy-phase2-3.sh / .ps1     # Phase 2-3 deployment automation
├── tests/
│   ├── test-curl.sh                  # Smoke tests per model family
│   ├── test-routing.sh               # Routing isolation validation
│   ├── test-load-distribution.sh     # Round-robin verification + KQL
│   ├── test-negative.sh              # Error-path tests
│   ├── test-phase1.sh                # Phase 1 end-to-end validation
│   └── test_roundrobin.py            # Python round-robin test
├── docs/                             # See Documentation section below
└── .gitignore
```

## Documentation

| Document | Description |
|---|---|
| [Architecture](docs/architecture.md) | Component design, resource strategy, auth chain |
| [APIM Architecture & Policies](docs/apim-architecture-and-policies.md) | Deep dive into APIM configuration, policy walkthrough, request traces |
| [Internal LLM Gateway Setup](docs/internal-llm-gateway-setup-guide.md) | Step-by-step guide for building the internal LLM Gateway (Portal + Bicep) |
| [Deployment Guide](docs/deployment-guide.md) | Infrastructure and backend deployment commands |
| [Testing Guide](docs/testing-guide.md) | Test matrix, KQL queries, validation methods |
| [Troubleshooting](docs/troubleshooting.md) | Common issues, diagnostics, fixes |
| [Backend README](backend/README.md) | Backend-specific setup, env vars, local development |

## Getting Started

### Prerequisites

- Azure CLI ≥ 2.61
- Azure subscription with **Owner** or **Contributor + User Access Administrator** role
- GPT-4 / GPT-4o model access approved in your target regions
- Python 3.11+ (for local development)

### 1. Configure Parameters

Edit `infra/main.parameters.json` with your values:

- `baseName` — a short prefix for all resources (e.g. `llm-gateway`)
- `apimPublisherEmail` — your email
- `openaiResources` — your Azure OpenAI resource names and regions
- `apimBackendDefinitions` — your deployment URLs

### 2. Deploy Infrastructure

```bash
# Create resource group
az group create --name <your-resource-group> --location <region>

# Deploy (Phase 1 for stub mode, or main.bicep for full stack)
az deployment group create \
  --resource-group <your-resource-group> \
  --template-file infra/main.bicep \
  --parameters @infra/main.parameters.json
```

Or use the automated scripts:

```bash
./scripts/deploy-phase1.sh <resource-group> <region>       # Phase 1
./scripts/deploy-phase2-3.sh <resource-group> <region>     # Full stack
```

### 3. Deploy Backend

```bash
cd backend
zip -r ../deploy.zip . -x ".venv/*" "__pycache__/*" ".env"
az webapp deploy \
  --resource-group <your-resource-group> \
  --name <your-app-service-name> \
  --src-path ../deploy.zip \
  --type zip
```

### 4. Test

```bash
APIM_URL="https://<your-apim-name>.azure-api.net"
SUB_KEY="<your-subscription-key>"

curl -X POST "${APIM_URL}/api/chat" \
  -H "Content-Type: application/json" \
  -H "Ocp-Apim-Subscription-Key: ${SUB_KEY}" \
  -d '{"model_family":"gpt-4o","messages":[{"role":"user","content":"Hello"}],"temperature":0.2,"max_tokens":100}'
```

### Local Development

```bash
cd backend
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env   # fill in values
uvicorn app.main:app --reload --port 8000
```

### Environment Variables

| Variable | Required | Description |
|---|---|---|
| `APIM_GATEWAY_BASE_URL` | yes | Your APIM gateway URL |
| `APIM_LLM_CHAT_PATH` | no | LLM Gateway path (default `/llm/chat`) |
| `APIM_SUBSCRIPTION_KEY` | yes | APIM subscription key |
| `STUB_MODE` | no | `true` for stub responses (default), `false` for live |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | no | App Insights connection string |

See [backend/.env.example](backend/.env.example) for the full list.

## Request Contract

```json
{
  "model_family": "gpt-4",
  "messages": [
    { "role": "system", "content": "You are a helpful assistant." },
    { "role": "user", "content": "Explain zero trust in simple terms." }
  ],
  "temperature": 0.2,
  "max_tokens": 800
}
```

Allowed `model_family` values: `gpt-4`, `gpt-4o`. Extend by adding more pools in `main.parameters.json`.

## Public Repository Notes

This repository has been sanitized for public release:

- **No real secrets** — all API keys, subscription keys, and tokens are replaced with `<placeholder>` values.
- **No real resource names** — Azure resource names, endpoints, and URLs use generic names. Update `main.parameters.json` and `.env.example` with your own values before deploying.
- **No personal information** — emails and identifiers have been replaced.
- All sensitive configuration is loaded from environment variables or Bicep parameters at deploy time.

## Assumptions (PoC Scope)

1. Two Azure OpenAI resources across two regions
2. GPT-4 and GPT-4o model families (parameterized — easily extended)
3. APIM **Developer** tier (not production-grade)
4. App Service **B1** tier
5. Public endpoints (no private networking)
6. Single resource group deployment

## Future Production Improvements

- **Networking** — VNET-injected APIM (Premium SKU), App Service VNET integration, private endpoints for Azure OpenAI
- **Authentication** — Entra ID OAuth (`validate-jwt`) for client auth
- **Scaling** — Premium APIM, autoscaling App Service
- **Caching** — APIM response caching for repeated prompts
- **Rate limiting** — Per-client rate policies, TPM alignment
- **Circuit breaker** — APIM backend circuit breaker for throttled backends
- **Streaming** — SSE support for streaming chat completions
- **CI/CD** — GitHub Actions or Azure DevOps pipeline for automated deployment
- **Security** — WAF via Azure Front Door, DDoS protection, content filtering

## License

This project is provided as a proof of concept. See [LICENSE](LICENSE) for details.
