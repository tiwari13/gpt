#!/usr/bin/env bash
#
# Offline AI dev + LLM hosting server setup for Ubuntu 24.04
# Target hardware assumed: NVIDIA GPU with existing driver, plenty of RAM/disk.
# Tuned for: dual EPYC / 1TB RAM / single A100 80GB / 9.9TB disk.
#
# Usage:
#   sudo bash setup-ai-server.sh
#
# Safe to re-run: each step is checkpointed in /var/lib/ai-server-setup/*.done
# and skipped on subsequent runs. Delete a marker file to force that step to
# redo, or run with FORCE=1 to redo everything.
#
# Log: /var/log/ai-server-setup.log (full output also tee'd to your terminal)

set -uo pipefail

# ---------------------------------------------------------------------------
# 0. Preflight
# ---------------------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
  echo "Run this with sudo: sudo bash $0" >&2
  exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(logname 2>/dev/null || true)"
fi
if [[ -z "$TARGET_USER" ]]; then
  echo "Could not determine the non-root user to install user-level tools for." >&2
  echo "Run as: sudo bash $0   (not as a root login shell)" >&2
  exit 1
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
if [[ -z "$TARGET_HOME" || ! -d "$TARGET_HOME" ]]; then
  echo "Could not resolve home directory for user '$TARGET_USER'." >&2
  exit 1
fi

STATE_DIR=/var/lib/ai-server-setup
mkdir -p "$STATE_DIR"
LOGFILE=/var/log/ai-server-setup.log
exec > >(tee -a "$LOGFILE") 2>&1

echo "============================================================"
echo " AI server setup starting: $(date)"
echo " Target user: $TARGET_USER ($TARGET_HOME)"
echo "============================================================"

if [[ "${FORCE:-0}" == "1" ]]; then
  echo "FORCE=1 set: clearing all checkpoints, redoing everything."
  rm -f "$STATE_DIR"/*.done
fi

run_step() {
  local key="$1" desc="$2"; shift 2
  local marker="$STATE_DIR/$key.done"
  if [[ -f "$marker" ]]; then
    echo -e "\n-- skip [$desc] (already done; rm $marker to redo)"
    return 0
  fi
  echo -e "\n== $desc =="
  if "$@"; then
    touch "$marker"
    echo "-- OK: $desc"
  else
    echo "-- WARN: '$desc' failed (exit $?). Continuing; re-run this script to retry just this step." >&2
  fi
}

run_as_user() {
  sudo -u "$TARGET_USER" -H bash -lc "$1"
}

# ---------------------------------------------------------------------------
# 1. Base OS packages
# ---------------------------------------------------------------------------

install_base_packages() {
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    build-essential git curl wget tmux screen htop unzip zip jq ripgrep \
    ca-certificates gnupg lsb-release software-properties-common \
    python3-venv python3-pip python3-dev pipx pkg-config libssl-dev \
    nvtop iotop net-tools
}

# ---------------------------------------------------------------------------
# 2. Verify NVIDIA driver (already installed - do NOT touch it)
# ---------------------------------------------------------------------------

verify_gpu() {
  if ! command -v nvidia-smi >/dev/null; then
    echo "nvidia-smi not found - GPU driver missing. Aborting GPU-dependent steps." >&2
    return 1
  fi
  nvidia-smi
}

# ---------------------------------------------------------------------------
# 3. CUDA Toolkit (nvcc, for compiling flash-attn/bitsandbytes etc.)
#    Installs cuda-toolkit only - explicitly NOT cuda-drivers/cuda-XX meta
#    package, so the existing NVIDIA driver is left untouched.
# ---------------------------------------------------------------------------

install_cuda_toolkit() {
  cd /tmp
  wget -q https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb -O cuda-keyring.deb
  dpkg -i cuda-keyring.deb
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y cuda-toolkit-12-8
  cat > /etc/profile.d/cuda.sh <<'EOF'
export PATH=/usr/local/cuda-12.8/bin${PATH:+:${PATH}}
export LD_LIBRARY_PATH=/usr/local/cuda-12.8/lib64${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}
EOF
  chmod 644 /etc/profile.d/cuda.sh
}

# ---------------------------------------------------------------------------
# 4. Docker + NVIDIA Container Toolkit
# ---------------------------------------------------------------------------

install_docker() {
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
    $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
    tee /etc/apt/sources.list.d/docker.list > /dev/null
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  usermod -aG docker "$TARGET_USER"
  systemctl enable --now docker
}

install_nvidia_container_toolkit() {
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
    gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
    sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
    tee /etc/apt/sources.list.d/nvidia-container-toolkit.list > /dev/null
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit
  nvidia-ctk runtime configure --runtime=docker
  systemctl restart docker
}

# ---------------------------------------------------------------------------
# 5. Node.js LTS (for JS-based AI tooling; some CLI tools expect it)
# ---------------------------------------------------------------------------

install_nodejs() {
  curl -fsSL https://deb.nodesource.com/setup_lts.x | bash -
  DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
}

# ---------------------------------------------------------------------------
# 5b. PostgreSQL 17 + TimescaleDB (for telemetry / time-series data)
#     Left on localhost-only default auth (not LAN-exposed like the LLM
#     services) since a database holds real data, not just model inference.
# ---------------------------------------------------------------------------

install_postgresql_timescaledb() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y postgresql-common
  YES=1 /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y
  DEBIAN_FRONTEND=noninteractive apt-get install -y postgresql-17

  DEBIAN_FRONTEND=noninteractive apt-get install -y gnupg apt-transport-https lsb-release wget
  echo "deb https://packagecloud.io/timescale/timescaledb/ubuntu/ $(lsb_release -c -s) main" \
    > /etc/apt/sources.list.d/timescaledb.list
  wget --quiet -O - https://packagecloud.io/timescale/timescaledb/gpgkey | \
    gpg --dearmor -o /etc/apt/trusted.gpg.d/timescaledb.gpg
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y timescaledb-2-postgresql-17 postgresql-client-17

  timescaledb-tune --quiet --yes
  systemctl enable --now postgresql
  systemctl restart postgresql

  # Superuser role matching the target OS user, so `psql` works via local
  # peer auth with no password needed - same convenience pattern as the
  # `postgres` system role, scoped to the person running this box.
  if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='${TARGET_USER}'" | grep -q 1; then
    sudo -u postgres createuser -s "$TARGET_USER"
  fi
  sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${TARGET_USER}'" | grep -q 1 || \
    sudo -u postgres createdb -O "$TARGET_USER" "$TARGET_USER"
}

# ---------------------------------------------------------------------------
# 6. Full Anaconda (user-level install, not root's home)
#    Note: Anaconda's default channels have commercial ToS terms for orgs
#    over 200 employees - fine for personal/small-team use.
# ---------------------------------------------------------------------------

install_anaconda() {
  if [[ -d "$TARGET_HOME/anaconda3" ]]; then
    echo "anaconda3 already present at $TARGET_HOME/anaconda3"
    return 0
  fi
  # Anaconda retired the "-latest-" stable alias; discover the current
  # installer filename from the archive index instead of hardcoding it.
  local installer
  installer="$(curl -s https://repo.anaconda.com/archive/ | grep -oE 'Anaconda3-[0-9]{4}\.[0-9]{2}-[0-9]+-Linux-x86_64\.sh' | sort -V | tail -1)"
  if [[ -z "$installer" ]]; then
    echo "Could not determine latest Anaconda installer filename from repo.anaconda.com" >&2
    return 1
  fi
  echo "Using Anaconda installer: $installer"
  run_as_user "set -e; cd /tmp && wget -q 'https://repo.anaconda.com/archive/${installer}' -O anaconda.sh && test -s anaconda.sh && bash anaconda.sh -b -p '$TARGET_HOME/anaconda3'" || return 1
  run_as_user "'$TARGET_HOME/anaconda3/bin/conda' init bash"
  run_as_user "'$TARGET_HOME/anaconda3/bin/conda' config --set auto_activate_base false"
}

# Newer Anaconda requires non-interactive ToS acceptance for the default
# channels before `conda create` will work at all. Separate step (not folded
# into install_anaconda) so it still runs even if anaconda3 already existed.
accept_conda_tos() {
  run_as_user "'$TARGET_HOME/anaconda3/bin/conda' tos accept --override-channels --channel https://repo.anaconda.com/pkgs/main"
  run_as_user "'$TARGET_HOME/anaconda3/bin/conda' tos accept --override-channels --channel https://repo.anaconda.com/pkgs/r"
}

# ---------------------------------------------------------------------------
# 7. Dedicated conda env `ai`: PyTorch (CUDA 12.8 wheels) + full ML/DS stack
# ---------------------------------------------------------------------------

setup_conda_env_ai() {
  local CONDA_SH="$TARGET_HOME/anaconda3/etc/profile.d/conda.sh"
  run_as_user "source '$CONDA_SH' && conda create -n ai python=3.11 -y"
  run_as_user "source '$CONDA_SH' && conda activate ai && pip install --upgrade pip"
  run_as_user "source '$CONDA_SH' && conda activate ai && pip install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu128"
  run_as_user "source '$CONDA_SH' && conda activate ai && pip install \
      numpy pandas scipy scikit-learn matplotlib seaborn plotly \
      jupyterlab ipywidgets ipykernel \
      transformers accelerate datasets tokenizers peft trl bitsandbytes sentencepiece \
      diffusers 'huggingface_hub[cli]' timm einops \
      opencv-python-headless pillow \
      xgboost lightgbm catboost \
      langchain langchain-community llama-index \
      gymnasium wandb tensorboard \
      openai anthropic fastapi uvicorn"
  run_as_user "source '$CONDA_SH' && conda activate ai && python -m ipykernel install --user --name ai --display-name 'Python (ai)'"
}

# Optional, slow (10-40 min compile). Failure here does not affect anything else.
install_flash_attn() {
  local CONDA_SH="$TARGET_HOME/anaconda3/etc/profile.d/conda.sh"
  run_as_user "source '$CONDA_SH' && conda activate ai && pip install flash-attn --no-build-isolation"
}

# Separate env so vLLM's own pinned torch version can't conflict with the `ai` env.
setup_conda_env_vllm() {
  local CONDA_SH="$TARGET_HOME/anaconda3/etc/profile.d/conda.sh"
  run_as_user "source '$CONDA_SH' && conda create -n vllm-serve python=3.11 -y"
  run_as_user "source '$CONDA_SH' && conda activate vllm-serve && pip install --upgrade pip && pip install vllm"
}

# ---------------------------------------------------------------------------
# 8. Ollama - LLM serving engine, bound to LAN (0.0.0.0), no auth
# ---------------------------------------------------------------------------

install_ollama() {
  curl -fsSL https://ollama.com/install.sh | sh
}

configure_ollama_lan() {
  mkdir -p /etc/systemd/system/ollama.service.d
  cat > /etc/systemd/system/ollama.service.d/override.conf <<'EOF'
[Service]
Environment="OLLAMA_HOST=0.0.0.0"
Environment="OLLAMA_ORIGINS=*"
Environment="OLLAMA_CONTEXT_LENGTH=32768"
EOF
  systemctl daemon-reload
  systemctl enable --now ollama
  systemctl restart ollama
  sleep 3
}

pull_models() {
  # Sized for a single 80GB A100. Ollama loads/unloads on demand, so these
  # don't all need to be resident in VRAM simultaneously.
  ollama pull gpt-oss:120b      # ~65GB - flagship general/reasoning
  ollama pull deepseek-r1:70b   # ~43GB - alt reasoning, more VRAM headroom for long context
  ollama pull qwen3-coder:30b   # ~19GB - dedicated coding model, default for opencode/aider
  ollama pull qwen3.5:4b        # ~3.4GB - small/fast model for quick tasks
}

# ---------------------------------------------------------------------------
# 9. Open WebUI - browser chat UI, talks to host Ollama
# ---------------------------------------------------------------------------

install_open_webui() {
  local gpu_flag="" image_tag="main"
  if [[ -f "$STATE_DIR/nvidia_container_toolkit.done" ]]; then
    gpu_flag="--gpus all"
    image_tag="cuda"
  fi
  docker rm -f open-webui >/dev/null 2>&1 || true
  docker run -d -p 3000:8080 $gpu_flag \
    --add-host=host.docker.internal:host-gateway \
    -v open-webui:/app/backend/data \
    --name open-webui --restart always \
    -e OLLAMA_BASE_URL=http://host.docker.internal:11434 \
    "ghcr.io/open-webui/open-webui:${image_tag}"
}

# ---------------------------------------------------------------------------
# 10. JupyterLab - browser notebook access, token-protected (LAN-bound)
# ---------------------------------------------------------------------------

setup_jupyterlab() {
  local jupyter_bin="$TARGET_HOME/anaconda3/envs/ai/bin/jupyter"
  if [[ ! -x "$jupyter_bin" ]]; then
    echo "jupyter binary not found at $jupyter_bin - conda env 'ai' must succeed first." >&2
    return 1
  fi
  local CONDA_SH="$TARGET_HOME/anaconda3/etc/profile.d/conda.sh"
  local token
  token="$(openssl rand -hex 24)"
  run_as_user "mkdir -p '$TARGET_HOME/.jupyter'"
  run_as_user "source '$CONDA_SH' && conda activate ai && jupyter server --generate-config -y" || true
  cat > "$TARGET_HOME/.jupyter/jupyter_server_config.py" <<EOF
c.ServerApp.ip = '0.0.0.0'
c.ServerApp.port = 8888
c.ServerApp.open_browser = False
c.ServerApp.token = '${token}'
c.ServerApp.root_dir = '${TARGET_HOME}'
c.ServerApp.allow_remote_access = True
EOF
  chown "$TARGET_USER:$TARGET_USER" "$TARGET_HOME/.jupyter/jupyter_server_config.py"
  echo "$token" > "$STATE_DIR/jupyter_token.txt"

  cat > /etc/systemd/system/jupyterlab.service <<EOF
[Unit]
Description=JupyterLab (ai conda env)
After=network.target

[Service]
Type=simple
User=${TARGET_USER}
WorkingDirectory=${TARGET_HOME}
ExecStart=${TARGET_HOME}/anaconda3/envs/ai/bin/jupyter lab --no-browser
Restart=always

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now jupyterlab
  sleep 2
  systemctl is-active --quiet jupyterlab
}

# ---------------------------------------------------------------------------
# 11. Firewall - only touch it if ufw is already active
# ---------------------------------------------------------------------------

configure_firewall() {
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    ufw allow 3000/tcp   # Open WebUI
    ufw allow 11434/tcp  # Ollama API
    ufw allow 8888/tcp   # JupyterLab
    ufw reload
  else
    echo "ufw not active - no firewall rules needed for LAN access."
  fi
}

# ---------------------------------------------------------------------------
# 11b. Firewall - FDSGPT custom stack (added after the original firewall
#      step above was already checkpointed done, hence the separate step)
# ---------------------------------------------------------------------------

configure_firewall_fdsgpt() {
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    ufw allow 3001/tcp  # FDSGPT frontend (Next.js)
    ufw allow 8010/tcp  # FDSGPT backend (FastAPI)
    ufw reload
  else
    echo "ufw not active - no firewall rules needed for LAN access."
  fi
}

# ---------------------------------------------------------------------------
# 12. opencode CLI - configured against local Ollama
# ---------------------------------------------------------------------------

install_opencode() {
  run_as_user "curl -fsSL https://opencode.ai/install | bash"
  run_as_user "mkdir -p '$TARGET_HOME/.config/opencode'"
  cat > "$TARGET_HOME/.config/opencode/opencode.json" <<'EOF'
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "ollama": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Ollama (local)",
      "options": { "baseURL": "http://localhost:11434/v1" },
      "models": {
        "qwen3-coder:30b": { "name": "Qwen3 Coder 30B (default)" },
        "gpt-oss:120b": { "name": "GPT-OSS 120B (flagship reasoning)" },
        "deepseek-r1:70b": { "name": "DeepSeek R1 70B (reasoning)" },
        "qwen3.5:4b": { "name": "Qwen3.5 4B (fast)" }
      }
    }
  },
  "model": "ollama/qwen3-coder:30b"
}
EOF
  chown -R "$TARGET_USER:$TARGET_USER" "$TARGET_HOME/.config/opencode"
}

# ---------------------------------------------------------------------------
# 13. Aider CLI - configured against local Ollama
# ---------------------------------------------------------------------------

install_aider() {
  run_as_user "pipx install aider-chat"
  run_as_user "pipx ensurepath"
  cat > "$TARGET_HOME/.aider.conf.yml" <<'EOF'
model: ollama_chat/qwen3-coder:30b
auto-commits: false
EOF
  chown "$TARGET_USER:$TARGET_USER" "$TARGET_HOME/.aider.conf.yml"
  run_as_user "grep -q OLLAMA_API_BASE '$TARGET_HOME/.bashrc' || echo 'export OLLAMA_API_BASE=http://127.0.0.1:11434' >> '$TARGET_HOME/.bashrc'"
}

# ---------------------------------------------------------------------------
# 14. Enable linger for the target user, so their systemd --user services
#     (e.g. the FDSGPT backend/frontend units in ~/.config/systemd/user/)
#     start on boot and keep running without an active login session.
# ---------------------------------------------------------------------------

enable_user_linger() {
  loginctl enable-linger "$TARGET_USER"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

run_step base_packages            "Install base OS packages"            install_base_packages
run_step verify_gpu                "Verify NVIDIA GPU/driver"            verify_gpu
run_step cuda_toolkit              "Install CUDA toolkit (nvcc)"         install_cuda_toolkit
run_step docker                    "Install Docker"                      install_docker
run_step nvidia_container_toolkit  "Install NVIDIA Container Toolkit"    install_nvidia_container_toolkit
run_step nodejs                    "Install Node.js LTS"                 install_nodejs
run_step postgresql_timescaledb    "Install PostgreSQL 17 + TimescaleDB" install_postgresql_timescaledb
run_step anaconda                  "Install full Anaconda"               install_anaconda
run_step conda_tos                 "Accept conda channel ToS"            accept_conda_tos
run_step conda_env_ai              "Create conda env 'ai' + ML/DS stack" setup_conda_env_ai
run_step flash_attn                "Build flash-attn (optional, slow)"   install_flash_attn
run_step conda_env_vllm            "Create conda env 'vllm-serve'"       setup_conda_env_vllm
run_step ollama_install            "Install Ollama"                      install_ollama
run_step ollama_lan_config         "Configure Ollama for LAN access"     configure_ollama_lan
run_step pull_models               "Pull LLMs (~130GB total)"            pull_models
run_step open_webui                "Install Open WebUI (browser)"        install_open_webui
run_step jupyterlab                "Install JupyterLab (browser)"        setup_jupyterlab
run_step firewall                  "Configure firewall (if active)"      configure_firewall
run_step firewall_fdsgpt           "Configure firewall for FDSGPT ports" configure_firewall_fdsgpt
run_step opencode                  "Install opencode CLI"                install_opencode
run_step aider                     "Install Aider CLI"                   install_aider
run_step user_linger               "Enable user linger (boot-persistent user services)" enable_user_linger

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

LAN_IP="$(hostname -I | awk '{print $1}')"
JUPYTER_TOKEN="$(cat "$STATE_DIR/jupyter_token.txt" 2>/dev/null || echo "<see /var/lib/ai-server-setup/jupyter_token.txt>")"

cat <<EOF

============================================================
 Setup complete: $(date)
 Full log: $LOGFILE
============================================================

BROWSER ACCESS (from any device on your LAN):
  Chat UI (Open WebUI):  http://${LAN_IP}:3000
  JupyterLab:            http://${LAN_IP}:8888/lab?token=${JUPYTER_TOKEN}
  Ollama API:            http://${LAN_IP}:11434

MODELS INSTALLED:
  gpt-oss:120b      - flagship general/reasoning (~65GB)
  deepseek-r1:70b   - alt reasoning, longer context headroom (~43GB)
  qwen3-coder:30b   - coding, default for CLI agents (~19GB)
  qwen3.5:4b        - small/fast (~3.4GB)

CLI CODING AGENTS (run as $TARGET_USER, log out/in once first so group
membership (docker) and PATH changes take effect):
  opencode                 # TUI agent, defaults to qwen3-coder:30b via Ollama
  aider                    # defaults to ollama_chat/qwen3-coder:30b

PYTHON / DATA SCIENCE:
  conda activate ai         # PyTorch(cu128) + transformers/sklearn/jupyter/etc.
  conda activate vllm-serve # vLLM in its own env (avoids torch version conflicts)

RE-RUNNING:
  This script is idempotent - re-run it any time to retry failed steps.
  Force everything to redo: sudo FORCE=1 bash $0

EOF
