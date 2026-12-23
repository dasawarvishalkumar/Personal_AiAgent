from pydantic import BaseModel, Field


class ConversationOut(BaseModel):
    id: str
    title: str


class MessageIn(BaseModel):
    content: str = Field(min_length=1, max_length=8000)
    provider: str | None = None
    timezone: str | None = Field(default=None, max_length=64)  # IANA, e.g. Asia/Kolkata
    voice: bool = False  # reply will be spoken aloud → keep it short


class MessageOut(BaseModel):
    id: str
    role: str
    content: str


class ActionResultIn(BaseModel):
    ok: bool = True
    result: str = Field(default="", max_length=8000)
