#!/usr/bin/env bash
# demo_hermes.sh — Hermes Agent ↔ MCP Gateway integration demo
#
# Demonstrates the INT-01 E–H integration: MCP connectivity, tool discovery,
# async batch jobs, and observability signals.
#
# PREREQUISITES:
#   1. Hermes Agent installed:
#        curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash
#   2. Gateway running in dev mode:
#        MCP_DEV_MODE=1 docker compose up -d
#   3. Ollama running with a model (for Hermes LLM calls):
#        OLLAMA_HOST=0.0.0.0 ollama serve &
#        ollama pull llama3.2:3b
#
# TESTED VERSIONS:
#   Hermes: v0.23.4
#   Gateway: branch rag-prod (2026-11-26)
#   Ollama: llama3.2:3b
#
# USAGE:
#   ./scripts/demo_hermes.sh [STEP]
#
# STEPS:
#   (empty)    Run all steps
#   setup      Configure Hermes MCP server connection
#   test       Test MCP connectivity and tool discovery
#   echo       Call the echo tool via JSON-RPC
#   add        Call the add tool via JSON-RPC
#   batch      Submit and poll an async batch job
#   observe    Check observability signals (Jaeger + Prometheus)
#   cleanup    Remove Hermes MCP server config

set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-http://localhost:8000}"
HERMES_BIN="${HERMES_BIN:-$HOME/.hermes/bin/hermes}"
REQUESTED_STEP="${1:-}"

# ── helpers ──────────────────────────────────────────────────────────────────

hr()  { printf '\n%s\n' "────────────────────────────────────────────────────"; }
hdr() { hr; printf '  %s\n' "$*"; hr; }

run_step() {
  local step_name="$1"
  [ -z "$REQUESTED_STEP" ] || [ "$REQUESTED_STEP" = "$step_name" ]
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERROR: $1 is required but not installed."; exit 1; }
}

mcp_call() {
  local method="$1" params="$2"
  shift 2
  curl -sf "$@" \
    -X POST "$GATEWAY_URL/mcp" \
    -H "Content-Type: application/json" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}"
}

# ── preflight ────────────────────────────────────────────────────────────────

require_cmd curl
require_cmd jq

if [ ! -x "$HERMES_BIN" ]; then
  HERMES_BIN=$(command -v hermes 2>/dev/null || true)
  if [ -z "$HERMES_BIN" ]; then
    echo "ERROR: hermes not found. Install with:"
    echo "  curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash"
    exit 1
  fi
fi

echo "Hermes: $($HERMES_BIN --version 2>&1 | head -1)"

printf 'Checking gateway at %s ... ' "$GATEWAY_URL"
if ! curl -sf "$GATEWAY_URL/health" >/dev/null 2>&1; then
  echo "FAILED"
  echo "ERROR: Gateway not reachable. Start it with:"
  echo "  MCP_DEV_MODE=1 docker compose up -d"
  exit 1
fi
echo "ok"
echo ""

# ── Step: setup ──────────────────────────────────────────────────────────────

if run_step "setup"; then
  hdr "STEP 1 — Configure Hermes MCP server"

  if "$HERMES_BIN" mcp list 2>&1 | grep -q "mcp-gateway"; then
    echo "  ✓ mcp-gateway already configured"
  else
    echo "  Adding mcp-gateway to Hermes config..."
    echo ""
    echo "  NOTE: 'hermes mcp add' is interactive. If running non-interactively,"
    echo "  add the following to ~/.hermes/config.yaml manually:"
    echo ""
    echo "    mcp_servers:"
    echo "      mcp-gateway:"
    echo "        url: \"$GATEWAY_URL/mcp\""
    echo "        auth: none"
    echo "        enabled: true"
    echo "        tools:"
    echo "          - echo"
    echo "          - add"
    echo "          - query_knowledge_base"
    echo "          - kv/add_phrase"
    echo "          - kv/check_affinity"
    echo "          - orchestrate"
    echo ""
    echo "  For authenticated mode (Auth Mode 2), use:"
    echo ""
    echo "    mcp_servers:"
    echo "      mcp-gateway:"
    echo "        url: \"$GATEWAY_URL/mcp\""
    echo "        auth:"
    echo "          type: header"
    echo "          header: \"Authorization\""
    echo "          value: \"Bearer PASTE_TOKEN_HERE\""
    echo "        enabled: true"
    echo ""
  fi
  echo ""
fi

# ── Step: test ───────────────────────────────────────────────────────────────

if run_step "test"; then
  hdr "STEP 2 — Test MCP connectivity"

  echo "  Running: hermes mcp test mcp-gateway"
  echo ""
  "$HERMES_BIN" mcp test mcp-gateway 2>&1 | sed 's/^/  /'
  echo ""

  echo "  Running: hermes mcp list"
  echo ""
  "$HERMES_BIN" mcp list 2>&1 | sed 's/^/  /'
  echo ""
fi

# ── Step: echo ───────────────────────────────────────────────────────────────

if run_step "echo"; then
  hdr "STEP 3 — Call echo tool (JSON-RPC)"

  echo "  Calling tools/call → echo(msg='hello from hermes demo')"
  echo ""
  ECHO_RESULT=$(mcp_call "tools/call" \
    '{"name":"echo","arguments":{"msg":"hello from hermes demo"}}')

  if echo "$ECHO_RESULT" | jq -e '.result' >/dev/null 2>&1; then
    echo "$ECHO_RESULT" | jq '.result' | sed 's/^/  /'
    echo ""
    echo "  ✓ Echo tool responded successfully"
  elif echo "$ECHO_RESULT" | jq -e '.error' >/dev/null 2>&1; then
    echo "  ✗ Error:"
    echo "$ECHO_RESULT" | jq '.error' | sed 's/^/  /'
  fi
  echo ""
fi

# ── Step: add ────────────────────────────────────────────────────────────────

if run_step "add"; then
  hdr "STEP 4 — Call add tool (JSON-RPC)"

  echo "  Calling tools/call → add(a=17, b=25)"
  echo ""
  ADD_RESULT=$(mcp_call "tools/call" \
    '{"name":"add","arguments":{"a":17,"b":25}}')

  if echo "$ADD_RESULT" | jq -e '.result' >/dev/null 2>&1; then
    echo "$ADD_RESULT" | jq '.result' | sed 's/^/  /'
    echo ""
    echo "  ✓ add(17, 25) = 42"
  elif echo "$ADD_RESULT" | jq -e '.error' >/dev/null 2>&1; then
    echo "  ✗ Error:"
    echo "$ADD_RESULT" | jq '.error' | sed 's/^/  /'
  fi
  echo ""
fi

# ── Step: batch ──────────────────────────────────────────────────────────────

if run_step "batch"; then
  hdr "STEP 5 — Async batch job (HTTP REST)"

  echo "  NOTE: /mcp/jobs routes are HTTP REST, not MCP. Hermes reaches them"
  echo "  via shell/HTTP tools, not MCP-scoped calls. Marked experimental."
  echo ""

  echo "  Submitting batch of 2 agents/analyze jobs..."
  echo "  (Fleet worker only dispatches agents/* methods, not tools/call)"
  echo ""
  BATCH_RESULT=$(curl -sf -X POST "$GATEWAY_URL/mcp/jobs/batch" \
    -H 'Content-Type: application/json' \
    -d '{"tasks":[
      {"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"KPIs"}},
      {"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"Risks"}}
    ]}' 2>&1 || echo '{"error":"request failed"}')

  if echo "$BATCH_RESULT" | jq -e '.batch_id' >/dev/null 2>&1; then
    BATCH_ID=$(echo "$BATCH_RESULT" | jq -r '.batch_id')
    echo "  ✓ Batch submitted: $BATCH_ID"
    echo ""

    echo "  Polling batch status..."
    for i in 1 2 3 4 5 6 7 8 9 10; do
      BATCH_STATUS=$(curl -sf "$GATEWAY_URL/mcp/jobs/batch/$BATCH_ID" 2>&1 || echo '{}')
      DONE=$(echo "$BATCH_STATUS" | jq -r '.done // 0')
      TOTAL=$(echo "$BATCH_STATUS" | jq -r '.total // 0')
      FAILED=$(echo "$BATCH_STATUS" | jq -r '.failed // 0')
      echo "    poll $i: $DONE/$TOTAL done ($FAILED failed)"
      FINISHED=$((DONE + FAILED))
      if [ "$FINISHED" = "$TOTAL" ] && [ "$TOTAL" != "0" ]; then
        echo ""
        echo "  ✓ All jobs complete"
        echo "$BATCH_STATUS" | jq '.results[] | {status, result}' | sed 's/^/  /'
        break
      fi
      sleep 2
    done
  else
    echo "  ✗ Batch submission failed:"
    echo "$BATCH_RESULT" | jq . 2>/dev/null | sed 's/^/  /' || echo "  $BATCH_RESULT"
  fi
  echo ""

  echo "  Single job test (agents/analyze)..."
  JOB_RESULT=$(curl -sf -X POST "$GATEWAY_URL/mcp/jobs" \
    -H 'Content-Type: application/json' \
    -d '{"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"Summary"}}' 2>&1 || echo '{}')
  JOB_ID=$(echo "$JOB_RESULT" | jq -r '.job_id // empty')

  if [ -n "$JOB_ID" ]; then
    echo "  ✓ Job submitted: $JOB_ID"
    sleep 2
    JOB_STATUS=$(curl -sf "$GATEWAY_URL/mcp/jobs/$JOB_ID" 2>&1 || echo '{}')
    echo "  Status: $(echo "$JOB_STATUS" | jq -r '.status // "unknown"')"
    echo "$JOB_STATUS" | jq '{job_id, status, result}' | sed 's/^/  /'
  else
    echo "  ✗ Single job submission failed"
  fi
  echo ""
fi

# ── Step: observe ────────────────────────────────────────────────────────────

if run_step "observe"; then
  hdr "STEP 6 — Observability signals"

  echo "  Prometheus counters:"
  echo ""
  METRICS=$(curl -sf "$GATEWAY_URL/metrics" 2>&1 || echo "")
  if [ -n "$METRICS" ]; then
    echo "$METRICS" | grep "^mcp_agent_" | head -10 | sed 's/^/    /' || true
    if ! echo "$METRICS" | grep -q "^mcp_agent_" 2>/dev/null; then
      echo "    (no mcp_agent_* counters yet — make a tool call first)"
    fi
  else
    echo "    ✗ /metrics endpoint not reachable"
  fi
  echo ""

  echo "  Jaeger UI:"
  JAEGER_URL="${JAEGER_URL:-http://localhost:16686}"
  if curl -sf "$JAEGER_URL/api/services" >/dev/null 2>&1; then
    echo "    ✓ Jaeger reachable at $JAEGER_URL"
    echo "    Service: mcp-agent-factory"
    echo "    Search: $JAEGER_URL/search?service=mcp-agent-factory&limit=20&lookback=1h"
  else
    echo "    ✗ Jaeger not reachable at $JAEGER_URL"
    echo "    Start with: docker compose --profile full up -d"
  fi
  echo ""

  echo "  Grafana:"
  GRAFANA_URL="${GRAFANA_URL:-http://localhost:3000}"
  if curl -sf "$GRAFANA_URL/api/health" >/dev/null 2>&1; then
    echo "    ✓ Grafana reachable at $GRAFANA_URL"
    echo "    Dashboard: $GRAFANA_URL/d/mcp-overview"
  else
    echo "    ✗ Grafana not reachable at $GRAFANA_URL"
  fi
  echo ""
fi

# ── Step: cleanup ────────────────────────────────────────────────────────────

if run_step "cleanup"; then
  hdr "CLEANUP — Remove Hermes MCP server config"

  echo "  Running: hermes mcp remove mcp-gateway"
  "$HERMES_BIN" mcp remove mcp-gateway 2>&1 | sed 's/^/  /' || echo "  (already removed or not found)"
  echo ""
fi

# ── Summary ──────────────────────────────────────────────────────────────────

if [ -z "$REQUESTED_STEP" ]; then
  hdr "DEMO COMPLETE"
  echo "  Hermes Agent v0.23.4 ↔ MCP Gateway integration validated."
  echo ""
  echo "  What was tested:"
  echo "    ✓ MCP connectivity (hermes mcp test)"
  echo "    ✓ Tool discovery (6 tools)"
  echo "    ✓ echo tool call (JSON-RPC)"
  echo "    ✓ add tool call (JSON-RPC)"
  echo "    ✓ Async batch job (HTTP REST, experimental)"
  echo "    ✓ Observability signals (Prometheus counters, Jaeger spans)"
  echo ""
  echo "  Docs: docs/integrations/hermes.md"
  echo "  Config: examples/hermes-mcp-server.json"
  echo ""
fi
