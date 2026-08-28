# FDSGPT

A self-hosted chat + RAG stack on top of Ollama: a FastAPI backend and a
Next.js frontend you fully own (no Open WebUI dependency), plus a knowledge
base that auto-ingests whatever you drop into `ai-knowledge/`, merged
directly into the default model — no `#knowledge-base` mentions needed.

An earlier iteration customized Open WebUI directly (branding/theme on top
of its official image); that's kept under `branding/` + `scripts/deploy.sh`
as a fallback if you'd rather not run a custom frontend, but `backend/` +
`frontend/` is the primary, actively used path.

## What's here

- `backend/` — FastAPI service: JWT auth, RAG (chromadb + sentence-transformers)
  over your documents, streaming proxy to Ollama's chat API, knowledge
  upload/list/delete. See `backend/.env.example` for config.
- `frontend/` — Next.js app: login, chat with streaming responses, model
  picker, knowledge sidebar, in-app credential change. Styled with Tailwind
  using the same saffron accent as `branding/custom.css`.
- `systemd/` — user-level systemd unit templates to run both services
  permanently (start on boot, restart on crash).
- `ai-knowledge/` (contents gitignored) — drop documents here; picked up
  either via the frontend's upload button or the ingest cron job.
- `branding/`, `scripts/deploy.sh`, `scripts/ai-knowledge-ingest.py` —
  the Open WebUI-based fallback path (see "Alternative: Open WebUI" below).
- `scripts/setup-ai-server.sh` — from-scratch OS bootstrap for a full AI dev
  box (Docker, NVIDIA container toolkit, conda, PostgreSQL/TimescaleDB,
  systemd linger for the units in `systemd/`, etc). Only needed once per
  machine, and only for pieces you don't already have.
- `scripts/deploy-chat-lowvram.sh` — a lighter path for a machine with a
  small/old GPU (a few GB VRAM): native Ollama + small models + CPU-mode
  Open WebUI.

## Deploying on a new machine

Prerequisites: NVIDIA driver + Ollama running natively (reachable at
`http://localhost:11434`), Python 3.11+ with the packages in
`backend/requirements.txt`, and Node.js 20+. `scripts/setup-ai-server.sh`
(big GPU) or `scripts/deploy-chat-lowvram.sh` (small/old GPU) will get a bare
Ubuntu box there.

```bash
git clone <this-repo-url>
cd fdsgpt-stack

# Backend
cd backend
python -m venv venv && source venv/bin/activate   # or use an existing conda env
pip install -r requirements.txt
cp .env.example .env   # edit: ADMIN_USERNAME, ADMIN_PASSWORD, DEFAULT_MODEL, etc.
python -m uvicorn app.main:app --host 0.0.0.0 --port 8010

# Frontend (separate terminal)
cd ../frontend
npm install
echo "NEXT_PUBLIC_API_URL=http://localhost:8010" > .env.local
npm run build && npm start -- --port 3001
```

`DEFAULT_MODEL` should be sized to the GPU: a few-GB card wants something
like `qwen2.5:1.5b`; a datacenter GPU (A100/H100 class) can run
`deepseek-r1:70b` or bigger comfortably.

### Running permanently (systemd)

Copy the templates in `systemd/` into `~/.config/systemd/user/`, edit the
`WorkingDirectory`/`ExecStart` paths and `ADMIN_USERNAME`/`ADMIN_PASSWORD` to
match your setup, then:

```bash
systemctl --user daemon-reload
systemctl --user enable --now fdsgpt-backend fdsgpt-frontend
```

To survive a reboot without needing an active login session, enable linger
once (`scripts/setup-ai-server.sh` does this for you as its last step):

```bash
sudo loginctl enable-linger $USER
```

## Using it

- Open `http://<machine-ip>:3001`, log in with the admin account.
- Chat normally — the RAG step runs on every message automatically (not
  left up to the model to decide whether to search).
- Upload documents from the sidebar, or drop them into `ai-knowledge/` if
  you're running the ingest cron job too.
- Answers blend retrieved document content with the model's own general
  knowledge — it's additive context, not a restriction to only the docs.
- Change your login from Settings → "Change credentials" in the app.

## Customizing the look

It's a normal Next.js + Tailwind app — edit `frontend/src/app/*` and
`frontend/src/app/globals.css` directly (the accent color lives in the
`--accent-*` custom properties). Swap `frontend/public/logo.png` for your
own logo.

## Alternative: Open WebUI

If you'd rather not run a custom frontend, `branding/` + `scripts/deploy.sh`
sets up a similarly RAG-and-branded stack on top of Open WebUI's official
Docker image instead. See that script's header comment for its env vars.
Note: Open WebUI wipes and resyncs `backend/open_webui/static/*` from
`build/static/` on every boot, which is why its Dockerfile copies assets
into `build/static/` rather than `backend/open_webui/static/` directly.
