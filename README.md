# FDSGPT

A self-hosted, branded chat + RAG stack: Ollama + Open WebUI, custom name/logo/theme,
and a knowledge base that auto-ingests whatever you drop into `ai-knowledge/`,
merged directly into the default model (no `#knowledge-base` mentions needed).

## What's here

- `branding/` — Dockerfile that layers custom branding onto the official
  `open-webui:cuda` image (name, favicon/logo, theme CSS) plus the asset files.
- `scripts/deploy.sh` — builds the image, runs the container, creates the
  admin account, sets up the knowledge base, and wires a model override so
  the default model always has RAG attached. Idempotent — re-run any time
  you change branding or want to switch the default model.
- `scripts/ai-knowledge-ingest.py` — cron job that watches `ai-knowledge/`
  and syncs new/changed/deleted files into the knowledge base.
- `scripts/setup-ai-server.sh` — from-scratch OS bootstrap for a full AI dev
  box (Docker, NVIDIA container toolkit, conda, PostgreSQL/TimescaleDB, etc).
  Only needed once per machine, and only for pieces you don't already have.
- `scripts/deploy-chat-lowvram.sh` — a lighter path for a machine with a
  small/old GPU (a few GB VRAM): native Ollama + small models + CPU-mode
  Open WebUI, skipping the CUDA-heavy image in `branding/`.
- `secrets/` (gitignored) — generated on first deploy: the Open WebUI
  secret key and an API key for the ingest script. Never committed.
- `ai-knowledge/` (contents gitignored) — drop documents here.

## Deploying on a new machine

Prerequisites: NVIDIA driver, Docker with the NVIDIA Container Toolkit
(`--gpus all` working), and Ollama running natively and reachable at
`http://host.docker.internal:11434` from containers. If you're starting from
a bare Ubuntu box, `scripts/setup-ai-server.sh` (big GPU) or
`scripts/deploy-chat-lowvram.sh` (small/old GPU) will get you there.

```bash
git clone <this-repo-url>
cd fdsgpt-stack

ADMIN_EMAIL=you@example.com \
ADMIN_PASSWORD='choose-a-real-password' \
DEFAULT_MODEL=deepseek-r1:70b \
  ./scripts/deploy.sh
```

`DEFAULT_MODEL` should be sized to the GPU: a few-GB card wants something
like `qwen2.5:1.5b`; a datacenter GPU (A100/H100 class) can run
`deepseek-r1:70b` or bigger comfortably. See `deploy.sh`'s header comment
for the full list of env vars (port, function-calling mode, etc).

Re-running `deploy.sh` after editing `branding/custom.css`, swapping
`DEFAULT_MODEL`, or changing other settings rebuilds the image and recreates
the container — your admin login, knowledge base, and secret key all survive
because they're either persisted in the `open-webui` Docker volume or in
`secrets/` on disk.

## Using it

- Open `http://<machine-ip>:3000`.
- Chat normally — the default model already has your knowledge base
  attached (forced retrieval every message via `function_calling: legacy`,
  not left up to the model to decide).
- Drop a PDF/`.docx`/`.md`/`.txt` into `ai-knowledge/`; the cron job picks
  it up within 5 minutes (or run `scripts/ai-knowledge-ingest.py` directly
  to force it now).
- Answers blend retrieved document content with the model's own general
  knowledge — it's additive context, not a restriction to only the docs.

## Customizing the look

Edit `branding/custom.css` (Tailwind v4 exposes its palette as CSS custom
properties, e.g. `--color-emerald-500`, overridden here with `!important`
since Open WebUI's own stylesheet loads after this one) or swap the PNG/SVG
assets in `branding/`, then re-run `deploy.sh`.

Note: Open WebUI wipes and resyncs `backend/open_webui/static/*` from
`build/static/` on every boot — that's why the Dockerfile copies assets into
`build/static/`, not `backend/open_webui/static/` directly.
