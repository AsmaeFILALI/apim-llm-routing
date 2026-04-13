# LLM Gateway Backend — FastAPI LLM Router

Python FastAPI service that sits between APIM and the LLM Gateway.  
It validates incoming chat requests and forwards them to the APIM internal LLM Gateway for model-family routing.

## Folder structure

```
backend/
├── app/
│   ├── main.py              # FastAPI app entry-point + lifespan
│   ├── config/settings.py   # Pydantic-based environment config
│   ├── routes/chat.py       # POST /chat endpoint
│   ├── services/llm_gateway.py  # Business logic layer
│   ├── clients/apim_client.py   # httpx async client → APIM
│   ├── models/schemas.py    # Pydantic request / response models
│   └── utils/logging.py     # Structured logging
├── requirements.txt
├── startup.sh               # Azure App Service startup command
├── .env.example
└── README.md                # ← you are here
```

## Local development

```bash
cd backend
python -m venv .venv
source .venv/bin/activate    # Windows: .venv\Scripts\activate
pip install -r requirements.txt
cp .env.example .env         # edit values
uvicorn app.main:app --reload --port 8000
```

### Health check

```bash
curl http://localhost:8000/health
```

### Test chat endpoint locally

The backend calls APIM, so you need a reachable `APIM_GATEWAY_BASE_URL`.  
For local-only testing without APIM, you can point it to a mock server.

```bash
curl -X POST http://localhost:8000/chat \
  -H "Content-Type: application/json" \
  -d '{
    "model_family": "gpt-4o",
    "messages": [{"role":"user","content":"hello"}],
    "temperature": 0.5,
    "max_tokens": 100
  }'
```

## Environment variables

| Variable | Required | Description |
|---|---|---|
| `APIM_GATEWAY_BASE_URL` | yes | APIM gateway URL, e.g. `https://apim-llm-gateway.azure-api.net` |
| `APIM_LLM_CHAT_PATH` | no | Path on APIM for the LLM Gateway API (default `/llm/chat`) |
| `APIM_SUBSCRIPTION_KEY` | yes | APIM subscription key for the LLM Gateway product |
| `LLM_REQUEST_TIMEOUT` | no | Timeout in seconds (default `60`) |
| `LLM_MAX_RETRIES` | no | Max retries for transient errors (default `3`) |
| `LOG_LEVEL` | no | Python log level (default `INFO`) |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | no | App Insights connection string |

## Azure App Service deployment

The App Service is provisioned by Bicep in `infra/`.  
Code is deployed with `az webapp deploy`:

```bash
cd backend
zip -r ../deploy.zip . -x ".venv/*" "__pycache__/*" ".env"
az webapp deploy \
  --resource-group rg-llm-gateway \
  --name app-llm-gateway \
  --src-path ../deploy.zip \
  --type zip
```

The startup command is configured in Bicep:

```bash
gunicorn -w 4 -k uvicorn.workers.UvicornWorker app.main:app
```
