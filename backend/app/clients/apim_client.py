"""HTTP client for calling the APIM LLM Gateway.

Authentication model (JWT forwarding):
  This client acquires a token for https://cognitiveservices.azure.com
  using the App Service managed identity (via azure-identity
  DefaultAzureCredential) and sends it as a Bearer token to APIM.
  APIM forwards the token as-is to the Azure OpenAI / Foundry backend.
"""

import logging
from typing import Any

import httpx
from azure.identity.aio import DefaultAzureCredential

from app.config.settings import Settings

logger = logging.getLogger(__name__)

# The resource / audience that Azure OpenAI expects in the JWT.
_AZURE_COGNITIVE_SERVICES_SCOPE = "https://cognitiveservices.azure.com/.default"


class ApimClient:
    """Async HTTP client that forwards requests to the APIM LLM Gateway.

    Acquires a bearer token for Azure Cognitive Services via
    DefaultAzureCredential and includes it in every request so that
    APIM can forward it to the AI backend.
    """

    def __init__(self, settings: Settings) -> None:
        self._base_url = settings.apim_gateway_base_url.rstrip("/")
        self._llm_path = settings.apim_llm_chat_path
        self._subscription_key = settings.apim_subscription_key
        self._timeout = settings.llm_request_timeout
        self._max_retries = settings.llm_max_retries
        self._backoff = settings.llm_retry_backoff_factor
        self._client: httpx.AsyncClient | None = None
        self._credential = DefaultAzureCredential()

    async def _get_client(self) -> httpx.AsyncClient:
        if self._client is None or self._client.is_closed:
            transport = httpx.AsyncHTTPTransport(retries=self._max_retries)
            self._client = httpx.AsyncClient(
                base_url=self._base_url,
                transport=transport,
                timeout=httpx.Timeout(self._timeout),
            )
        return self._client

    async def _get_bearer_token(self) -> str:
        """Acquire an access token for Azure Cognitive Services.

        Uses DefaultAzureCredential which resolves to the App Service
        managed identity when running on Azure, and to az login / env
        vars during local development.
        """
        token = await self._credential.get_token(_AZURE_COGNITIVE_SERVICES_SCOPE)
        return token.token

    async def chat_completion(self, payload: dict[str, Any]) -> dict[str, Any]:
        """Send a chat completion request to the APIM LLM Gateway.

        The payload is forwarded as-is; APIM performs model-family routing.
        The Authorization: Bearer <JWT> header is included so APIM can
        forward it to the Azure OpenAI backend.
        """
        client = await self._get_client()
        url = self._llm_path

        bearer_token = await self._get_bearer_token()

        headers: dict[str, str] = {
            "Content-Type": "application/json",
            "Authorization": f"Bearer {bearer_token}",
        }
        if self._subscription_key:
            headers["Ocp-Apim-Subscription-Key"] = self._subscription_key

        logger.info(
            "Calling APIM LLM Gateway | url=%s | model_family=%s",
            url,
            payload.get("model_family", "unknown"),
        )

        response = await client.post(url, json=payload, headers=headers)
        response.raise_for_status()

        data: dict[str, Any] = response.json()
        # Capture backend identity header if present (for testing/observability)
        backend_id = response.headers.get("X-Backend-Id", "")
        if backend_id:
            logger.info("Response served by backend: %s", backend_id)

        return data

    async def close(self) -> None:
        if self._client and not self._client.is_closed:
            await self._client.aclose()
        await self._credential.close()
