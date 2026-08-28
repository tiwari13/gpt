#!/usr/bin/env python3
"""
Watches a folder for files and pushes any new/changed ones into an Open WebUI
Knowledge base, so anything dropped in that folder becomes queryable in chat
(attached automatically if the deploy script's model override is in place,
or via Workspace > Knowledge / #<kb-name> in a chat otherwise).

Not a live filesystem watch - run on a schedule (cron) since Open WebUI has
no built-in directory sync in this version. State (which files are already
ingested, by content hash) is tracked in <watch-dir>/.ingest_state.json so
re-runs are cheap and only touch what changed.

Configurable via env vars (all optional, defaults match deploy.sh):
  FDSGPT_URL           base URL of the Open WebUI instance (default http://localhost:3000)
  FDSGPT_WATCH_DIR     folder to watch (default ./ai-knowledge next to this repo)
  FDSGPT_KB_NAME       knowledge base name (default "ai-knowledge")
  FDSGPT_API_KEY_FILE  file holding the Open WebUI API key (default ./secrets/api_key)
"""
import hashlib
import json
import os
import sys
import time
from pathlib import Path

import requests

REPO_ROOT = Path(__file__).resolve().parent.parent
BASE_URL = os.environ.get("FDSGPT_URL", "http://localhost:3000")
WATCH_DIR = Path(os.environ.get("FDSGPT_WATCH_DIR", REPO_ROOT / "ai-knowledge"))
STATE_FILE = WATCH_DIR / ".ingest_state.json"
KB_NAME = os.environ.get("FDSGPT_KB_NAME", "ai-knowledge")
API_KEY_FILE = Path(os.environ.get("FDSGPT_API_KEY_FILE", REPO_ROOT / "secrets" / "api_key"))

SKIP_NAMES = {".ingest_state.json"}


def load_state():
    if STATE_FILE.exists():
        return json.loads(STATE_FILE.read_text())
    return {}


def save_state(state):
    STATE_FILE.write_text(json.dumps(state, indent=2))


def file_hash(path):
    h = hashlib.sha256()
    h.update(path.read_bytes())
    return h.hexdigest()


def api(session, method, path, **kwargs):
    resp = session.request(method, f"{BASE_URL}{path}", **kwargs)
    resp.raise_for_status()
    return resp.json()


def get_or_create_kb(session):
    kbs = api(session, "GET", "/api/v1/knowledge/")["items"]
    for kb in kbs:
        if kb["name"] == KB_NAME:
            return kb["id"]
    kb = api(
        session,
        "POST",
        "/api/v1/knowledge/create",
        json={"name": KB_NAME, "description": "Auto-ingested from /home/web/ai-knowledge"},
    )
    return kb["id"]


def main():
    WATCH_DIR.mkdir(parents=True, exist_ok=True)

    if not API_KEY_FILE.exists():
        sys.exit(f"API key file not found: {API_KEY_FILE}")
    api_key = API_KEY_FILE.read_text().strip()

    session = requests.Session()
    session.headers["Authorization"] = f"Bearer {api_key}"

    state = load_state()
    kb_id = get_or_create_kb(session)

    current_files = [
        p for p in WATCH_DIR.iterdir() if p.is_file() and p.name not in SKIP_NAMES
    ]

    changed = 0
    for path in current_files:
        h = file_hash(path)
        prev = state.get(path.name)
        if prev and prev.get("hash") == h:
            continue  # unchanged, already ingested

        # Upload the file
        with open(path, "rb") as f:
            uploaded = api(
                session,
                "POST",
                "/api/v1/files/",
                files={"file": (path.name, f)},
            )
        file_id = uploaded["id"]

        # Upload is async (chunking/embedding happens in the background) - wait
        # for it to finish before attaching it to the knowledge base, otherwise
        # file/add fails or attaches an empty/partial document.
        for _ in range(60):
            status = api(session, "GET", f"/api/v1/files/{file_id}/process/status")
            if status.get("status") == "completed":
                break
            time.sleep(2)
        else:
            print(f"warning: {path.name} still processing after 120s, adding anyway")

        # If we'd previously ingested an older version, remove it from the KB first
        if prev and prev.get("file_id"):
            try:
                api(
                    session,
                    "POST",
                    f"/api/v1/knowledge/{kb_id}/file/remove",
                    json={"file_id": prev["file_id"]},
                )
            except requests.HTTPError:
                pass  # already gone, fine

        api(
            session,
            "POST",
            f"/api/v1/knowledge/{kb_id}/file/add",
            json={"file_id": file_id},
        )

        state[path.name] = {"hash": h, "file_id": file_id}
        changed += 1
        print(f"ingested: {path.name}")

    # For files removed from the folder, remove them from the KB and delete
    # the uploaded file object too - not just drop them from local state.
    current_names = {p.name for p in current_files}
    for name in list(state.keys()):
        if name not in current_names:
            file_id = state[name].get("file_id")
            if file_id:
                try:
                    api(
                        session,
                        "POST",
                        f"/api/v1/knowledge/{kb_id}/file/remove",
                        json={"file_id": file_id},
                    )
                except requests.HTTPError:
                    pass
                try:
                    api(session, "DELETE", f"/api/v1/files/{file_id}")
                except requests.HTTPError:
                    pass
            del state[name]
            changed += 1
            print(f"removed (file deleted locally): {name}")

    save_state(state)
    print(f"done. {changed} change(s), {len(current_files)} file(s) in folder.")


if __name__ == "__main__":
    main()
