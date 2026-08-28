import asyncio
import logging

from watchfiles import Change, awatch

from . import config, rag

log = logging.getLogger("fdsgpt.watcher")

SKIP_PREFIXES = (".",)


def _should_skip(name: str) -> bool:
    return name.startswith(SKIP_PREFIXES)


def _sync_existing() -> None:
    """On startup: ingest anything already in the folder that isn't in the
    knowledge base yet, and drop anything in the knowledge base whose file
    no longer exists on disk (covers changes made while the service was down)."""
    config.WATCH_DIR.mkdir(parents=True, exist_ok=True)

    on_disk = {p.name for p in config.WATCH_DIR.iterdir() if p.is_file() and not _should_skip(p.name)}
    known = set(rag.list_documents())

    for filename in on_disk - known:
        path = config.WATCH_DIR / filename
        try:
            chunks = rag.ingest_document(filename, path.read_bytes())
            log.info("startup sync: ingested %s (%d chunks)", filename, chunks)
        except Exception:
            log.exception("startup sync: failed to ingest %s", filename)

    for filename in known - on_disk:
        rag.delete_document(filename)
        log.info("startup sync: removed %s (no longer on disk)", filename)


async def watch_folder() -> None:
    _sync_existing()
    config.WATCH_DIR.mkdir(parents=True, exist_ok=True)

    async for changes in awatch(config.WATCH_DIR):
        for change_type, path_str in changes:
            filename = path_str.rsplit("/", 1)[-1]
            if _should_skip(filename):
                continue

            if change_type in (Change.added, Change.modified):
                path = config.WATCH_DIR / filename
                if not path.is_file():
                    continue
                try:
                    chunks = rag.ingest_document(filename, path.read_bytes())
                    log.info("ingested %s (%d chunks)", filename, chunks)
                except Exception:
                    log.exception("failed to ingest %s", filename)
            elif change_type == Change.deleted:
                rag.delete_document(filename)
                log.info("removed %s", filename)


def start_background_watch() -> asyncio.Task:
    return asyncio.create_task(watch_folder())
