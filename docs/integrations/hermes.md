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
  mcp-agent-factory-token:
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
hermes mcp test mcp-agent-factory-token   # connectivity + tools/list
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
BATCH_ID=<batch_id from above>

curl -s http://localhost:8000/mcp/jobs/batch/$BATCH_ID \
  -H "Authorization: Bearer $TOKEN" | jq .
# → {"batch_id":"...","total":3,"done":3,"failed":0,"results":[...]}
```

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

## Component F — Demo layout (herdr)

**Status:** herdr not installed on the validated environment. Plain-terminal layout documented as the supported setup.

**herdr detection test result:** not performed — `herdr` binary not found. Hermes detection support in herdr is unverified.

**Plain-terminal demo layout (supported):**

Open three terminal panes manually:

```
Pane 1 (Hermes):       hermes chat  # or hermes run <prompt>
Pane 2 (gateway logs): docker compose logs -f gateway
Pane 3 (job status):   watch -n 2 'curl -s http://localhost:8000/mcp/jobs/batch/$BATCH_ID \
                          -H "Authorization: Bearer $TOKEN" | jq .'
```

Traces are visible in the browser:
- Jaeger UI: http://localhost:16686
- Grafana: http://localhost:3000

**5-minute demo script:**

```
1. hermes mcp test mcp-agent-factory-token
   → confirms connectivity + tools/list (~7 s)

2. hermes: "call echo with msg hello"
   → tools/call → pane 2 shows gateway log line + OTel span

3. hermes: "call orchestrate"
   → returns -32003 (destructive tool blocked, never executed)
   → pane 2 confirms block log line

4. Submit async batch (from pane 3 or hermes shell tool):
   curl -X POST http://localhost:8000/mcp/jobs/batch \
     -H 'Content-Type: application/json' \
     -d '{"tasks":[{"method":"agents/analyze","params":{"pdf_path":"/app/data/samples/finance_q3_2024.pdf","query":"KPIs"}}]}'
   Poll: curl http://localhost:8000/mcp/jobs/batch/$BATCH_ID
   → pane 3 shows completion

5. Open http://localhost:16686 → find service "mcp-agent-factory"
   → inspect span chain for the tool call in step 2
```

This script runs in a plain terminal. herdr changes only the layout; the demo is not dependent on it.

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
| herdr detection of Hermes agent state | Unverified — herdr not installed in validated environment |
| Cloud Tempo observability | Experimental — depends on cloud deployment (#32) |

---

## Reference

- [Demo script](../../scripts/demo_hermes.sh) — automated end-to-end integration demo (Hermes v0.23.4)
- [Hermes MCP Server Config](../../examples/hermes-mcp-server.json) — auth modes, scoping, known deviations
- [Architecture — Hermes Integration](../architecture.md#hermes-agent--gateway-integration-int-01-ad)
- [INT-01 A–D validation evidence](../../examples/hermes-mcp-server.json) — `_versions_tested` block
- [Security notes](../../SECURITY.md)
