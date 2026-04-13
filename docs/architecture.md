# Architecture — Internal LLM Gateway PoC

## Overview

This PoC implements a two-hop routing architecture using Azure API Management to route LLM requests to the correct model family backend pool.

## Request flow

```
Client
  │
  ├─► APIM Public API (/api/chat)
  │         │
  │         ├─► FastAPI on App Service (/chat)
  │         │         │
  │         │         ├─► APIM LLM Gateway (/llm/chat)
  │         │         │         │
  │         │         │         ├─► [choose by model_family]
  │         │         │         │
  │         │         │         ├── gpt-4  → gpt4-pool (round-robin)
  │         │         │         │              ├── gpt4-deployment-01 (aoai-primary)
  │         │         │         │              └── gpt4-deployment-02 (aoai-secondary)
  │         │         │         │
  │         │         │         └── gpt-4o → gpt4o-pool (round-robin)
  │         │         │                        ├── gpt4o-deployment-01 (aoai-primary)
  │         │         │                        └── gpt4o-deployment-02 (aoai-secondary)
  │         │         │
  │         │         ◄── response ──────────────┘
  │         ◄── response ────────────┘
  ◄── response ──────────┘
```

## Components

| Component | Azure resource | Purpose |
|---|---|---|
| APIM | `apim-llm-gateway` | API gateway — public entry point + internal LLM router |
| App Service | `app-llm-gateway` | FastAPI backend — validates and forwards requests |
| Azure OpenAI #1 | `aoai-primary` (Canada East) | Hosts GPT-4/4o deployment-01 |
| Azure OpenAI #2 | `aoai-secondary` (East US) | Hosts GPT-4/4o deployment-02 |
| App Insights | `appi-llm-gateway` | APM + distributed tracing |
| Log Analytics | `log-llm-gateway` | Central log sink |

## Authentication chain

```
Client ──[subscription-key]──► APIM Public API
  ──[HTTP forward]──► App Service
    ──[subscription-key]──► APIM LLM Gateway
      ──[managed-identity]──► Azure OpenAI
```

- **Client → APIM:** APIM subscription key (`Ocp-Apim-Subscription-Key` header)
- **APIM → App Service:** Direct HTTP forwarding (same VNET or public endpoint)
- **App Service → APIM LLM Gateway:** APIM subscription key (stored as app setting)
- **APIM → Azure OpenAI:** System-assigned managed identity with `Cognitive Services OpenAI User` role

## Azure OpenAI resource design

### Why multiple resources?

| Approach | Pros | Cons |
|---|---|---|
| **Multiple resources (chosen)** | Distinct base URLs map cleanly to APIM backends; per-resource rate limits; multi-region resilience | More resources to manage |
| Single resource | Simpler single endpoint | Shared TPM/RPM limits; single point of failure; APIM backends differ only by path |

The PoC uses **2 Azure OpenAI resources across different regions** to:
- Demonstrate multi-region pool distribution
- Avoid per-resource TPM contention
- Provide clean APIM backend separation

### Deployment matrix

| Resource | Region | GPT-4 (gpt-4.1) | GPT-4o |
|---|---|---|---|
| `aoai-primary` | Canada East | `gpt4-deployment-01` | `gpt4o-deployment-01` |
| `aoai-secondary` | East US | `gpt4-deployment-02` | `gpt4o-deployment-02` |

## APIM backend pool configuration

Each pool uses **equal weight (1) and equal priority (1)** on all members, which causes APIM to distribute traffic in a round-robin fashion.

Traffic isolation is enforced by the `<choose>` policy block in the LLM Gateway:
- `model_family=gpt-4` → `gpt4-pool` only
- `model_family=gpt-4o` → `gpt4o-pool` only
