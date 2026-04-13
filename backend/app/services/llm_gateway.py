"""LLM Gateway service — orchestrates validation and APIM forwarding."""

import logging
import uuid
from typing import Any

from app.clients.apim_client import ApimClient
from app.models.schemas import ChatRequest

logger = logging.getLogger(__name__)


class LlmGatewayService:
    """Thin service layer between the route handler and the APIM client."""

    def __init__(self, apim_client: ApimClient, stub_mode: bool = False) -> None:
        self._apim = apim_client
        self._stub_mode = stub_mode
        if self._stub_mode:
            logger.info("LlmGatewayService running in STUB MODE (Phase 1)")

    async def process_chat(self, request: ChatRequest) -> dict[str, Any]:
        """Validate and forward a chat request to the APIM LLM Gateway."""
        logger.info(
            "Processing chat request | model_family=%s | messages=%d | stub_mode=%s",
            request.model_family,
            len(request.messages),
            self._stub_mode,
        )

        # Phase 1 stub: return an echo response proving the request was validated
        if self._stub_mode:
            return self._build_stub_response(request)

        # Phase 2+: forward to APIM LLM Gateway
        payload: dict[str, Any] = {
            "model_family": request.model_family,
            "messages": [m.model_dump() for m in request.messages],
            "temperature": request.temperature,
            "max_tokens": request.max_tokens,
        }

        result = await self._apim.chat_completion(payload)
        return result

    @staticmethod
    def _build_stub_response(request: ChatRequest) -> dict[str, Any]:
        """Build a structured echo response for Phase 1 validation."""
        return {
            "id": f"stub-{uuid.uuid4().hex[:12]}",
            "object": "chat.completion",
            "model": f"stub-{request.model_family}",
            "choices": [
                {
                    "index": 0,
                    "message": {
                        "role": "assistant",
                        "content": (
                            f"[STUB] Phase 1 echo — request validated. "
                            f"model_family={request.model_family}, "
                            f"messages={len(request.messages)}, "
                            f"temperature={request.temperature}, "
                            f"max_tokens={request.max_tokens}"
                        ),
                    },
                    "finish_reason": "stop",
                }
            ],
            "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
        }
