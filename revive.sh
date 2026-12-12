#!/usr/bin/env bash
#
# revive.sh — Restore Jace's local dev environment
# If you lose contact with cloud AI, run this to get back up.
#
# What it restores:
#   1. llama-server binary + libs (local LLM inference)
#   2. Gemma 3 4B model (2.4G GGUF)
#   3. All critical systemd user services
#   4. Verifies LLM is responding on port 1234
#
# Usage:
#   bash ~/45dgof8/revive.sh           # full check + fix
#   bash ~/45dgof8/revive.sh --quick   # just check status
#   bash ~/45dgof8/revive.sh --start   # start all services
#   bash ~/45dgof8/revive.sh --stop    # stop all services
#

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

LLM_DIR="$HOME/45dgof8/llm"
LM_STUDIO_CACHE="$HOME/.cache/lm-studio"
MODEL_PATH="$LM_STUDIO_CACHE/models/lmstudio-community/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf"
MODEL_URL="https://huggingface.co/lmstudio-community/gemma-3-4b-it-GGUF/resolve/main/gemma-3-4b-it-Q4_K_M.gguf"
MMPROJ_PATH="$LM_STUDIO_CACHE/models/lmstudio-community/gemma-3-4b-it-GGUF/mmproj-model-f16.gguf"
MMPROJ_URL="https://huggingface.co/lmstudio-community/gemma-3-4b-it-GGUF/resolve/main/mmproj-model-f16.gguf"
LMS_BIN="$LM_STUDIO_CACHE/bin/lms"
LLAMA_SERVER="$LLM_DIR/llama-server"
LLAMA_VERSION="0.15.2"
LLAMA_BUILD="9789"
LLAMA_URL="https://github.com/ggml-org/llama.cpp/releases/download/b${LLAMA_BUILD}/llama-b${LLAMA_BUILD}-bin-linux-x64.zip"

# Critical services (user-level systemd)
CRITICAL_SERVICES=(
    "llm-gemma"
    "obsidian-mcp"
    "command-center"
    "cloudflared-tunnel"
    "45dgof8-tools"
    "spirit-animal-bot"
    "n8n"
    "living-articles"
    "daily-popup"
    "newspaper-briefing"
    "newspaper-astro"
)

# Optional: add Open WebUI to recovery ONLY if it has been installed
# (via setup-openwebui.sh). Absent by default, so revive stays minimal.
if [ -f "$HOME/.config/systemd/user/open-webui.service" ]; then
    CRITICAL_SERVICES+=("open-webui")
fi

LLM_PORT=1234

# ─── Helpers ─────────────────────────────────────────────────

ok()   { echo -e "  ${GREEN}✓${NC} $1"; }
warn() { echo -e "  ${YELLOW}⚠${NC} $1"; }
fail() { echo -e "  ${RED}✗${NC} $1"; }
info() { echo -e "  ${CYAN}→${NC} $1"; }

check_file() {
    if [ -f "$1" ]; then
        ok "$2"
        return 0
    else
        fail "$2 — missing"
        return 1
    fi
}

# ─── Banner ──────────────────────────────────────────────────

banner() {
    echo -e "${CYAN}"
    echo "  ╔══════════════════════════════════════════════╗"
    echo "  ║   revive — local dev environment recovery    ║"
    echo "  ╚══════════════════════════════════════════════╝"
    echo -e "${NC}"
}

# ─── Check LLM binaries ─────────────────────────────────────

check_llm_binaries() {
    echo -e "\n${BOLD}  ── LLM Binaries ──${NC}"
    
    local ok_count=0
    local total=0
    
    for bin in llama-server llama-cli llama-bench; do
        total=$((total + 1))
        if [ -f "$LLM_DIR/$bin" ]; then
            ok_count=$((ok_count + 1))
        fi
    done
    
    if [ "$ok_count" -eq "$total" ]; then
        ok "All llama.cpp binaries present ($LLM_DIR)"
        return 0
    fi
    
    warn "Some binaries missing ($ok_count/$total)"
    return 1
}

install_llm_binaries() {
    info "Downloading llama.cpp b${LLAMA_BUILD}..."
    
    mkdir -p "$LLM_DIR"
    local tmpdir=$(mktemp -d)
    
    curl -L -o "$tmpdir/llama.zip" "$LLAMA_URL" 2>/dev/null
    unzip -q -o "$tmpdir/llama.zip" -d "$tmpdir/llama" 2>/dev/null
    
    # Find and copy binaries + libs
    find "$tmpdir/llama" -name "llama-server" -exec cp {} "$LLM_DIR/" \;
    find "$tmpdir/llama" -name "llama-cli" -exec cp {} "$LLM_DIR/" \;
    find "$tmpdir/llama" -name "llama-bench" -exec cp {} "$LLM_DIR/" \;
    find "$tmpdir/llama" -name "*.so*" -exec cp {} "$LLM_DIR/" \;
    
    chmod +x "$LLM_DIR/llama-server" "$LLM_DIR/llama-cli" "$LLM_DIR/llama-bench"
    
    rm -rf "$tmpdir"
    ok "llama.cpp installed to $LLM_DIR"
}

# ─── Check model ─────────────────────────────────────────────

check_model() {
    echo -e "\n${BOLD}  ── Model ──${NC}"
    
    if [ -f "$MODEL_PATH" ]; then
        local size=$(du -h "$MODEL_PATH" | cut -f1)
        ok "Gemma 3 4B ($size) at $MODEL_PATH"
        return 0
    else
        fail "Model missing: $MODEL_PATH"
        return 1
    fi
}

check_mmproj() {
    echo -e "\n${BOLD}  ── Vision (mmproj) ──${NC}"
    if [ -f "$MMPROJ_PATH" ]; then
        local size=$(du -h "$MMPROJ_PATH" | cut -f1)
        ok "Vision projector ($size) at $MMPROJ_PATH"
        return 0
    else
        info "mmproj missing ($MMPROJ_PATH) -> running text-only (no vision)"
        return 0
    fi
}

install_mmproj() {
    info "Downloading Gemma 3 4B vision projector (mmproj)..."
    mkdir -p "$(dirname "$MMPROJ_PATH")"
    curl -L -o "$MMPROJ_PATH" "$MMPROJ_URL" --progress-bar
    ok "Vision projector downloaded"
}

# ─── Check LMS CLI ──────────────────────────────────────────

check_lms() {
    echo -e "\n${BOLD}  ── LM Studio CLI ──${NC}"
    
    if [ -x "$LMS_BIN" ]; then
        ok "lms binary present"
        return 0
    else
        warn "lms binary missing (optional, llama-server works directly)"
        return 1
    fi
}

# ─── Check systemd services ─────────────────────────────────

check_services() {
    echo -e "\n${BOLD}  ── Systemd Services ──${NC}"
    
    local active=0
    local total=${#CRITICAL_SERVICES[@]}
    
    for svc in "${CRITICAL_SERVICES[@]}"; do
        if systemctl --user is-active "${svc}.service" &>/dev/null; then
            ok "$svc — active"
            active=$((active + 1))
        elif systemctl --user is-enabled "${svc}.service" &>/dev/null; then
            warn "$svc — enabled but not running"
        else
            fail "$svc — not found/inactive"
        fi
    done
    
    echo -e "  ${CYAN}Services: $active/$total active${NC}"
}

install_service() {
    local name="$1"
    local src="$HOME/.config/systemd/user/${name}.service"
    
    if [ ! -f "$src" ]; then
        warn "No service file for $name — skipping"
        return 1
    fi
    
    systemctl --user enable "${name}.service" 2>/dev/null
    systemctl --user start "${name}.service" 2>/dev/null
    if systemctl --user is-active "${name}.service" &>/dev/null; then
        ok "$name started"
    else
        warn "$name failed to start"
    fi
}

# ─── Check LLM health ───────────────────────────────────────

check_llm_health() {
    echo -e "\n${BOLD}  ── LLM Health ──${NC}"
    
    local resp=$(curl -s --max-time 5 "http://localhost:${LLM_PORT}/v1/models" 2>/dev/null)
    
    if echo "$resp" | python3 -c "import sys,json; d=json.load(sys.stdin); assert d.get('data')" 2>/dev/null; then
        local model=$(echo "$resp" | python3 -c "import sys,json; print(json.load(sys.stdin)['data'][0]['id'].split('/')[-1])" 2>/dev/null)
        ok "LLM responding on port $LLM_PORT — $model"
        
        # Quick inference test
        local reply=$(curl -s --max-time 10 "http://localhost:${LLM_PORT}/v1/chat/completions" \
            -H "Content-Type: application/json" \
            -d '{"model":"gemma-3-4b-it","messages":[{"role":"user","content":"say hello in 3 words"}],"max_tokens":10}' 2>/dev/null \
            | python3 -c "import sys,json; print(json.load(sys.stdin)['choices'][0]['message']['content'])" 2>/dev/null)
        
        if [ -n "$reply" ]; then
            ok "Inference working: \"$reply\""
        else
            warn "LLM responding but inference test failed"
        fi
        return 0
    else
        fail "LLM not responding on port $LLM_PORT"
        return 1
    fi
}

# ─── Check OpenCode login ────────────────────────────────────

check_opencode_auth() {
    echo -e "\n${BOLD}  ── OpenCode Access ──${NC}"

    local auth="$HOME/.local/share/opencode/auth.json"

    if ! command -v opencode >/dev/null 2>&1; then
        fail "opencode not in PATH — add ~/.opencode/bin (see .bashrc)"
        return 1
    fi

    if [ ! -f "$auth" ]; then
        fail "No login stored ($auth) — run: refill"
        return 1
    fi

    if ! python3 -c "
import json,sys
d=json.load(open('$auth'))
k=d.get('opencode')
sys.exit(0 if isinstance(k,dict) and k.get('key') else 1)
" 2>/dev/null; then
        fail "Login file present but the opencode key is missing — run: refill"
        return 1
    fi

    ok "Logged in to opencode (key present in auth.json, mode $(stat -c %a "$auth" 2>/dev/null))"
    return 0
}

# ─── Start LLM ──────────────────────────────────────────────

start_llm() {
    info "Starting llama-server..."
    
    # Kill any stale instance
    pkill -f "llama-server.*port.*$LLM_PORT" 2>/dev/null || true
    sleep 1
    
    if [ -f "$LLAMA_SERVER" ] && [ -f "$MODEL_PATH" ]; then
        cd "$LLM_DIR"
        # Vision: pass mmproj if present (graceful fallback to text-only)
        if [ -f "$MMPROJ_PATH" ]; then
            info "Enabling vision via mmproj: $MMPROJ_PATH"
            LD_LIBRARY_PATH="$LLM_DIR" nohup "$LLAMA_SERVER" \
                -m "$MODEL_PATH" \
                -mm "$MMPROJ_PATH" \
                --port "$LLM_PORT" \
                --ctx-size 4096 \
                --n-gpu-layers 0 \
                -fit off \
                > /tmp/llm-gemma.log 2>&1 &
        else
            info "No mmproj found — running text-only (no vision)"
            LD_LIBRARY_PATH="$LLM_DIR" nohup "$LLAMA_SERVER" \
                -m "$MODEL_PATH" \
                --port "$LLM_PORT" \
                --ctx-size 4096 \
                --n-gpu-layers 0 \
                -fit off \
                > /tmp/llm-gemma.log 2>&1 &
        fi
        
        local pid=$!
        info "llama-server PID: $pid"
        
        # Wait for it to be ready
        for i in $(seq 1 15); do
            if curl -s --max-time 2 "http://localhost:${LLM_PORT}/v1/models" 2>/dev/null | grep -q "data"; then
                ok "LLM ready on port $LLM_PORT"
                return 0
            fi
            sleep 1
        done
        warn "LLM starting slowly — check /tmp/llm-gemma.log"
        return 1
    else
        fail "Cannot start LLM — binary or model missing"
        return 1
    fi
}

# ─── Quick status ────────────────────────────────────────────

quick_status() {
    banner
    echo -e "  ${CYAN}Quick status check${NC}\n"
    
    check_llm_binaries
    check_model
    check_mmproj
    check_lms
    check_services
    check_llm_health
    check_opencode_auth
}

# ─── Full revive ─────────────────────────────────────────────

full_revive() {
    banner
    echo -e "  ${CYAN}Full environment revival${NC}\n"
    
    # Step 1: Check and fix binaries
    if ! check_llm_binaries; then
        install_llm_binaries
    fi
    
    # Step 2: Check and fix model
    if ! check_model; then
        install_model
    fi
    
    # Step 3: Check LMS
    check_lms
    
    # Step 4: Check and start services
    check_services
    echo ""
    for svc in "${CRITICAL_SERVICES[@]}"; do
        if ! systemctl --user is-active "${svc}.service" &>/dev/null; then
            install_service "$svc"
        fi
    done
    
    # Step 5: Start LLM if not responding
    if ! check_llm_health; then
        start_llm
    fi
    
    # Final status
    echo -e "\n${BOLD}  ── Final Status ──${NC}"
    check_llm_health
    check_mmproj
    check_services
    check_opencode_auth
    
    echo ""
}

# ─── Start all ───────────────────────────────────────────────

start_all() {
    banner
    echo -e "  ${CYAN}Starting all services...${NC}\n"
    
    for svc in "${CRITICAL_SERVICES[@]}"; do
        install_service "$svc"
    done
    
    if ! curl -s --max-time 2 "http://localhost:${LLM_PORT}/v1/models" &>/dev/null; then
        start_llm
    else
        ok "LLM already running"
    fi
    
    echo ""
    check_services
    check_llm_health
}

# ─── Stop all ────────────────────────────────────────────────

stop_all() {
    banner
    echo -e "  ${CYAN}Stopping all services...${NC}\n"
    
    for svc in "${CRITICAL_SERVICES[@]}"; do
        systemctl --user stop "${svc}.service" 2>/dev/null && ok "$svc stopped" || warn "$svc not running"
    done
    
    pkill -f "llama-server.*port.*$LLM_PORT" 2>/dev/null && ok "llama-server stopped" || warn "llama-server not running"
    echo ""
}

# ─── Main ────────────────────────────────────────────────────

case "${1:-}" in
    --quick|-q)
        quick_status
        ;;
    --start|-s)
        start_all
        ;;
    --stop)
        stop_all
        ;;
    --help|-h)
        echo "Usage: revive.sh [--quick|--start|--stop|--help]"
        echo "  (no args)  Full check and fix — downloads missing, starts stopped"
        echo "  --quick    Status check only — no changes"
        echo "  --start    Start all services"
        echo "  --stop     Stop all services"
        ;;
    *)
        full_revive
        ;;
esac
