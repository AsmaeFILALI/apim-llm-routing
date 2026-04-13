"""Application settings loaded from environment variables."""

from functools import lru_cache
from pydantic_settings import BaseSettings


class Settings(BaseSettings):
    """Configuration for the LLM Gateway routing backend."""

    # App metadata
    app_name: str = "llm-gateway-router"
    app_version: str = "0.1.0"
    debug: bool = False

    # APIM LLM Gateway
    apim_gateway_base_url: str = ""
    apim_llm_chat_path: str = "/llm/chat"
    apim_subscription_key: str = ""

    # Timeouts and retries (seconds)
    llm_request_timeout: float = 60.0
    llm_max_retries: int = 3
    llm_retry_backoff_factor: float = 0.5

    # Allowed model families
    allowed_model_families: list[str] = ["gpt-4", "gpt-4o"]

    # Phase control
    stub_mode: bool = True  # Phase 1: return echo response; Phase 2+: forward to LLM Gateway

    # Application Insights
    applicationinsights_connection_string: str = ""

    # Logging
    log_level: str = "INFO"

    model_config = {"env_file": ".env", "env_file_encoding": "utf-8", "case_sensitive": False}


@lru_cache
def get_settings() -> Settings:
    """Return cached settings instance."""
    return Settings()
