# Hermes Agent → Gateway Integration Guide

**Versions tested:** Hermes 0.23.4 · gateway branch `rag-prod` (2026-11-26)  
**Components validated:** INT-01 A–D (connectivity, auth, scoping, destructive-tool blocking) · INT-01 E–H (async workflow, demo layout, observability, this guide)

---

## Architecture overview

```
Hermes Agent (laptop / VPS)
  │  MCP JSON-RPC over HTTP
  ▼
http(s)://[gateway]:8000/mcp      ← tool calls, tool list
http(s)://[gateway]:8000/mcp/jobs ← async batch jobs (HTTP REST, NOT MCP)
  │
  ├─ Auth: Bearer JWT (client_credentials or static token)
  ├─ Scope enforcement: tools:call, tools:orchestrate
  ├─ PII scrubbing (gateway-side, before its own LLM calls only)
  └─ Observability: OTel spans → Jaeger / Grafana Cloud Tempo
                    Prometheus counters: mcp_agent_input_tokens_total,
                                         mcp_agent_output_tokens_total,
                                         mcp_agent_cost_usd_total
```

---

## Setup

### Prerequisites

```bash
curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash
docker compose up -d               # gateway + auth server + Redis + Jaeger
```

### Auth Mode 1 — dev mode (local experiments only)

Start the gateway with `MCP_DEV_MODE=1`. No token required.

```bash
MCP_DEV_MODE=1 docker compose up gateway
```

**Warning:** never use `MCP_DEV_MODE=1` outside local experiments. It bypasses all auth.

Configure Hermes (`~/.hermes/config.yaml` or via `hermes mcp add`):

```yaml
# In ~/.hermes/config.yaml under mcp_servers:
mcp_servers:
  mcp-agent-factory-dev:
    url: "http://localhost:8000/mcp"
    auth: none
    enabled: true
```

### Auth Mode 2 — static Bearer token (validated) ✅

**Step 1:** Register a client (gateway auth server on `:8001`):

```bash
curl -s -X POST http://localhost:8001/register \
  -H 'Content-Type: application/json' \
  -d '{"client_id":"hermes","client_secret":"CHOOSE_A_SECRET",
       "redirect_uri":"http://localhost:9999/callback",
       "grant_types":["client_credentials"]}'
```

> **Note:** `/register` requires caller-supplied `client_id`/`client_secret` (deviates from RFC 7591 §3.1 auto-assignment). Follow-up issue to fix.

**Step 2:** Obtain a token:

```bash
curl -s -X POST http://localhost:8001/token \
  -H 'Content-Type: application/json' \
  -d '{"grant_type":"client_credentials","client_id":"hermes",
       "client_secret":"CHOOSE_A_SECRET","scope":"tools:call"}' \
  | jq -r .access_token
```

> **Note:** `/token` expects a JSON body, not form-encoded (deviates from RFC 6749). Token lifetime: 3600 s. Rotate manually — there is no silent renewal for static tokens.

**Step 3:** Add to Hermes config:

```yaml
# In ~/.hermes/config.yaml under mcp_servers:
mcp_servers:
  mcp-gateway:
    url: "http://localhost:8000/mcp"
    auth:
      type: header
      header: "Authorization"
      value: "Bearer PASTE_TOKEN_HERE"
    enabled: true
```

**Never commit a file with a real token or secret.** Use placeholders; replace at runtime.

### Auth Mode 3 — OAuth 2.1 PKCE (experimental) ⚠️

Server-side endpoints are correct (`/.well-known/oauth-authorization-server` returns RFC 8414 metadata). Hermes CLI 0.19.0 has no built-in browser-redirect PKCE flow. This mode is experimental until Hermes adds OAuth client support.

```json
{
  "mcp-agent-factory-pkce": {
    "type": "http",
    "url": "http://localhost:8000/mcp",
    "auth": {
      "type": "oauth2",
      "discovery_url": "http://localhost:8000/.well-known/oauth-authorization-server",
      "client_id": "REPLACE_WITH_DYNAMIC_CLIENT_ID",
      "scope": "tools:call"
    }
  }
}
```

---

## Validated use cases

### Use case 1 — Governed tool access ✅ (validated)

Hermes calls gateway tools with a scoped Bearer token. The gateway scrubs PII before its own LLM calls; tool results returned to Hermes reach Hermes' model provider, which is outside the gateway's control.

```
hermes mcp test mcp-gateway   # connectivity + tools/list
# → 6 tools discovered, echo round-trip passes (~7 s)
```

Tool scope enforcement (server-side):

| Scope | Tools visible |
|-------|--------------|
| `tools:read` | echo, add |
| `tools:call` | echo, add, query_knowledge_base, kv/add_phrase, kv/check_affinity, orchestrate |
| `tools:orchestrate` | all + admin routes |

`orchestrate` is blocked from direct `tools/call` outside DEV_MODE (returns `-32003`). It requires the graph execution path. See [Known limitations](#known-limitations).

### Use case 2 — Long-running analysis without blocking the terminal ✅ (validated, experimental path)

The `/mcp/jobs` routes are plain HTTP REST on the gateway, **not** MCP tools. Hermes reaches them via its shell tool or directly via curl — not through MCP-level scoping. This path is marked **experimental** until `submit_job` / `get_job` are exposed as scoped MCP tools (follow-up issue).

**Submit a batch:**

```bash
# Obtain a token first (Auth Mode 2 above)
export TOKEN=$(curl -s -X POST http://localhost:8001/token \
  -H 'Content-Type: application/json' \
  -d '{"grant_type":"client_credentials","client_id":"hermes",
       "client_secret":"CHOOSE_A_SECRET","scope":"tools:call"}' \
  | jq -r .access_token)

# Submit a batch of 2 analysis jobs
# NOTE: Fleet worker dispatches agents/* methods only (not tools/call)
curl -s -X POST http://localhost:8000/mcp/jobs/batch \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"tasks":[
    {"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"KPIs"}},
    {"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"Risks"}}
  ]}' | jq .
# → {"batch_id": "...", "total": 2, "done": 0, "failed": 0, "results": [...]}
```

**Poll batch status (non-blocking):**

```bash
# Export the batch_id returned above (replace with your actual value)
export BATCH_ID="<your-batch-id>"

curl -s "http://localhost:8000/mcp/jobs/batch/${BATCH_ID}" \
  -H "Authorization: Bearer $TOKEN" | jq .
# → {"batch_id":"...","total":2,"done":2,"failed":0,"results":[...]}
```

> **Important**: `export BATCH_ID=...` must be on its own line before the `curl` command.
> Writing `BATCH_ID=value curl ...` as a one-liner does **not** work: bash expands `$BATCH_ID`
> in the URL *before* the inline assignment takes effect, producing an empty path.

**Single job:**

```bash
JOB_ID=$(curl -s -X POST http://localhost:8000/mcp/jobs \
  -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"Summary"}}' | jq -r .job_id)

curl -s http://localhost:8000/mcp/jobs/$JOB_ID \
  -H "Authorization: Bearer $TOKEN" | jq .
# → {"job_id":"...","status":"done","result":{...}}
```

**Behavior when the job backend (Redis) is unavailable:**

If Redis is unreachable at startup, the fleet worker fails to start and all job submission routes return `503 Service Unavailable`. The gateway itself (MCP tool calls, RAG queries) continues to serve requests — the fleet is a separate subsystem with no dependency on the core path.

### Use case 3 — Demo cockpit (experimental) ⚠️

See [Demo layout (herdr)](#demo-layout-herdr) below.

### Use case 4 — Remote operation (experimental) ⚠️

Hermes runs on a laptop; the gateway runs on a VPS via `docker compose`. Point `url` at the HTTPS endpoint:

```json
{
  "mcp-agent-factory-remote": {
    "type": "http",
    "url": "https://your-gateway.example.com/mcp",
    "headers": {
      "Authorization": "Bearer PASTE_TOKEN_HERE"
    }
  }
}
```

TLS termination is handled by Caddy (see `Caddyfile`). The auth server (`:8001`) must **not** be reachable from the public internet.

### Use case 5 — Privacy-sensitive work (experimental) ⚠️

Valid only if Hermes also runs a local model (e.g. via Ollama). Tool results returned to Hermes reach Hermes' model provider. The gateway's PII scrubbing covers only its own LLM calls; it does not scrub what it returns to Hermes.

---

## Component E — Async workflow

**Status:** ✅ validated (experimental path — no MCP tool wrapping yet)

The `/mcp/jobs` routes are HTTP REST endpoints, separate from the JSON-RPC `/mcp` endpoint. Unless a future MCP tool wraps them, Hermes reaches them through its shell tool or HTTP client — this path bypasses MCP-level scope enforcement.

**Follow-up issue:** expose `submit_job` / `get_job` as scoped MCP tools so the async workflow travels through the same auth and scoping path as other tool calls.

---

## Component F — Demo layout (Rex + tmux fallback)

**herdr finding:** herdr (https://herdr.io) is a web-based team dashboard, not a CLI multiplexer. It has no shell binary and cannot be scripted. Hermes detection: N/A.

**Primary layout:** [Rex](https://superlogical.com/rex) — a modern terminal multiplexer with session persistence and CLI automation.

**Fallback layout:** tmux — when Rex is not available.

The demo script auto-detects which is installed and uses Rex if available:

```bash
./scripts/demo_hermes.sh layout
```

### Rex installation

| Platform | Install method |
|----------|----------------|
| **Linux server** | `curl -fsSL https://pkgs.superlogical.com/rex/install.sh \| sh` then `rex server install` |
| **macOS** | Download from https://superlogical.com/rex |
| **Windows** | Download from https://superlogical.com/rex |
| **iOS/iPad** | App Store |

After install, verify: `rex version`

### tmux fallback installation

```bash
# macOS
brew install tmux
# Ubuntu/Debian
apt-get install tmux
```

---

### Pane layout

```
┌─────────────────────────────┬──────────────────────────────┐
│  Pane 0 — Hermes / demo    │  Pane 1 — Gateway logs       │
│  (top-left)                 │  (right)                     │
│  curl JSON-RPC commands     │  docker compose logs -f      │
│                             │  gateway                     │
├─────────────────────────────┤                              │
│  Pane 2 — Job poller        │                              │
│  (bottom-left)              │                              │
│  watch -n2 curl …/jobs/…    │                              │
└─────────────────────────────┴──────────────────────────────┘
```

### Rex cheat-sheet (during the demo)

| Command / Key | Action |
|---------------|--------|
| `rex focus --right` | Switch to gateway logs pane |
| `rex focus --left` | Switch back to demo pane |
| `rex focus --up` / `--down` | Switch between top-left and bottom-left |
| `rex zoom` | Zoom current pane to full screen (toggle) |
| `rex ls` | List all sessions |
| `rex kill` | End the session |
| `rex send --submit "cmd"` | Send a command to the focused pane |
| `Ctrl+Shift+Arrow` | Navigate panes (keyboard shortcut) |

### tmux cheat-sheet (fallback)

| Key | Action |
|-----|--------|
| `Ctrl-b →` / `Ctrl-b ←` | Switch between left and right column |
| `Ctrl-b ↑` / `Ctrl-b ↓` | Switch between top-left and bottom-left pane |
| `Ctrl-b z` | Zoom current pane to full screen (press again to unzoom) |
| `Ctrl-b d` | Detach (session stays alive) |
| `tmux attach -t mcp-demo` | Re-attach to the session from any terminal |
| `tmux kill-session -t mcp-demo` | Tear down the session when done |

---

### Commands to run in each pane

**Pane 0 — Hermes / demo commands (left top)**

This pane starts with a greeting. Run these commands in sequence during the demo.

> **Why curl instead of `hermes chat`?**  
> `hermes chat -q "…"` requires LLM inference from the configured provider (Ollama by default).
> On machines where local inference is slow or the model is not warm, the command hangs
> indefinitely on a TTY. The commands below send JSON-RPC directly to the gateway, which is
> what Hermes would do internally anyway — same wire protocol, no LLM latency.

```bash
# Step 1 — verify connectivity (Hermes CLI, no LLM needed)
hermes mcp test mcp-gateway
# → "✓ Connected" + 6 tools listed

# Step 2 — governed tool call (allowed): echo
curl -s -X POST http://localhost:8000/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call",
       "params":{"name":"echo","arguments":{"message":"hello from the demo"}}}' \
  | jq .
# → {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"hello from the demo"}]}}

# Step 3 — arithmetic tool call: add
curl -s -X POST http://localhost:8000/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/call",
       "params":{"name":"add","arguments":{"a":17,"b":25}}}' \
  | jq .
# → {"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"42"}]}}

# Step 4 — submit async batch job
export TOKEN=$(curl -s -X POST http://localhost:8001/token \
  -H 'Content-Type: application/json' \
  -d '{"grant_type":"client_credentials","client_id":"hermes",
       "client_secret":"CHOOSE_A_SECRET","scope":"tools:call"}' \
  | jq -r .access_token)

curl -sX POST http://localhost:8000/mcp/jobs/batch \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"tasks":[{"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"KPIs"}}]}' \
  | tee /tmp/batch.json | jq .

export BATCH_ID=$(jq -r '.batch_id' /tmp/batch.json)
```

**Pane 1 — Gateway logs (right)**

Pre-loaded by the layout script:

```bash
docker compose logs -f gateway
```

Watch for:
- `tools/call echo` → `200 OK` + OTel span emitted
- `tools/call orchestrate` → `403 scope=tools:orchestrate not granted` (Step 3)
- `agents/analyze` → job accepted, worker log lines

**Pane 2 — Job status poller (bottom left)**

After Step 4 exports `$BATCH_ID`, start polling:

```bash
# First export the BATCH_ID in this pane (copy from Pane 1 output):
export BATCH_ID="<paste-id-here>"
export TOKEN="<paste-token-here>"

watch -n 2 "curl -s http://localhost:8000/mcp/jobs/batch/${BATCH_ID} \
  -H \"Authorization: Bearer ${TOKEN}\" | jq '{done:.done,total:.total,failed:.failed,results:.results}'"
```

The `done` counter increments toward `total`. When `done == total` all jobs are complete.

---

### Browser tabs (open before the demo)

| URL | What it shows |
|-----|---------------|
| http://localhost:16686 | Jaeger — search service `mcp-agent-factory`, find the span from Step 2 |
| http://localhost:9090 | Prometheus — query `mcp_agent_input_tokens_total` |
| http://localhost:3000 | Grafana — MCP Overview dashboard |

---

### 5-minute demo script (narrative)

```
[00:00] ./scripts/demo_hermes.sh layout
        → Rex (or tmux) opens, three panes visible

[00:30] Pane 0: hermes mcp test mcp-gateway
        → Pane 0 prints: ✓ Connected (6 tools discovered)
        → Pane 1 shows: gateway tools/list log line

[01:00] Pane 0: curl echo tool call (Step 2)
        → Pane 0 prints: {"result":{"content":[{"type":"text","text":"hello from the demo"}]}}
        → Pane 1 shows: POST /mcp 200 | tool=echo
        → Browser (Jaeger): one new span under mcp-agent-factory

[01:45] Pane 0: curl add tool call (Step 3)
        → Pane 0 prints: {"result":{"content":[{"type":"text","text":"42"}]}}
        → Pane 1 shows: POST /mcp 200 | tool=add
        → "17 + 25 = 42 — computed by the gateway, not the LLM"

[03:00] Pane 0: submit async batch curl command (Step 4)
        → Pane 0 prints: {"batch_id":"...","job_ids":[...]}
        → export BATCH_ID=...

[03:30] Pane 2: start watch poll
        → Status cycles queued → running → completed live
        → "Hermes submitted; it can do other work while waiting"

[04:30] Browser (Jaeger): inspect span chain for echo call
        Browser (Grafana): show mcp_agent_input_tokens_total rising

[05:00] Done — audience has seen: MCP connectivity, governed tool calls,
        async non-blocking jobs, and distributed traces
```

This script runs identically in a plain terminal without Rex or tmux. The multiplexer only improves the audience's ability to see cause and effect across panes simultaneously.

---

## Component G — Observability

**Status:** ✅ validated (local stack)

### Jaeger span chain (local)

A Hermes `tools/call` produces a span under service `mcp-agent-factory` with these attributes:

| Attribute | Value |
|-----------|-------|
| `mcp.method` | `tools/call` |
| `mcp.tool` | `<tool name>` |
| HTTP status | 200 |

Inspect at http://localhost:16686 → Service: `mcp-agent-factory`.

### Cloud Tempo (Grafana Cloud)

After cloud deployment (#32), the same span chain appears under service `mcp-agent-factory` in Grafana Cloud Tempo when `OTEL_EXPORTER_OTLP_ENDPOINT` points at the Tempo endpoint.

**Status:** experimental — cloud deployment not yet validated on this branch.

### Prometheus token-usage counters

Token usage for each tool call is visible via these counters (names taken from `src/mcp_agent_factory/gateway/router.py`):

```
mcp_agent_input_tokens_total{provider="...",model="..."}
mcp_agent_output_tokens_total{provider="..."}
mcp_agent_cost_usd_total{provider="...",model="..."}
```

Inspect:

```bash
curl -s http://localhost:8000/metrics | grep mcp_agent
```

---

## Security notes

- **Never use `MCP_DEV_MODE=1` outside local experiments.** It bypasses all auth.
- **Hermes keeps persistent memory and creates skills from experience.** Use a test tenant and a least-privilege token during any trial that involves sensitive data.
- **Static Bearer tokens in an agent config file are secrets.** The example file uses placeholders; replace at runtime. Never commit a real token.
- **Tool results returned to Hermes reach Hermes' model provider** — the gateway's PII scrubbing covers only its own LLM calls.
- The auth server (`:8001`) must not be reachable from the public internet.

---

## Known limitations

| Item | Status |
|------|--------|
| `/register` requires caller-supplied `client_id` (not RFC 7591 auto-assign) | Known deviation — follow-up issue |
| `/token` expects JSON body (not RFC 6749 form-encoded) | Known deviation — follow-up issue |
| Auth Mode 3 (PKCE) requires Hermes to support RFC 8414 discovery | Experimental — Hermes 0.23.4 has no browser-redirect flow |
| `orchestrate` block not wired to LangGraph `interrupt()` HITL resume | Follow-up issue |
| `/mcp/jobs` routes not exposed as scoped MCP tools | Follow-up issue — async path currently bypasses MCP scope enforcement |
| herdr detection of Hermes agent state | N/A — herdr is a web UI (herdr.io), not a terminal multiplexer; Rex (primary) and tmux (fallback) are the validated layouts |
| Cloud Tempo observability | Experimental — depends on cloud deployment (#32) |

---

## Reference

- [Demo script](../../scripts/demo_hermes.sh) — automated end-to-end integration demo (Hermes v0.23.4)
- [Hermes MCP Server Config](../../examples/hermes-mcp-server.json) — auth modes, scoping, known deviations
- [Architecture — Hermes Integration](../architecture.md#hermes-agent--gateway-integration-int-01-ad)
- [INT-01 A–D validation evidence](../../examples/hermes-mcp-server.json) — `_versions_tested` block
- [Security notes](../../SECURITY.md)
