"""Chat route — public-facing endpoint forwarded by APIM."""

import logging

import httpx
from fastapi import APIRouter, HTTPException

from app.models.schemas import ChatRequest, ChatResponse, ErrorResponse, ErrorDetail

logger = logging.getLogger(__name__)
router = APIRouter(tags=["chat"])

# Late-bound reference; wired in main.py via app.state
_service = None


def _get_service():
    from app.main import app  # noqa: C0415

    return app.state.llm_service


@router.post(
    "/chat",
    response_model=ChatResponse,
    responses={
        400: {"model": ErrorResponse},
        502: {"model": ErrorResponse},
        504: {"model": ErrorResponse},
    },
)
async def chat_completion(request: ChatRequest):
    """Receive a chat request, validate it, and forward to the APIM LLM Gateway."""
    service = _get_service()
    try:
        result = await service.process_chat(request)
        return result
    except httpx.TimeoutException:
        logger.error("Timeout calling APIM LLM Gateway for model_family=%s", request.model_family)
        raise HTTPException(
            status_code=504,
            detail=ErrorDetail(code="gateway_timeout", message="LLM gateway request timed out").model_dump(),
        )
    except httpx.HTTPStatusError as exc:
        logger.error(
            "HTTP error from APIM LLM Gateway | status=%s | model_family=%s",
            exc.response.status_code,
            request.model_family,
        )
        raise HTTPException(
            status_code=502,
            detail=ErrorDetail(
                code="bad_gateway",
                message=f"LLM gateway returned {exc.response.status_code}",
            ).model_dump(),
        )
    except Exception:
        logger.exception("Unexpected error processing chat request")
        raise HTTPException(
            status_code=500,
            detail=ErrorDetail(code="internal_error", message="An unexpected error occurred").model_dump(),
        )
