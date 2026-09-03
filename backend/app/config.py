import os
import secrets
from pathlib import Path

BACKEND_ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = Path(os.environ.get("FDSGPT_DATA_DIR", BACKEND_ROOT / "data"))
DATA_DIR.mkdir(parents=True, exist_ok=True)

OLLAMA_BASE_URL = os.environ.get("OLLAMA_BASE_URL", "http://localhost:11434")
DEFAULT_MODEL = os.environ.get("DEFAULT_MODEL", "qwen3.5:4b")
EMBEDDING_MODEL = os.environ.get("EMBEDDING_MODEL", "sentence-transformers/all-MiniLM-L6-v2")

CHROMA_DIR = DATA_DIR / "chroma"
USERS_FILE = DATA_DIR / "users.json"
JWT_SECRET_FILE = DATA_DIR / "jwt_secret"

# "*" by default: the frontend can be reached at any of this host's LAN IPs,
# and auth is a Bearer token (not a cookie), so there's nothing credentialed
# for a fixed origin list to protect here. Set CORS_ORIGINS to a comma-separated
# list to lock it down instead.
CORS_ORIGINS = os.environ.get("CORS_ORIGINS", "*").split(",")

# Same folder Open WebUI's ai-knowledge-ingest.py cron job watches, so
# dropping a file in one place feeds both UIs' knowledge bases.
WATCH_DIR = Path(os.environ.get("FDSGPT_WATCH_DIR", "/home/web/ai-knowledge"))

RAG_TOP_K = int(os.environ.get("RAG_TOP_K", "4"))
CHUNK_SIZE = int(os.environ.get("CHUNK_SIZE", "1000"))
CHUNK_OVERLAP = int(os.environ.get("CHUNK_OVERLAP", "150"))


def get_jwt_secret() -> str:
    if not JWT_SECRET_FILE.exists():
        JWT_SECRET_FILE.write_text(secrets.token_hex(32))
        JWT_SECRET_FILE.chmod(0o600)
    return JWT_SECRET_FILE.read_text().strip()
