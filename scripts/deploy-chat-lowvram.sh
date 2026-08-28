#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Deploy the Ollama + Open WebUI chat stack on a low-VRAM machine
# (tuned for something like a Quadro P400 / 2GB VRAM).
#
# Differences from the main server's setup:
#   - Open WebUI runs WITHOUT the :cuda image. Its embedding model is tiny;
#     on a 2GB card that VRAM is much better spent on the LLM itself.
#   - Recommended models are small (~1-2B params) so they fit in VRAM with
#     room to spare. Ollama will offload to CPU automatically if you pull
#     something bigger, it'll just be slower.
#
# Usage: copy this file to the target machine, then:
#   sudo bash deploy-chat-lowvram.sh
# ---------------------------------------------------------------------------
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run this with sudo." >&2
  exit 1
fi

TARGET_USER="${SUDO_USER:-$(logname)}"

echo "==> Checking for NVIDIA driver..."
if ! command -v nvidia-smi &>/dev/null; then
  echo "nvidia-smi not found. Install the NVIDIA driver first, then re-run this script." >&2
  exit 1
fi
nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader

echo "==> Installing Docker (if missing)..."
if ! command -v docker &>/dev/null; then
  curl -fsSL https://get.docker.com | sh
  usermod -aG docker "$TARGET_USER"
fi

echo "==> Installing Ollama (native, auto-detects GPU)..."
curl -fsSL https://ollama.com/install.sh | sh

echo "==> Configuring Ollama to listen on LAN..."
mkdir -p /etc/systemd/system/ollama.service.d
cat > /etc/systemd/system/ollama.service.d/override.conf <<'EOF'
[Service]
Environment="OLLAMA_HOST=0.0.0.0"
Environment="OLLAMA_ORIGINS=*"
EOF
systemctl daemon-reload
systemctl enable --now ollama
systemctl restart ollama

echo "==> Pulling small models that fit in low VRAM..."
sleep 3  # let ollama finish starting
sudo -u "$TARGET_USER" ollama pull qwen2.5:1.5b
sudo -u "$TARGET_USER" ollama pull llama3.2:1b
sudo -u "$TARGET_USER" ollama pull nomic-embed-text   # for RAG later, if wanted

echo "==> Starting Open WebUI (CPU image — saves VRAM for the LLM)..."
docker volume create open-webui >/dev/null 2>&1 || true
docker rm -f open-webui >/dev/null 2>&1 || true
docker run -d \
  --name open-webui \
  --restart unless-stopped \
  -p 3000:8080 \
  -v open-webui:/app/backend/data \
  -e OLLAMA_BASE_URL=http://host.docker.internal:11434 \
  --add-host=host.docker.internal:host-gateway \
  ghcr.io/open-webui/open-webui:main

echo ""
echo "Done. Open WebUI: http://$(hostname -I | awk '{print $1}'):3000"
echo "Models pulled: qwen2.5:1.5b, llama3.2:1b, nomic-embed-text"
echo ""
echo "If a model is still too slow/tight on 2GB VRAM, try even smaller:"
echo "  ollama pull qwen2.5:0.5b"
