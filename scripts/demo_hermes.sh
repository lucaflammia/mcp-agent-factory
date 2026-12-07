#!/usr/bin/env bash
# demo_hermes.sh — MCP Agent Factory × Hermes Agent live demo
#
# PURPOSE
#   A 5-minute, recruiter/client-facing walkthrough of the INT-01 integration:
#   governed tool access, async batch jobs, and distributed tracing — all visible
#   in a split-terminal layout powered by Rex (primary) or tmux (fallback).
#
# MULTIPLEXER
#   Primary: Rex (https://superlogical.com/rex) — modern terminal multiplexer
#     with session persistence and CLI automation.
#     Linux server: curl -fsSL https://pkgs.superlogical.com/rex/install.sh | sh
#     macOS/Windows: download the app from https://superlogical.com/rex
#   Fallback: tmux — when Rex is not installed.
#   herdr (herdr.io) is a web UI, not a CLI — it cannot be used here.
#
# DEMO LAYOUT (3 panes, identical in Rex and tmux)
#   ┌─────────────────────┬─────────────────────┐
#   │  Pane 1             │  Pane 2             │
#   │  Hermes / demo      │  Gateway logs       │
#   ├─────────────────────┤  (docker compose)   │
#   │  Pane 3             │                     │
#   │  Job status poll    │                     │
#   └─────────────────────┴─────────────────────┘
#   Browser tabs: Jaeger http://localhost:16686
#                 Grafana http://localhost:3000
#
# PREREQUISITES
#   1. Hermes installed:  curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash
#   2. Gateway running:   MCP_DEV_MODE=1 docker compose up -d
#   3. Rex OR tmux installed (Rex preferred)
#   4. curl + jq
#
# TESTED VERSIONS
#   Hermes : v0.23.4
#   Gateway: branch 41-int-01-eh (2026-11-26)
#
# USAGE
#   ./scripts/demo_hermes.sh           # run full demo in current terminal
#   ./scripts/demo_hermes.sh layout    # open Rex/tmux session with 3-pane layout
#   ./scripts/demo_hermes.sh <step>    # run a single step (see STEPS below)
#
# STEPS
#   layout    Open Rex/tmux demo session (Hermes | gateway logs | job poller)
#   connect   Step 1 — verify gateway + Hermes are reachable
#   tools     Step 2 — discover available tools (tools/list)
#   governed  Step 3 — governed tool call (echo) + blocked call (orchestrate)
#   async     Step 4 — async batch job: submit → poll → results
#   trace     Step 5 — distributed trace in Jaeger + Prometheus counters
#   summary   Print final summary card

set -euo pipefail

# ── config ──────────────────────────────────────────────────────────────────

GATEWAY_URL="${GATEWAY_URL:-http://localhost:8000}"
HERMES_BIN="${HERMES_BIN:-$HOME/.hermes/bin/hermes}"
JAEGER_URL="${JAEGER_URL:-http://localhost:16686}"
GRAFANA_URL="${GRAFANA_URL:-http://localhost:3000}"
TMUX_SESSION="${TMUX_SESSION:-mcp-demo}"
REQUESTED_STEP="${1:-}"

# colours
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'

# ── helpers ──────────────────────────────────────────────────────────────────

ok()   { printf "  ${GREEN}✓${RESET} %s\n" "$*"; }
fail() { printf "  ${RED}✗${RESET} %s\n" "$*"; }
info() { printf "  ${CYAN}→${RESET} %s\n" "$*"; }
warn() { printf "  ${YELLOW}!${RESET} %s\n" "$*"; }
dim()  { printf "${DIM}%s${RESET}\n" "$*"; }

banner() {
  local w=56
  printf '\n'
  printf "${BOLD}${CYAN}╔%s╗${RESET}\n" "$(printf '═%.0s' $(seq 1 $w))"
  printf "${BOLD}${CYAN}║${RESET}  %-*s  ${BOLD}${CYAN}║${RESET}\n" $((w-2)) "$*"
  printf "${BOLD}${CYAN}╚%s╝${RESET}\n" "$(printf '═%.0s' $(seq 1 $w))"
}

step_hdr() {
  local num="$1"; shift
  printf '\n'
  printf "${BOLD}── Step %s  %s ${RESET}\n" "$num" "$*"
  printf '%s\n' "$(printf '─%.0s' $(seq 1 56))"
}

run_step() {
  [ -z "$REQUESTED_STEP" ] || [ "$REQUESTED_STEP" = "$1" ]
}

mcp_rpc() {
  local method="$1" params="$2"
  curl -sf \
    -X POST "$GATEWAY_URL/mcp" \
    -H "Content-Type: application/json" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    fail "$1 is required but not found."
    exit 1
  }
}

# ── preflight ────────────────────────────────────────────────────────────────

require_cmd curl
require_cmd jq

# resolve hermes binary
if [ ! -x "$HERMES_BIN" ]; then
  HERMES_BIN=$(command -v hermes 2>/dev/null || true)
  if [ -z "$HERMES_BIN" ]; then
    fail "hermes not found. Install with:"
    info "curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash"
    exit 1
  fi
fi

HERMES_VERSION=$("$HERMES_BIN" --version 2>&1 | head -1)

# ── multiplexer detection ────────────────────────────────────────────────────

USE_REX=false
if command -v rex >/dev/null 2>&1; then
  USE_REX=true
fi

# ── layout command ───────────────────────────────────────────────────────────
#
#  Opens a Rex (preferred) or tmux session with the 3-pane layout.
#  The user then runs steps manually in Pane 1.
#
if [ "$REQUESTED_STEP" = "layout" ]; then

  if $USE_REX; then
    # ── Rex layout ──────────────────────────────────────────────────────────
    info "Using Rex multiplexer"

    # Create a new Rex session ("session:<uuid>" → use label "mcp-demo" to target it)
    rex new mcp-demo >/dev/null 2>&1 || true
    SESSION_ID="mcp-demo"
    if ! rex ls 2>/dev/null | grep -q "mcp-demo"; then
      fail "rex new failed — is the Rex server running? (rex server start)"
      info "Falling back to tmux..."
      USE_REX=false
    fi
  fi

  if $USE_REX; then
    # Pane 2 — split right, gateway logs
    rex split -s "$SESSION_ID" --split=right >/dev/null 2>&1 || true
    rex send -s "$SESSION_ID" "echo '── Gateway logs ──'; docker compose logs -f gateway 2>&1 | grep -v '^Attaching'" >/dev/null 2>&1 || true
    rex send-key -s "$SESSION_ID" enter >/dev/null 2>&1 || true

    # Focus back to left pane (Pane 1), then split below for Pane 3
    rex focus -s "$SESSION_ID" left >/dev/null 2>&1 || true
    rex split -s "$SESSION_ID" --split=below >/dev/null 2>&1 || true
    rex send -s "$SESSION_ID" "echo '── Job status (run after Step 4 submits a batch) ──'; echo '  export BATCH_ID=<id>; watch -n2 \"curl -s $GATEWAY_URL/mcp/jobs/batch/\$BATCH_ID | jq .\"'" >/dev/null 2>&1 || true
    rex send-key -s "$SESSION_ID" enter >/dev/null 2>&1 || true

    # Focus Pane 1 (top-left) and print instructions
    rex focus -s "$SESSION_ID" up >/dev/null 2>&1 || true
    rex send -s "$SESSION_ID" "echo ''; echo '  MCP Agent Factory × Hermes Demo'; echo '  ─────────────────────────────────'; echo '  Run the demo:  ./scripts/demo_hermes.sh'; echo '  Or step by step: ./scripts/demo_hermes.sh <step>'; echo '  Steps: connect  tools  governed  async  trace  summary'; echo ''" >/dev/null 2>&1 || true
    rex send-key -s "$SESSION_ID" enter >/dev/null 2>&1 || true

    printf '\n'
    REX_VER=$(rex version 2>/dev/null | head -1 | awk '{print $NF}' || echo "unknown")
    ok "Rex session created (rex $REX_VER)"
    info "Pane 1 (left-top) : demo / Hermes"
    info "Pane 2 (right)    : gateway logs (docker compose logs -f gateway)"
    info "Pane 3 (left-bot) : job status poller"
    printf '\n'
    info "Rex navigation:"
    info "  Ctrl+Shift+Arrow   switch panes"
    info "  Ctrl+Shift+Z       zoom pane"
    info "  rex ls              list sessions"
    info "  rex kill            end session"
    printf '\n'
    info "Browser tabs to open:"
    info "  Jaeger  → $JAEGER_URL"
    info "  Grafana → $GRAFANA_URL/d/mcp-overview"
    printf '\n'
    exit 0
  fi

  # ── tmux fallback layout ────────────────────────────────────────────────
  require_cmd tmux
  info "Rex not found — using tmux fallback"

  if tmux has-session -t "$TMUX_SESSION" 2>/dev/null; then
    info "Session '$TMUX_SESSION' already exists — attaching."
    tmux attach-session -t "$TMUX_SESSION"
    exit 0
  fi

  tmux new-session -d -s "$TMUX_SESSION" -x 220 -y 50
  tmux rename-window -t "$TMUX_SESSION:0" "mcp-demo"

  # Pane 2 — right column, gateway logs
  tmux split-window -h -t "$TMUX_SESSION:0"
  tmux send-keys -t "$TMUX_SESSION:0.1" \
    "echo '── Gateway logs ──'; docker compose logs -f gateway 2>&1 | grep -v '^Attaching'" Enter

  # Pane 3 — bottom-left, job status poller placeholder
  tmux split-window -v -t "$TMUX_SESSION:0.0"
  tmux send-keys -t "$TMUX_SESSION:0.2" \
    "echo '── Job status (run after Step 4 submits a batch) ──'; echo '  export BATCH_ID=<id>; watch -n2 \"curl -s $GATEWAY_URL/mcp/jobs/batch/\$BATCH_ID | jq .\"'" Enter

  tmux select-pane -t "$TMUX_SESSION:0.0"
  tmux resize-pane -t "$TMUX_SESSION:0.1" -x 90
  tmux select-pane -t "$TMUX_SESSION:0.0"
  tmux send-keys -t "$TMUX_SESSION:0.0" \
    "echo ''; echo '  MCP Agent Factory × Hermes Demo'; echo '  ─────────────────────────────────'; echo '  Run the demo:  ./scripts/demo_hermes.sh'; echo '  Or step by step: ./scripts/demo_hermes.sh <step>'; echo '  Steps: connect  tools  governed  async  trace  summary'; echo ''" Enter

  printf '\n'
  ok "tmux session '${TMUX_SESSION}' created"
  info "Pane 1 (left-top) : demo / Hermes"
  info "Pane 2 (right)    : gateway logs (docker compose logs -f gateway)"
  info "Pane 3 (left-bot) : job status poller"
  printf '\n'
  info "Browser tabs to open:"
  info "  Jaeger  → $JAEGER_URL"
  info "  Grafana → $GRAFANA_URL/d/mcp-overview"
  printf '\n'
  info "Attaching now…"
  printf '\n'
  sleep 1
  tmux attach-session -t "$TMUX_SESSION"
  exit 0
fi

# ── title card ───────────────────────────────────────────────────────────────

if [ -z "$REQUESTED_STEP" ]; then
  clear
  printf '\n'
  printf "${BOLD}${CYAN}"
  cat << 'ASCII'
  ███╗   ███╗ ██████╗██████╗      █████╗  ██████╗ ███████╗███╗   ██╗████████╗
  ████╗ ████║██╔════╝██╔══██╗    ██╔══██╗██╔════╝ ██╔════╝████╗  ██║╚══██╔══╝
  ██╔████╔██║██║     ██████╔╝    ███████║██║  ███╗█████╗  ██╔██╗ ██║   ██║
  ██║╚██╔╝██║██║     ██╔═══╝     ██╔══██║██║   ██║██╔══╝  ██║╚██╗██║   ██║
  ██║ ╚═╝ ██║╚██████╗██║         ██║  ██║╚██████╔╝███████╗██║ ╚████║   ██║
  ╚═╝     ╚═╝ ╚═════╝╚═╝         ╚═╝  ╚═╝ ╚═════╝ ╚══════╝╚═╝  ╚═══╝   ╚═╝
ASCII
  printf "${RESET}"
  printf '\n'
  printf "${BOLD}  MCP Agent Factory  ×  Hermes Agent  —  Live Integration Demo${RESET}\n"
  printf "${DIM}  %s  •  Gateway %s${RESET}\n" "$HERMES_VERSION" "$GATEWAY_URL"
  printf '\n'
  printf "${DIM}  Tip: open a 3-pane layout first with  ./scripts/demo_hermes.sh layout${RESET}\n"
  printf '\n'
fi

# ── Step 1 — connect ─────────────────────────────────────────────────────────

if run_step "connect"; then
  step_hdr 1 "Connect"
  printf '\n'
  info "Checking Hermes Agent..."
  ok "$HERMES_VERSION"

  printf '\n'
  info "Checking gateway at $GATEWAY_URL ..."
  HEALTH=$(curl -sf "$GATEWAY_URL/health" 2>&1 || true)
  if [ -n "$HEALTH" ]; then
    ok "Gateway reachable"
    dim "    $(echo "$HEALTH" | jq -c . 2>/dev/null || echo "$HEALTH")"
  else
    fail "Gateway not reachable"
    warn "Start it: MCP_DEV_MODE=1 docker compose up -d"
    exit 1
  fi

  printf '\n'
  info "MCP server config in Hermes:"
  if "$HERMES_BIN" mcp list 2>&1 | grep -q "mcp-gateway\|mcp-agent-factory"; then
    "$HERMES_BIN" mcp list 2>&1 | grep -E "mcp-gateway|mcp-agent-factory" | sed 's/^/    /'
    ok "mcp-gateway configured"
  else
    warn "mcp-gateway not found in Hermes config."
    info "Add it to ~/.hermes/config.yaml:"
    printf '\n'
    printf "    ${DIM}mcp_servers:\n"
    printf "      mcp-gateway:\n"
    printf "        url: \"%s/mcp\"\n" "$GATEWAY_URL"
    printf "        auth: none\n"
    printf "        enabled: true${RESET}\n"
    printf '\n'
    warn "Continuing with direct JSON-RPC calls to $GATEWAY_URL/mcp"
  fi
  printf '\n'
fi

# ── Step 2 — tools ───────────────────────────────────────────────────────────

if run_step "tools"; then
  step_hdr 2 "Tool Discovery"
  printf '\n'
  info "Calling tools/list via JSON-RPC..."
  printf '\n'

  TOOLS_RESP=$(mcp_rpc "tools/list" "{}" 2>&1 || true)

  if echo "$TOOLS_RESP" | jq -e '.result.tools' >/dev/null 2>&1; then
    TOOL_COUNT=$(echo "$TOOLS_RESP" | jq '.result.tools | length')
    ok "$TOOL_COUNT tools discovered"
    printf '\n'
    echo "$TOOLS_RESP" | jq -r '.result.tools[] | "    • \(.name)\t\(.description // "")"' | \
      awk -F'\t' '{printf "%-30s %s\n", $1, $2}' | sed 's/^/  /'
    printf '\n'
    info "Scope table (server-side enforcement):"
    printf '\n'
    printf "    ${DIM}%-20s  %s${RESET}\n" "Scope" "Tools"
    printf "    ${DIM}%-20s  %s${RESET}\n" "────────────────────" "─────────────────────────────────────────"
    printf "    %-20s  %s\n" "tools:read"        "echo, add"
    printf "    %-20s  %s\n" "tools:call"        "echo, add, query_knowledge_base, kv/*, orchestrate"
    printf "    %-20s  %s\n" "tools:orchestrate" "all + admin routes"
    printf '\n'
  else
    fail "tools/list failed"
    echo "$TOOLS_RESP" | jq . 2>/dev/null | sed 's/^/  /' || echo "  $TOOLS_RESP"
  fi
fi

# ── Step 3 — governed ────────────────────────────────────────────────────────

if run_step "governed"; then
  step_hdr 3 "Governed Tool Access"
  printf '\n'

  # 3a — echo (allowed)
  info "Allowed call: echo(msg='hello from mcp-agent-factory')"
  printf '\n'
  ECHO_RESP=$(mcp_rpc "tools/call" \
    '{"name":"echo","arguments":{"message":"hello from mcp-agent-factory"}}' 2>&1 || true)

  if echo "$ECHO_RESP" | jq -e '.result' >/dev/null 2>&1; then
    ECHO_VAL=$(echo "$ECHO_RESP" | jq -r '.result.content[0].text // .result // "ok"')
    ok "echo returned: $ECHO_VAL"
    dim "    Gateway emitted an OTel span → visible in Jaeger ($JAEGER_URL)"
  else
    fail "echo call failed"
    echo "$ECHO_RESP" | jq . 2>/dev/null | sed 's/^/  /' || echo "  $ECHO_RESP"
  fi
  printf '\n'

  # 3b — add (allowed)
  info "Allowed call: add(a=17, b=25)"
  ADD_RESP=$(mcp_rpc "tools/call" \
    '{"name":"add","arguments":{"a":17,"b":25}}' 2>&1 || true)

  if echo "$ADD_RESP" | jq -e '.result' >/dev/null 2>&1; then
    ADD_VAL=$(echo "$ADD_RESP" | jq -r '.result.content[0].text // .result // "ok"')
    ok "add(17, 25) → $ADD_VAL"
  else
    fail "add call failed"
    echo "$ADD_RESP" | jq . 2>/dev/null | sed 's/^/  /' || echo "  $ADD_RESP"
  fi
  printf '\n'

  # 3c — orchestrate (blocked outside dev mode — expected -32003)
  info "Attempting blocked call: orchestrate (requires graph execution path)"
  ORCH_RESP=$(mcp_rpc "tools/call" \
    '{"name":"orchestrate","arguments":{"task":"test"}}' 2>&1 || true)

  if echo "$ORCH_RESP" | jq -e '.error.code == -32003' >/dev/null 2>&1; then
    ok "orchestrate blocked with -32003 (expected)"
    dim "    $(echo "$ORCH_RESP" | jq -r '.error.message // ""')"
  elif echo "$ORCH_RESP" | jq -e '.error' >/dev/null 2>&1; then
    CODE=$(echo "$ORCH_RESP" | jq -r '.error.code')
    MSG=$(echo "$ORCH_RESP" | jq -r '.error.message // ""')
    warn "orchestrate returned error $CODE: $MSG"
    info "(any error here is acceptable — the tool is intentionally gated)"
  else
    warn "orchestrate did not return an error (DEV_MODE may be active)"
  fi
  printf '\n'
  info "What just happened in the gateway:"
  dim "    1. JSON-RPC POST /mcp received"
  dim "    2. Scope check: tools:call required → passed"
  dim "    3. echo / add: executed, result returned"
  dim "    4. orchestrate: gated, -32003 returned before execution"
  dim "    5. OTel span closed → Jaeger span chain recorded"
  printf '\n'
fi

# ── Step 4 — async ───────────────────────────────────────────────────────────

if run_step "async"; then
  step_hdr 4 "Async Batch Jobs"
  printf '\n'
  info "The /mcp/jobs routes are HTTP REST (not MCP). The fleet worker"
  info "dispatches agents/* methods; MCP scope enforcement is a follow-up."
  printf '\n'

  info "Submitting batch of 2 agents/analyze jobs..."
  BATCH_RESP=$(curl -sf -X POST "$GATEWAY_URL/mcp/jobs/batch" \
    -H 'Content-Type: application/json' \
    -d '{
      "tasks": [
        {"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"KPIs"}},
        {"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"Risks"}}
      ]
    }' 2>&1 || echo '{"error":"request failed"}')

  if echo "$BATCH_RESP" | jq -e '.batch_id' >/dev/null 2>&1; then
    BATCH_ID=$(echo "$BATCH_RESP" | jq -r '.batch_id')
    ok "Batch accepted: $BATCH_ID"
    printf '\n'
    dim "    Copy this for Pane 3:"
    dim "    watch -n2 \"curl -s $GATEWAY_URL/mcp/jobs/batch/$BATCH_ID | jq .\""
    printf '\n'

    info "Polling (every 2 s, up to 20 s)..."
    printf '\n'
    for i in $(seq 1 10); do
      POLL=$(curl -sf "$GATEWAY_URL/mcp/jobs/batch/$BATCH_ID" 2>&1 || echo '{}')
      DONE=$(echo "$POLL" | jq -r '.done // 0')
      TOTAL=$(echo "$POLL" | jq -r '.total // 0')
      FAILED=$(echo "$POLL" | jq -r '.failed // 0')
      printf "    ${DIM}poll %-2d${RESET}  %s/%s done  %s failed\n" \
        "$i" "$DONE" "$TOTAL" "$FAILED"
      FINISHED=$((DONE + FAILED))
      if [ "$TOTAL" != "0" ] && [ "$FINISHED" = "$TOTAL" ]; then
        printf '\n'
        ok "All $TOTAL jobs complete ($FAILED failed)"
        printf '\n'
        echo "$POLL" | jq '.results[]? | {status, result}' 2>/dev/null | \
          sed 's/^/    /' || true
        break
      fi
      sleep 2
    done
  else
    fail "Batch submission failed"
    echo "$BATCH_RESP" | jq . 2>/dev/null | sed 's/^/  /' || echo "  $BATCH_RESP"
    warn "(Redis may be unavailable — the fleet worker requires a running Redis)"
    info "Start full stack: docker compose --profile full up -d"
  fi
  printf '\n'
fi

# ── Step 5 — trace ───────────────────────────────────────────────────────────

if run_step "trace"; then
  step_hdr 5 "Distributed Trace + Metrics"
  printf '\n'

  # Prometheus
  info "Prometheus counters ($GATEWAY_URL/metrics):"
  METRICS=$(curl -sf "$GATEWAY_URL/metrics" 2>&1 || true)
  if [ -n "$METRICS" ]; then
    MCP_LINES=$(echo "$METRICS" | grep "^mcp_agent_" 2>/dev/null || true)
    if [ -n "$MCP_LINES" ]; then
      echo "$MCP_LINES" | head -12 | sed 's/^/    /'
      ok "mcp_agent_* counters present"
    else
      warn "No mcp_agent_* counters yet (make a tool call in Step 3 first)"
      dim "    Available prefixes:"
      echo "$METRICS" | grep -v '^#' | grep -v '^$' | cut -d'{' -f1 | sort -u | head -8 | sed 's/^/      /'
    fi
  else
    fail "/metrics not reachable"
  fi
  printf '\n'

  # Jaeger
  info "Jaeger distributed tracing:"
  if curl -sf "$JAEGER_URL/api/services" >/dev/null 2>&1; then
    SERVICES=$(curl -sf "$JAEGER_URL/api/services" | jq -r '.data[]' 2>/dev/null | tr '\n' '  ' || true)
    ok "Jaeger reachable — services: $SERVICES"
    dim "    Open: $JAEGER_URL/search?service=mcp-agent-factory&limit=20&lookback=1h"
    dim "    Each tools/call appears as a span with mcp.method + mcp.tool attributes"
  else
    fail "Jaeger not reachable at $JAEGER_URL"
    info "Start full stack: docker compose --profile full up -d"
  fi
  printf '\n'

  # Grafana
  info "Grafana dashboard:"
  if curl -sf "$GRAFANA_URL/api/health" >/dev/null 2>&1; then
    ok "Grafana reachable at $GRAFANA_URL"
    dim "    MCP overview:  $GRAFANA_URL/d/mcp-overview"
    dim "    RAG metrics:   $GRAFANA_URL/d/rag-metrics"
  else
    fail "Grafana not reachable at $GRAFANA_URL"
    info "Start full stack: docker compose --profile full up -d"
  fi
  printf '\n'
fi

# ── summary ──────────────────────────────────────────────────────────────────

if run_step "summary" || [ -z "$REQUESTED_STEP" ]; then
  banner "DEMO COMPLETE"
  printf '\n'
  printf "  ${BOLD}What you just saw:${RESET}\n\n"
  printf "  ${GREEN}●${RESET}  Hermes Agent connected to a governed MCP gateway\n"
  printf "  ${GREEN}●${RESET}  Tool discovery: scope-filtered list delivered over JSON-RPC\n"
  printf "  ${GREEN}●${RESET}  Allowed tool calls executed (echo, add)\n"
  printf "  ${GREEN}●${RESET}  Blocked tool call rejected with -32003 before execution\n"
  printf "  ${GREEN}●${RESET}  Async batch jobs submitted via HTTP REST + polled to completion\n"
  printf "  ${GREEN}●${RESET}  Every call traced end-to-end: OTel → Jaeger spans + Prometheus counters\n"
  printf '\n'
  printf "  ${BOLD}Key properties:${RESET}\n\n"
  printf "  ${CYAN}→${RESET}  Scope enforcement   server-side, not client-side — Hermes cannot exceed its grant\n"
  printf "  ${CYAN}→${RESET}  Observability first  every hop emits a span; latency/cost visible in Grafana\n"
  printf "  ${CYAN}→${RESET}  Auth-ready           Bearer JWT, OAuth 2.1 PKCE, or dev-mode (see docs)\n"
  printf "  ${CYAN}→${RESET}  Non-blocking jobs    fire-and-forget batch; gateway queue survives Hermes restarts\n"
  printf '\n'
  printf "  ${BOLD}Layout used:${RESET}  Rex (preferred) or tmux fallback (3 panes)\n"
  printf "  ${BOLD}Docs:${RESET}         docs/integrations/hermes.md\n"
  printf "  ${BOLD}Config:${RESET}       examples/hermes-mcp-server.json\n"
  printf '\n'
  printf "${BOLD}${CYAN}╚%s╝${RESET}\n" "$(printf '═%.0s' $(seq 1 56))"
  printf '\n'
fi
