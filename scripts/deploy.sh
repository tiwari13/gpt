#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Deploys the FDSGPT stack (branded Open WebUI + Ollama RAG) on a machine
# that already has: NVIDIA driver, Docker (+ nvidia-container-toolkit for
# --gpus), and Ollama running natively (see ../scripts/setup-ai-server.sh or
# ../scripts/deploy-chat-lowvram.sh for a from-scratch OS setup).
#
# Idempotent: safe to re-run. Re-running after a config change (new default
# model, custom.css edit, etc.) rebuilds the image and recreates the
# container while preserving the secret key, admin login, and knowledge base.
#
# Configure via env vars (all optional except ADMIN_EMAIL/ADMIN_PASSWORD on
# first run):
#   ADMIN_EMAIL, ADMIN_PASSWORD   admin account to create on first run
#   WEBUI_NAME        default: FDSGPT
#   DEFAULT_MODEL     an Ollama model tag to make the RAG-enabled default,
#                     e.g. "qwen2.5:1.5b" on a small GPU, "deepseek-r1:70b"
#                     on something like an A100. default: qwen2.5:1.5b
#   OLLAMA_BASE_URL   default: http://host.docker.internal:11434
#   WEBUI_PORT        default: 3000
#   FUNCTION_CALLING  "legacy" (guaranteed retrieval every message, default)
#                     or "native" (model decides whether to search)
# ---------------------------------------------------------------------------
set -euo pipefail

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)
SECRETS_DIR="$REPO_ROOT/secrets"
mkdir -p "$SECRETS_DIR" "$REPO_ROOT/ai-knowledge"
chmod 700 "$SECRETS_DIR"

WEBUI_NAME="${WEBUI_NAME:-FDSGPT}"
DEFAULT_MODEL="${DEFAULT_MODEL:-qwen2.5:1.5b}"
OLLAMA_BASE_URL="${OLLAMA_BASE_URL:-http://host.docker.internal:11434}"
WEBUI_PORT="${WEBUI_PORT:-3000}"
FUNCTION_CALLING="${FUNCTION_CALLING:-legacy}"
KB_NAME="ai-knowledge"
CONTAINER_NAME="fdsgpt"
IMAGE_NAME="fdsgpt:latest"

api() {
  # api METHOD PATH [curl-args...] - always sends the admin bearer token
  local method=$1 path=$2; shift 2
  curl -sS -X "$method" "http://localhost:${WEBUI_PORT}${path}" \
    -H "Authorization: Bearer ${API_KEY}" -H "Content-Type: application/json" "$@"
}

echo "==> Building image from branding/Dockerfile"
docker build --provenance=false --sbom=false -t "$IMAGE_NAME" "$REPO_ROOT/branding"

echo "==> Ensuring Ollama has ${DEFAULT_MODEL} and the embedding model"
ollama pull "$DEFAULT_MODEL"
ollama pull nomic-embed-text

echo "==> Pinning a persistent WEBUI_SECRET_KEY (survives container recreation)"
SECRET_KEY_FILE="$SECRETS_DIR/webui_secret_key"
if [[ ! -s "$SECRET_KEY_FILE" ]]; then
  head -c 24 /dev/random | base64 > "$SECRET_KEY_FILE"
fi
SECRET_KEY=$(cat "$SECRET_KEY_FILE")

echo "==> Recreating the container"
docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
docker volume create open-webui >/dev/null
docker run -d \
  --name "$CONTAINER_NAME" \
  --restart unless-stopped \
  --gpus all \
  -p "${WEBUI_PORT}:8080" \
  -v open-webui:/app/backend/data \
  --add-host=host.docker.internal:host-gateway \
  -e OLLAMA_BASE_URL="$OLLAMA_BASE_URL" \
  -e WEBUI_NAME="$WEBUI_NAME" \
  -e WEBUI_SECRET_KEY="$SECRET_KEY" \
  -e USE_CUDA_DOCKER=true \
  -e USE_CUDA_DOCKER_VER=cu128 \
  -e USE_EMBEDDING_MODEL_DOCKER=sentence-transformers/all-MiniLM-L6-v2 \
  -e AUXILIARY_EMBEDDING_MODEL=TaylorAI/bge-micro-v2 \
  -e WHISPER_MODEL=base \
  -e SCARF_NO_ANALYTICS=true \
  -e DO_NOT_TRACK=true \
  -e ANONYMIZED_TELEMETRY=false \
  "$IMAGE_NAME" >/dev/null

echo "==> Waiting for it to come up"
until curl -sf "http://localhost:${WEBUI_PORT}/health" >/dev/null 2>&1; do sleep 1; done
sleep 2

echo "==> Admin account + API key"
API_KEY_FILE="$SECRETS_DIR/api_key"
if [[ ! -s "$API_KEY_FILE" ]]; then
  if [[ -z "${ADMIN_EMAIL:-}" || -z "${ADMIN_PASSWORD:-}" ]]; then
    echo "First run: set ADMIN_EMAIL and ADMIN_PASSWORD env vars and re-run." >&2
    exit 1
  fi

  # Sign up if this is a fresh instance (first user becomes admin); ignore
  # failure if the account already exists from a previous partial run.
  curl -sS -X POST "http://localhost:${WEBUI_PORT}/api/v1/auths/signup" \
    -H "Content-Type: application/json" \
    -d "{\"email\":\"${ADMIN_EMAIL}\",\"password\":\"${ADMIN_PASSWORD}\",\"name\":\"admin\"}" >/dev/null || true

  TOKEN=$(curl -sS "http://localhost:${WEBUI_PORT}/api/v1/auths/signin" \
    -H "Content-Type: application/json" \
    -d "{\"email\":\"${ADMIN_EMAIL}\",\"password\":\"${ADMIN_PASSWORD}\"}" \
    | python3 -c "import sys,json; print(json.load(sys.stdin)['token'])")

  # API keys are off by default; flip it on for this admin so the ingest
  # script and this deploy script can authenticate without a session cookie.
  ADMIN_CFG=$(curl -sS "http://localhost:${WEBUI_PORT}/api/v1/auths/admin/config" \
    -H "Authorization: Bearer ${TOKEN}")
  echo "$ADMIN_CFG" | python3 -c "
import sys, json
cfg = json.load(sys.stdin)
cfg['ENABLE_API_KEYS'] = True
print(json.dumps(cfg))
" > /tmp/fdsgpt_admin_cfg.json
  curl -sS -X POST "http://localhost:${WEBUI_PORT}/api/v1/auths/admin/config" \
    -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
    -d @/tmp/fdsgpt_admin_cfg.json >/dev/null
  rm -f /tmp/fdsgpt_admin_cfg.json

  curl -sS -X POST "http://localhost:${WEBUI_PORT}/api/v1/auths/api_key" \
    -H "Authorization: Bearer ${TOKEN}" \
    | python3 -c "import sys,json; print(json.load(sys.stdin)['api_key'])" > "$API_KEY_FILE"
  chmod 600 "$API_KEY_FILE"
fi
API_KEY=$(cat "$API_KEY_FILE")

echo "==> Knowledge base"
KB_ID=$(api GET "/api/v1/knowledge/" | python3 -c "
import sys, json
items = json.load(sys.stdin)['items']
match = [k for k in items if k['name'] == '$KB_NAME']
print(match[0]['id'] if match else '')
")
if [[ -z "$KB_ID" ]]; then
  KB_ID=$(api POST "/api/v1/knowledge/create" \
    -d "{\"name\":\"${KB_NAME}\",\"description\":\"Auto-ingested docs\"}" \
    | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
fi
echo "    knowledge base id: $KB_ID"

echo "==> RAG-enabled model override on ${DEFAULT_MODEL}"
api POST "/api/v1/models/model/delete" -d "{\"id\":\"${DEFAULT_MODEL}\"}" >/dev/null 2>&1 || true
api POST "/api/v1/models/create" -d "{
  \"id\": \"${DEFAULT_MODEL}\",
  \"base_model_id\": null,
  \"name\": \"${WEBUI_NAME}\",
  \"meta\": {
    \"profile_image_url\": \"/static/favicon.png\",
    \"description\": \"${WEBUI_NAME} — always has your knowledge base attached.\",
    \"knowledge\": [{\"type\": \"collection\", \"id\": \"${KB_ID}\", \"name\": \"${KB_NAME}\"}]
  },
  \"params\": {\"function_calling\": \"${FUNCTION_CALLING}\"},
  \"access_grants\": []
}" >/dev/null

echo "==> Setting it as the default model"
api POST "/api/v1/configs/models" -d "{
  \"DEFAULT_MODELS\": \"${DEFAULT_MODEL}\",
  \"DEFAULT_PINNED_MODELS\": null,
  \"MODEL_ORDER_LIST\": [\"${DEFAULT_MODEL}\"]
}" >/dev/null

echo "==> Installing the docs-folder ingest cron job (every 5 min)"
CRON_LINE="*/5 * * * * FDSGPT_URL=http://localhost:${WEBUI_PORT} FDSGPT_WATCH_DIR=${REPO_ROOT}/ai-knowledge FDSGPT_API_KEY_FILE=${API_KEY_FILE} $(command -v python3) ${REPO_ROOT}/scripts/ai-knowledge-ingest.py >> ${REPO_ROOT}/ingest.log 2>&1"
( crontab -l 2>/dev/null | grep -v "ai-knowledge-ingest.py" ; echo "$CRON_LINE" ) | crontab -

echo ""
echo "Done. FDSGPT is live at http://$(hostname -I | awk '{print $1}'):${WEBUI_PORT}"
echo "Drop files into ${REPO_ROOT}/ai-knowledge/ to make them queryable (picked up within 5 min)."
