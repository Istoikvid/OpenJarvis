#!/usr/bin/env bash
# Installs and starts Jarvis inside a GitHub Codespace. In the Codespace terminal:
#
#   git pull && bash scripts/codespace.sh
#
# The first run installs everything. After that the same command only starts it.
# Statistics, version checks and the online fallback are off.
set -euo pipefail

HOME_DIR="$HOME/.openjarvis"
SRC="$HOME_DIR/src"
READY="$HOME_DIR/.codespace-ready"
LOG="$HOME_DIR/serve.log"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
export NIM_HOST="http://127.0.0.1:9"   # never fall back to NVIDIA's online service

say() { printf '\n== %s\n' "$*"; }
trap 'printf "\nStopped at line %s. Run the same command again, or send Claude a screenshot of this window.\n" "$LINENO"' ERR

# 4B needs a machine with about 16 GB of RAM; the smallest Codespace has 8.
ram_gb="$(awk '/^MemTotal/ {print int($2 / 1000000)}' /proc/meminfo)"
if [ "$ram_gb" -ge 14 ]; then MODEL="qwen3.5:4b"; else MODEL="qwen3.5:2b"; fi
MODEL="${JARVIS_MODEL:-$MODEL}"

start_ollama() {
  ollama list >/dev/null 2>&1 && return 0
  (nohup ollama serve >"$HOME_DIR/ollama.log" 2>&1 &)
  for _ in $(seq 60); do
    ollama list >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo "The AI model program did not start. See $HOME_DIR/ollama.log"
  return 1
}

if [ ! -f "$READY" ]; then
  say "1 of 5  Basic tools"
  sudo apt-get update -q || true   # one broken package list must not stop the install
  sudo apt-get install -y -q curl ca-certificates build-essential pkg-config libssl-dev zstd

  say "2 of 5  OpenJarvis, with statistics refused"
  OPENJARVIS_REPO_URL="$(git -C "$HERE" remote get-url origin)" \
    bash "$HERE/scripts/install/install.sh" --no-analytics --minimal --no-bg-orchestrator

  say "3 of 5  The compiled part (several minutes, lots of text is normal)"
  if ! "$HOME_DIR/.venv/bin/python" -c 'import openjarvis_rust' 2>/dev/null; then
    bash "$HOME_DIR/.scripts/install-rust.sh"
    bash "$HOME_DIR/.scripts/build-extension.sh" || { cat "$HOME_DIR/.state/extension-failed"; false; }
    rm -rf "$SRC/rust/target"        # Codespace storage is limited
  fi
  (cd "$SRC" && uv pip install --python "$HOME_DIR/.venv/bin/python" -e '.[server]')

  say "4 of 5  The chat page"
  # The page needs Node 22.22 or newer; older Codespaces have less, so get a copy from nodejs.org.
  if ! node -e 'const [a,b]=process.versions.node.split(".").map(Number);process.exit(a>22||(a===22&&b>=22)?0:1)' 2>/dev/null; then
    case "$(uname -m)" in x86_64) arch=x64 ;; *) arch=arm64 ;; esac
    base="https://nodejs.org/dist/latest-v22.x"
    tmp="$(mktemp -d)"
    curl -fsSL "$base/SHASUMS256.txt" -o "$tmp/sums"
    file="$(awk '{print $2}' "$tmp/sums" | grep "linux-$arch.tar.gz$")"
    curl -fsSL "$base/$file" -o "$tmp/$file"
    (cd "$tmp" && grep " $file\$" sums | sha256sum -c -)
    mkdir -p "$tmp/node" && tar -xzf "$tmp/$file" -C "$tmp/node" --strip-components=1
    export PATH="$tmp/node/bin:$PATH"
  fi
  (cd "$SRC/frontend" && npx -y npm@11.19.0 ci && npm run build && rm -rf node_modules)

  say "5 of 5  Settings"
  cat > "$HOME_DIR/config.toml" <<TOML
[engine]
default = "ollama"             # the model runs inside this Codespace

[intelligence]
default_model = "$MODEL"

[agent]
default_agent = "simple"       # chat only, no tools

[memory]
enabled = false

[tools.mcp]
enabled = false

[skills]
auto_sync = false

[server]
host = "127.0.0.1"             # reached only through the private Codespace port
port = 8000

[analytics]
enabled = false
choice_recorded = true

[updates]
auto_update = false
TOML
  chmod 600 "$HOME_DIR/config.toml"
  grep -q 'NIM_HOST' "$HOME/.bashrc" || echo "export NIM_HOST=$NIM_HOST  # Jarvis: no online fallback" >> "$HOME/.bashrc"
  touch "$READY"
fi

say "Waking up the model"
start_ollama
MODEL="$(sed -n 's/^default_model *= *"\(.*\)"/\1/p' "$HOME_DIR/config.toml")"
ollama show "$MODEL" >/dev/null 2>&1 || ollama pull "$MODEL"

if curl -fs -o /dev/null http://127.0.0.1:8000/health; then
  echo "Jarvis is already awake in another terminal."
  exit 0
fi

cat <<TXT

Jarvis is starting with $MODEL.
Chat page: open the PORTS tab, port 8000, and tap the globe. Leave its visibility on Private.
Stop Jarvis: press Ctrl+C here.

TXT
# The open chat page asks for its status every few seconds. Printing that here would
# count as activity, so the Codespace would never go to sleep and would use up the
# free hours. Only messages are printed; everything else goes to the log.
PYTHONUNBUFFERED=1 jarvis serve 2>&1 | tee "$LOG" | grep --line-buffered -E 'POST /v1/chat|Uvicorn running|ERROR|Traceback'
