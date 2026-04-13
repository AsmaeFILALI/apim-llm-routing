"""Pydantic models for request and response schemas."""

from typing import Literal

from pydantic import BaseModel, Field


class ChatMessage(BaseModel):
    """A single chat message."""

    role: Literal["system", "user", "assistant"]
    content: str = Field(..., min_length=1, max_length=32000)


class ChatRequest(BaseModel):
    """Inbound chat request from the client."""

    model_family: Literal["gpt-4", "gpt-4o"]
    messages: list[ChatMessage] = Field(..., min_length=1)
    temperature: float = Field(default=0.7, ge=0.0, le=2.0)
    max_tokens: int = Field(default=800, ge=1, le=128000)


class ChatChoice(BaseModel):
    """A single choice in the chat completion response."""

    index: int
    message: ChatMessage
    finish_reason: str | None = None


class UsageInfo(BaseModel):
    """Token usage information."""

    prompt_tokens: int = 0
    completion_tokens: int = 0
    total_tokens: int = 0


class ChatResponse(BaseModel):
    """Chat completion response returned to the client."""

    id: str = ""
    object: str = "chat.completion"
    model: str = ""
    choices: list[ChatChoice] = []
    usage: UsageInfo = UsageInfo()


class ErrorDetail(BaseModel):
    """Structured error detail."""

    code: str
    message: str


class ErrorResponse(BaseModel):
    """Structured error response."""

    error: ErrorDetail
