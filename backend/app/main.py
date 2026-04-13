"""FastAPI application entry-point."""

import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from app.clients.apim_client import ApimClient
from app.config.settings import get_settings
from app.routes.chat import router as chat_router
from app.services.llm_gateway import LlmGatewayService
from app.utils.logging import setup_logging

logger = logging.getLogger(__name__)


@asynccontextmanager
async def lifespan(application: FastAPI):
    """Startup / shutdown lifecycle."""
    settings = get_settings()
    setup_logging(settings.log_level)
    logger.info("Starting %s v%s", settings.app_name, settings.app_version)

    apim_client = ApimClient(settings)
    application.state.llm_service = LlmGatewayService(apim_client, stub_mode=settings.stub_mode)

    yield

    await apim_client.close()
    logger.info("Shutdown complete")


app = FastAPI(
    title="Internal LLM Gateway",
    version="0.1.0",
    description="FastAPI backend that validates user requests and forwards them to APIM LLM Gateway for model-family routing.",
    lifespan=lifespan,
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],  # Restrict in production
    allow_methods=["POST", "GET"],
    allow_headers=["*"],
)

app.include_router(chat_router)


@app.get("/health", tags=["health"])
async def health():
    """Liveness / readiness probe."""
    return {"status": "healthy", "version": "0.1.0"}
