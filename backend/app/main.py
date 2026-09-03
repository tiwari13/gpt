from contextlib import asynccontextmanager

from fastapi import Depends, FastAPI, HTTPException, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import StreamingResponse
from pydantic import BaseModel

from . import auth, config, ollama_client, rag, watcher


@asynccontextmanager
async def lifespan(app: FastAPI):
    auth.ensure_admin_bootstrapped()
    watch_task = watcher.start_background_watch()
    yield
    watch_task.cancel()


app = FastAPI(title="FDSGPT API", lifespan=lifespan)

# Auth is a Bearer token in the Authorization header, not a cookie, so there's
# no credentialed-request/CSRF concern in opening this up - and it needs to be
# open because the frontend can be reached at any LAN IP for this host.
app.add_middleware(
    CORSMiddleware,
    allow_origins=config.CORS_ORIGINS,
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)


# ── Auth ──────────────────────────────────────────────────────────────────


class LoginRequest(BaseModel):
    username: str
    password: str


class CredentialsUpdateRequest(BaseModel):
    username: str
    password: str


@app.post("/api/auth/login")
def login(body: LoginRequest):
    if not auth.authenticate(body.username, body.password):
        raise HTTPException(status_code=401, detail="Invalid username or password")
    return {"token": auth.create_token(body.username)}


@app.post("/api/auth/credentials")
def update_credentials(body: CredentialsUpdateRequest, current_user: str = Depends(auth.get_current_user)):
    auth.set_credentials(body.username, body.password, previous_username=current_user)
    return {"token": auth.create_token(body.username)}


# ── Models ────────────────────────────────────────────────────────────────


@app.get("/api/models")
async def get_models(_: str = Depends(auth.get_current_user)):
    return {"models": await ollama_client.list_models(), "default": config.DEFAULT_MODEL}


# ── Chat (RAG + streaming) ───────────────────────────────────────────────


class ChatMessage(BaseModel):
    role: str
    content: str


class ChatRequest(BaseModel):
    messages: list[ChatMessage]
    model: str | None = None


RAG_PROMPT_TEMPLATE = """Use the following retrieved context to help answer the user's question if relevant. \
If the context isn't relevant, answer from your own knowledge instead. Cite sources inline as [filename] when \
you use them.

<context>
{context}
</context>"""


@app.post("/api/chat")
async def chat(body: ChatRequest, _: str = Depends(auth.get_current_user)):
    model = body.model or config.DEFAULT_MODEL
    messages = [m.model_dump() for m in body.messages]

    last_user_message = next((m["content"] for m in reversed(messages) if m["role"] == "user"), None)
    sources = []
    if last_user_message:
        hits = rag.retrieve(last_user_message)
        if hits:
            sources = [{"filename": h["filename"], "text": h["text"]} for h in hits]
            context = "\n\n".join(f"[{h['filename']}]: {h['text']}" for h in hits)
            messages = [{"role": "system", "content": RAG_PROMPT_TEMPLATE.format(context=context)}] + messages

    async def event_stream():
        import json as _json

        yield _json.dumps({"type": "sources", "sources": sources}) + "\n"
        async for chunk in ollama_client.stream_chat(model, messages):
            yield _json.dumps({"type": "content", "content": chunk}) + "\n"

    return StreamingResponse(event_stream(), media_type="application/x-ndjson")


# ── Knowledge base ────────────────────────────────────────────────────────


@app.get("/api/knowledge")
def list_knowledge(_: str = Depends(auth.get_current_user)):
    return {"files": rag.list_documents()}


@app.post("/api/knowledge/upload")
async def upload_knowledge(file: UploadFile, _: str = Depends(auth.get_current_user)):
    raw = await file.read()
    chunk_count = rag.ingest_document(file.filename, raw)
    return {"filename": file.filename, "chunks": chunk_count}


@app.delete("/api/knowledge/{filename}")
def delete_knowledge(filename: str, _: str = Depends(auth.get_current_user)):
    rag.delete_document(filename)
    return {"deleted": filename}


@app.get("/api/health")
def health():
    return {"status": "ok"}
