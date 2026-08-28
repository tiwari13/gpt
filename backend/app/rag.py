import uuid
from pathlib import Path

import chromadb
from sentence_transformers import SentenceTransformer

from . import config

_embedder: SentenceTransformer | None = None
_collection = None


def _get_embedder() -> SentenceTransformer:
    global _embedder
    if _embedder is None:
        _embedder = SentenceTransformer(config.EMBEDDING_MODEL)
    return _embedder


def _get_collection():
    global _collection
    if _collection is None:
        client = chromadb.PersistentClient(path=str(config.CHROMA_DIR))
        _collection = client.get_or_create_collection("knowledge")
    return _collection


def embed(texts: list[str]) -> list[list[float]]:
    return _get_embedder().encode(texts, convert_to_numpy=True).tolist()


def extract_text(filename: str, raw: bytes) -> str:
    suffix = Path(filename).suffix.lower()
    if suffix == ".pdf":
        from pypdf import PdfReader
        import io

        reader = PdfReader(io.BytesIO(raw))
        return "\n".join(page.extract_text() or "" for page in reader.pages)
    if suffix == ".docx":
        import docx
        import io

        doc = docx.Document(io.BytesIO(raw))
        return "\n".join(p.text for p in doc.paragraphs)
    return raw.decode("utf-8", errors="ignore")


def chunk_text(text: str, size: int = config.CHUNK_SIZE, overlap: int = config.CHUNK_OVERLAP) -> list[str]:
    chunks = []
    start = 0
    while start < len(text):
        end = start + size
        chunks.append(text[start:end])
        start = end - overlap
        if start <= 0:
            break
    return [c.strip() for c in chunks if c.strip()]


def ingest_document(filename: str, raw: bytes) -> int:
    """Extracts, chunks, embeds, and stores a document. Replaces any prior
    version of the same filename. Returns the number of chunks stored."""
    text = extract_text(filename, raw)
    chunks = chunk_text(text)
    if not chunks:
        return 0

    collection = _get_collection()
    delete_document(filename)

    ids = [f"{filename}::{uuid.uuid4().hex}" for _ in chunks]
    embeddings = embed(chunks)
    metadatas = [{"filename": filename, "chunk_index": i} for i in range(len(chunks))]
    collection.add(ids=ids, embeddings=embeddings, documents=chunks, metadatas=metadatas)
    return len(chunks)


def delete_document(filename: str) -> None:
    collection = _get_collection()
    collection.delete(where={"filename": filename})


def list_documents() -> list[str]:
    collection = _get_collection()
    result = collection.get(include=["metadatas"])
    return sorted({m["filename"] for m in result["metadatas"]})


def retrieve(query: str, top_k: int = config.RAG_TOP_K) -> list[dict]:
    collection = _get_collection()
    if collection.count() == 0:
        return []
    query_embedding = embed([query])[0]
    result = collection.query(query_embeddings=[query_embedding], n_results=min(top_k, collection.count()))
    hits = []
    for doc, meta, dist in zip(result["documents"][0], result["metadatas"][0], result["distances"][0]):
        hits.append({"text": doc, "filename": meta["filename"], "distance": dist})
    return hits
