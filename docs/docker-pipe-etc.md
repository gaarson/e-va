# E-VA Agent — Docker, Pipe Mode & Architecture Reference
> **Version:** 2.2 | **Last Updated:** 2025-07-15
> **Scope:** Docker infrastructure, pipe mode protocol, HTTP status server, configuration reference, custom agents.
---
## 1. ARCHITECTURE OVERVIEW
### 1.1 System Components
```
┌─────────────────────────────────────────────────────────────────────┐
│                        E-VA AGENT SYSTEM                            │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  ┌──────────────┐    ┌──────────────────┐    ┌──────────────────┐  │
│  │   LLM API    │◄──►│  agent/turn.lua  │───►│ command_executor │  │
│  │ (OpenAI-compat)│  │  (main loop)     │    │   (tool dispatch)│  │
│  └──────────────┘    └────────┬─────────┘    └──────────────────┘  │
│                               │                                     │
│                    ┌──────────┴──────────┐                          │
│                    │                     │                          │
│           ┌────────▼────────┐   ┌────────▼────────┐                │
│           │ context/        │   │ tools/          │                │
│           │ (ContextFlow,   │   │ (read_file,     │                │
│           │  builder,       │   │  search, shell, │                │
│           │  optimizer)     │   │  patch, etc.)   │                │
│           └─────────────────┘   └─────────────────┘                │
│                                                                     │
│  ┌──────────────────┐  ┌──────────────────┐  ┌──────────────────┐  │
│  │ agent/pipeline.lua│  │ status_server.lua│  │ multi_stage_     │  │
│  │ (stage mgmt,     │  │ (HTTP API,       │  │ executor/        │  │
│  │  handoff, loop)  │  │  cooperative)    │  │ (episode runner) │  │
│  └──────────────────┘  └──────────────────┘  └──────────────────┘  │
│                                                                     │
│  ┌──────────────────┐  ┌──────────────────┐  ┌──────────────────┐  │
│  │ ui/              │  │ agent/custom_    │  │ agent/custom_    │  │
│  │ (CLI, pipe,      │  │ tools.lua        │  │ commands.lua     │  │
│  │  interrupt,      │  │ (user-defined    │  │ (slash-command   │  │
│  │  pipeline_ui)    │  │  tool loading)   │  │  loader, §6.8)   │  │
│  └──────────────────┘  └──────────────────┘  └──────────────────┘  │
│                                                                     │
│  ┌─────────────────────────────────────────────────────────────┐   │
│  │ Docker Layer: cage (Wayland) + ipc_mcp.c (FIFO bridge)      │   │
│  └─────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────┘
```
### 1.2 Key Modules
| Module | File(s) | Purpose |
|--------|---------|---------|
| Bootstrap | `agent/bootstrap.lua` (145 lines) | Alternative startup mode via `--bootstrap` flag |
| CLI | `agent/cli.lua` (72 lines) | Argument parsing, agent selection |
| Config (base) | `config.lua` (440 lines) | Base config, `resolve_security_mode()`, `.env` resolution helper |
| Config loader | `agent/config.lua` (68 lines) | Merges base + `.e-va-conf/config.lua`, applies `AGENT_DEFAULTS`, injects fallback `PIPELINE` when empty, applies env overrides |
| Turn Engine | `agent/turn.lua` | Single LLM turn: context build → request → retry → dispatch |
| Pipeline | `agent/pipeline.lua` | Multi-stage orchestration, handoff, loop-back |
| Task (Pipe) | `agent/task.lua` | Pipe mode state machine |
| Command Executor | `command_executor.lua` | Tool dispatch, circuit breaker |
| Status Server | `status_server.lua` | HTTP API (cooperative coroutine model) |
| Context Flow | `context/` dir | ContextFlow class, builder, optimizer |
| Custom Tools | `agent/custom_tools.lua` (29 lines) | Loads user-defined tools from `.e-va-conf/` |
| Custom Commands | `agent/custom_commands.lua` | Loads `.e-va-conf/custom_commands.lua` slash commands (§6.8) |
| Tool Registry | `tool_registry.lua` | Single matcher driving `[MS]` tags, routing and lazy docs; registers built-ins + MCP + custom tools |
| Command Layer | `command_registry.lua`, `command_syntax.lua`, `command_executor.lua` | Slash-command registry, command-block parsing/validation, tool dispatch + circuit breaker |
| Agent Internals | `agent/dispatch.lua`, `agent/recovery.lua`, `agent/state.lua`, `agent/stage_call.lua`, `agent/finalize.lua` | Turn dispatch, recovery strategies, state snapshots, stage transitions, finalization |
| LLM Handler | `llm_handler/` | request / stream / cqueues / dedup |
| Utils | `utils/` | config, diff, directory, encoding, file_io, images, strings, staleness |
| Patch Core | `patcher_core.c` → `patcher_core.so` | C-level patch primitives + SIGINT handling |
| LLM Providers | `llm_providers.lua` | Provider abstraction layer |
| Multi-Stage | `multi_stage_executor/`, `agent/multi_stage.lua`, `agent/ms_router.lua` | Episode runner v2/v3: manifest.ms contract, KV-stable prefix+tail, read-only autopilot, MCP observations, crystallized summaries |
---
## 2. DOCKER INFRASTRUCTURE
### 2.1 Dockerfile.base (Main Image)
**File:** `docker/Dockerfile.base` (75 lines, single-stage)
```
FROM debian:unstable-slim
├── STOPSIGNAL SIGQUIT, SHELL ["/bin/bash", "-c"]
├── Install: tini, gosu, git, curl, lua5.4, gcc, make, luarocks,
│            ripgrep, ffmpeg, imagemagick, libssl-dev, libcrypt-dev,
│            sudo, wget, dnsutils, m4
├── Lua modules (27): basexx, binaryheap, busted, compat53, cqueues,
│   datafile, dkjson, fifo, http, inspect, json-lua, lpeg,
│   lpeg_patterns, lua-cjson, lua-term, lua_cliargs, luacov,
│   luafilesystem, luaossl, luassert, luasocket, luasystem,
│   mediator_lua, penlight, say, luaposix
│   (mediator_lua comes from luarocks here; the git-clone variant is commented out)
├── COPY . /opt/e-va && WORKDIR /opt/e-va
├── RUN make (compiles patcher_core.so and ipc_mcp.so — NOT cage)
├── ENV AGENT_HOME=/opt/e-va, PROJECT_ROOT=/workspace, EVA_STATUS_PORT=8080
├── Create: agentuser (system-assigned UID, typically 1000), /workspace dir
├── COPY docker/init.sh → /opt/e-va/init.sh
├── WORKDIR /workspace
├── ENTRYPOINT ["/usr/bin/tini", "--", "/opt/e-va/init.sh"]
└── CMD ["--pipe", "."]
```
**Key ENV variables set in image:**
- `AGENT_HOME=/opt/e-va`
- `PROJECT_ROOT=/workspace`
- `EVA_STATUS_PORT=8080`
- `LUA_PATH` / `LUA_CPATH` → `/opt/e-va/lua_modules/...`

> **⚠️ Incomplete search path:** the image's `LUA_PATH` / `LUA_CPATH` point ONLY at
> `/opt/e-va/lua_modules/share/lua/5.4/?.lua` and `/opt/e-va/lua_modules/lib/lua/5.4/?.so` —
> there are no per-module directories. The runtime relies on `scripts/luapath.sh` (used by
> `run_tests.sh`) to build the full search path. Running `lua` directly without sourcing it will
> fail to resolve most modules.
### 2.2 Dockerfile.test (Test Image)
**File:** `docker/Dockerfile.test` (~60 lines)
A **standalone** image: `FROM debian:unstable-slim`, NOT derived from `e-va-base`. It installs the
same apt packages and the same luarocks set as the base image (including a git-clone of
`mediator_lua` v1.1.2-0), runs `make 2>/dev/null || true`, and ends with
`CMD ["bash", "/opt/e-va/run_tests.sh"]`.
Its `LUA_PATH` / `LUA_CPATH` differ from the base image: they enumerate `/opt/e-va/?.lua` plus
`tools/`, `agent/`, `context_compressor/`, `utils/`, `multi_stage_executor/` and `patcher/`, plus
`lua_modules`. Note that `context_compressor/` and `patcher/` are **stale entries** — those
directories do not exist.
There is **no `spec/` directory** anywhere in this repository. Tests live in `__tests__/`
directories beside each module (`agent/__tests__`, `context/__tests__`, `tools/__tests__`, …) and
are discovered by `run_tests.sh` via `find . -name "*.lua" -path "*/__tests*/*.lua"`.
**Canonical entry point — `./run_tests.sh`:** loads `.env`, exports placeholder `LLM_*` variables,
sources `scripts/luapath.sh` (`luapath_export tests ...`), resets luacov stats, accepts
`--coverage` / `--no-coverage` plus positional selectors (a test file path OR a module-name filter;
the reserved selector `root` targets top-level specs), runs `busted` with
`LUA_INIT=dofile(test_shim.lua)`, then generates the coverage report.
### 2.3 Other Dockerfiles
| File | Purpose |
|------|---------|
| `Dockerfile.browser` | `FROM e-va-base:latest` (layered on the built base image). Installs nodejs/npm + Chrome libs, downloads the `google-chrome-stable` .deb, replaces `/usr/bin/google-chrome-stable` with a wrapper forcing `--no-sandbox --disable-setuid-sandbox --disable-dev-shm-usage`, installs `chrome-devtools-mcp@latest` globally, sets `ENV EVA_MODULE_BROWSER=1` and `CHROME_PATH`. Exposes CDP on 9222. |
| `Dockerfile.desktop` | Multi-stage: `FROM debian:unstable-slim AS gui-builder`, then `FROM e-va-browser:latest`; ends with `EXPOSE 5900 9222 8080`. |
### 2.4 docker-compose.sandbox.yml
**File:** `docker/docker-compose.sandbox.yml`
```yaml
services:
  eva-sandbox:
    image: e-va-base
    build:
      context: ..
      dockerfile: docker/Dockerfile.base
    container_name: eva-sandbox
    volumes:
      - ./docker/sandbox-workspace:/workspace
      - ${ENV_FILE:-../.env}:/opt/e-va/.env:ro
    environment:
      - LLM_API_KEY=${LLM_API_KEY:-}
      - LLM_BASE_URL=${LLM_BASE_URL:-http://localhost:8000/v1/chat/completions}
      - LLM_MODEL=${LLM_MODEL:-local_model}
      - EVA_STATUS_PORT=${EVA_STATUS_PORT:-8080}
    deploy:
      resources:
        limits:
          memory: 4G
          cpus: '2'
    healthcheck:
      test: ["CMD-SHELL", "test -x /opt/e-va/e-va && test -f /opt/e-va/agent.lua && test -x /usr/bin/google-chrome-stable || exit 1"]
      interval: 30s
      timeout: 5s
      start_period: 5s
      retries: 3
    stdin_open: true
    tty: true
    command: ["--pipe", "."]
```
**Notes:**
- No explicit `network_mode` — uses default bridge.
- No port mapping for status server (access via `docker exec` or add `-p` manually).
- `.env` file mounted read-only into container for LLM credentials.
- Healthcheck requires Chrome (for browser module); will fail on base image without it.
### 2.5 Init System
**Active init:** `docker/init.sh` (copied into image, runs as ENTRYPOINT wrapper)
```bash
# docker/init.sh flow (112 lines):
1. Startup banner; logs EVA_MODULE_DESKTOP / EVA_MODULE_BROWSER to stderr
2. chown -R agentuser /workspace; creates /workspace/.e-va-conf
3. TASK CAPTURE — three branches, in priority order:
   a) /tmp/eva_task_input non-empty (host-mounted task file used by sandbox_run.sh)
      → copy to /tmp/eva_stdin, EVA_TASK_SOURCE=file
   b) else stdin is not a TTY → cat > /tmp/eva_stdin, EVA_TASK_SOURCE=stdin
   c) else → touch /tmp/eva_stdin, EVA_TASK_SOURCE=tty
4. Source $AGENT_HOME/.env under `set -a`
5. XDG_RUNTIME_DIR=/tmp/xdg (mkdir + chmod 700)
6. Optional modules:
   - DESKTOP starts ONLY if EVA_MODULE_DESKTOP=1 AND /dev/dri/renderD* exists
     (GPU passthrough required): cage -x &, sleep 3, WAYLAND_DISPLAY=wayland-0,
     optional Chrome inside the GUI, then wayvnc -a 0.0.0.0:5900 &
   - else if EVA_MODULE_BROWSER=1 → headless Chrome with CDP on 9222
7. Re-quote "$@" into EV_ARGS via printf %q
8. KEEPALIVE MODE (undocumented): if EVA_KEEPALIVE_CMD is set,
   exec gosu agentuser bash -c "exec $EVA_KEEPALIVE_CMD" INSTEAD of launching the agent —
   for orchestrators that set up the container and then `docker exec` the agent separately
9. Drop privileges via gosu agentuser, re-export PATH / XDG_RUNTIME_DIR /
   WAYLAND_DISPLAY / EVA_TASK_SOURCE, and exec /opt/e-va/e-va "$@" < /tmp/eva_stdin
   only when that file is non-empty
```
> **⚠️ Stdin Capture:** The init script buffers ALL stdin into a file before launching the agent.
> This means `docker run -i` with piped input delivers the entire payload at once.
> True interactive pipe (line-by-line) is NOT supported through `docker run -i`.
> For interactive sessions, use `docker exec -it eva-sandbox` after container start.
**Legacy init:** Root `init.sh` (uses `chromeuser`, `su`, `timeout 5 cat`). NOT used in Docker builds. Kept for local development only.

> **📍 Where to place `.e-va-conf` in Docker:**
> The agent resolves config from `$PROJECT_ROOT/.e-va-conf/` which is `/workspace/.e-va-conf/` in Docker.
> Mount your project (containing `.e-va-conf/`) into `/workspace`:
> ```bash
> docker run -v /path/to/your/project:/workspace e-va-base
> ```
> The agent code itself lives in `/opt/e-va` (read-only for agentuser). Your working code goes in `/workspace`.
### 2.6 .dockerignore
Actual exclusions: `luacov.report.out`, `luacov.stats.out`, `*.patch`, `test_api.sh`,
`test_file.lua`, `api_tester.lua`, `logs/`, `spec/`, `examples/`, `.git/`, `.e-va-conf/`,
`lua_modules/`, `.env`, `.env.local`, `*.key`, `*.pem`, `secrets/`.
> `spec/` is listed even though that directory does not exist — a harmless leftover.
---
## 3. PIPE MODE PROTOCOL
### 3.1 Overview
Pipe mode (`agent/task.lua`) provides a non-interactive I/O protocol for external orchestrators (e.g., CI systems, IDE plugins). Communication is via stdin/stdout with structured markers.
**Activation:** `e-va --pipe`
### 3.2 Execution Model
Pipe mode is a **blocking stdin loop** (not a formal state machine). Each input line triggers a full pipeline execution:
```
┌─────────────────────────────────────────────────────────────┐
│  run_pipe_mode()                                            │
│                                                             │
│  print "=== PIPE MODE START ==="                            │
│  loop:                                                      │
│    read_line("> ")                                         │
│    ├─ EOF / "quit" / "exit" → print EXIT, break            │
│    ├─ "=== MULTI-LINE START ===" → collect until END        │
│    │   └─ submit as task                                    │
│    ├─ "/<command>" → parse & dispatch                       │
│    │   ├─ /messages, /status, /help → respond inline       │
│    │   ├─ /exit, /quit → print EXIT, break                  │
│    │   └─ /go, /back, /mode → warning (not in pipe mode)   │
│    └─ plain text → submit as task                           │
│                                                             │
│  Each task submission:                                      │
│    print "=== RESPONSE START ==="                           │
│    setup_and_run_task() → full pipeline execution           │
│    print "=== RESPONSE END ==="                             │
│    io.flush()                                               │
└─────────────────────────────────────────────────────────────┘
```
**Key behavior:** Each input triggers `setup_and_run_task()` which resets context, builds initial state (file tree, README, docs), and runs the full pipeline. The agent auto-loops internally (executing tools) until it emits `PIPELINE_NEXT_STAGE` or exhausts turns, then returns control to the stdin loop.

**Automatic conversions on `--pipe` activation** (in `agent/init.lua`):
- All pipeline stages with `mode = "interactive"` are **automatically converted to `mode = "pipe"`** — the agent will never wait for user input between turns.
- The security policy is set from `PIPELINE_SETTINGS.SHELL_SECURITY` (default: `"auto_approve"`). This is a **global policy**: it governs every confirmation gate (shell tool, manifest HITL, session restore) in **both interactive terminal runs and non-TTY runs** (pipe mode, CI, docker) — not only pipe mode. With the default `"auto_approve"`, no confirmation prompt appears anywhere, so all shell commands execute without asking; `"prompt"` asks the user when a TTY exists and fails closed (denies) when there is none; `"auto_deny"` blocks everywhere.
- Status server is updated to reflect pipe mode state.
#### Security policy configuration and precedence
The global security policy (`PIPELINE_SETTINGS.SHELL_SECURITY`) is resolved once at startup by `config.lua` (`M.resolve_security_mode`).
**Valid values:**
| Value | Behavior |
|-------|----------|
| `auto_approve` | No confirmation prompt anywhere; all shell commands execute without asking. |
| `prompt` | Asks the user when a TTY exists; **fails closed (denies)** when there is none. |
| `auto_deny` | Blocks every confirmation gate, everywhere. |
**Precedence (highest wins):**
1. `EVA_SECURITY_MODE` environment variable.
2. `EVA_NON_TTY_MODE` environment variable (legacy name, kept for backwards compatibility).
3. The `config.lua` default of `auto_approve`.
Both variables are read through `config.lua`'s `resolve_env` helper, so they can also be supplied via a `.env` file (searched in `$ENV_PATH`, `$AGENT_HOME/.env`, `$PROJECT_ROOT/.env`, or `./.env`). Surrounding whitespace is trimmed. An **invalid value falls back to `auto_approve`** rather than failing the run — check the `[SECURITY] Security policy: ...` startup log line to confirm which mode actually took effect.
The policy is applied once in `agent/init.lua` step 5.5, **before** pipe-mode handling and before session restoration, so it governs **both interactive TTY runs and non-TTY runs** (pipe / CI / docker). Because `"prompt"` fails closed when no TTY exists, a pipe or CI run can never block reading stdin.
### 3.3 I/O Markers
| Marker | Direction | Purpose |
|--------|-----------|---------|
| `=== PIPE MODE START ===` | stdout | Signals pipe mode is active |
| `=== RESPONSE START ===` | stdout | Beginning of agent response |
| `=== RESPONSE END ===` | stdout | End of agent response |
| `=== PIPE MODE EXIT ===` | stdout | Pipe mode terminating |
### 3.4 Slash Commands (Pipe Mode)
| Command | Action |
|---------|--------|
| `/go` | Advance to next pipeline stage |
| `/back` | Go to previous pipeline stage |
| `/mode <stage>` | Switch to named stage (not available in pipe mode) |
| `/status` | Print pipe mode status (static message in pipe mode; full turn/stage info in interactive mode) |
| `/messages` | Dump conversation history |
| `/help` | Show available commands. Output now also lists registered user-defined commands via `command_parser.get_help_text()` (falls back to the static `HELP_TEXT`). |
| *(custom)* | Any command registered by `.e-va-conf/custom_commands.lua` (§6.8). Parsed into the `CUSTOM_COMMAND` action and dispatched via `require("agent.pipeline").run_custom_command`, giving pipe mode parity with interactive runs. |
| *(internal)* | `ERROR` — not typed by the user; emitted when parsing/validation fails. `agent/task.lua` simply prints `cmd.message`. |
| `/discard` | ⚠️ **Not functional in pipe mode.** Falls through to the generic handler and is submitted as a plain text task instruction. Only meaningful in interactive mode. |
| `/exit` or `/quit` | Terminate pipe mode |
> **Note:** In pipe mode, `/go`, `/back`, and `/mode` are recognized but produce a warning: "Not available in pipe mode." They are functional only in interactive (HITL) pipeline sessions.

**Task bootstrap:** every submission goes through `setup_and_run_task()`, which auto-loads `README.md`
plus **every root-level `UPPERCASE.MD` file** (each one pinned in the knowledge base) and prefixes the
first message with `TASK: `.
### 3.5 Multi-line Input Protocol
Multi-line tasks are submitted using explicit markers:
```
=== MULTI-LINE START ===
line one of the task
line two of the task
=== MULTI-LINE END ===
```
All lines between `=== MULTI-LINE START ===` and `=== MULTI-LINE END ===` are joined with newlines and submitted as a single task instruction. The agent responds with `=== RESPONSE START ===` ... `=== RESPONSE END ===` as usual.
### 3.6 Termination Signals
- `quit` / `exit` as standalone input
- EOF on stdin
- `/abort` command
All trigger graceful shutdown: `=== PIPE MODE EXIT ===` → state cleanup → process exit.
### 3.7 Signal Handling
- `_signal_handler` in `agent/init.lua` is defined but **never invoked** (pure Lua cannot register signal handlers without a C helper). It exists as documentation of intent.
- Actual SIGINT handling is done by `patcher_core.setup_sigint()` which sets a flag checked between turns.
- Docker uses `STOPSIGNAL SIGQUIT` → tini forwards to child → clean Lua shutdown.
- On any exit path (including crash), `os.exit` is overridden in `agent/init.lua` to flush JSON logs, stop the status server, and print a crash report.
---
## 4. HTTP STATUS SERVER
### 4.1 Architecture
**File:** `status_server.lua` (267 lines)
**Model:** Cooperative coroutine. The server binds a TCP port on startup. An internal `_server_loop()` coroutine handles connections with 10ms accept timeout. The coroutine is driven by `M.poll()`, which is called from **four** sites rather than only the pipeline loop: `agent/pipeline.lua` (two call sites), `agent/stage_call.lua`, `agent/multi_stage.lua`, plus `ui/status.lua`.

**Port selection:** `M.start(port)` tries the requested port and then **walks forward through `port + 10`** (8080–8090 by default) before giving up and continuing without a server. See the warning in §4.5.
```
poll() call site (pipeline.lua loop, per turn iteration):
    │
    ├── status_server.poll()
    │     ├── server:settimeout(1ms, "t")
    │     ├── client = server:accept()   ← non-blocking
    │     ├── if client: read request → handle → respond → close
    │     └── (no-op on timeout)
    │
    └── ... LLM turn execution ...
```
> **Note:** A background coroutine (`M._thread`) is also created in `start()` but is **not** driven by `poll()`. The effective serving path is the synchronous `poll()` call from the pipeline loop. This means HTTP responses have up to 1 turn-latency (the server only checks for connections between agent turns).
### 4.2 Endpoints
| Method | Path | Response | Description |
|--------|------|----------|-------------|
| GET | `/health` | `{"status":"ok"}` | Liveness probe |
| GET | `/status` | Full state JSON | Current agent, turn, stage, state, uptime |
| POST | `/cancel` | `{"status":"cancel_requested"}` | Request graceful cancellation |
| GET | `/logs?n=N` | `{"logs":[...],"count":N}` | Last N log entries (default 50) |
### 4.3 State JSON Structure (`/status`)
```json
{
  "agent_name": "ARCHITECT",
  "current_turn": 12,
  "current_stage": "REVIEW_AND_CHAT",
  "stage_index": 1,
  "total_stages": 2,
  "state": "running"
}
```
**Valid states:** `running`, `idle`, `finished`, `aborted`
### 4.4 State Persistence
The agent persists session state to a JSON file for crash recovery:
| File | Path | Purpose |
|------|------|---------|
| Primary state | `<PROJECT_ROOT>/.e-va-conf/.state.json` | Full context snapshot (history, KB, pinned files) |
| Backup state | `<PROJECT_ROOT>/.e-va-conf/.state.json.bak` | Previous snapshot (auto-created on save) |
**Behavior:**
- State is saved after every agent turn (atomic write: tmp → rename).
- On startup, if a valid state file exists, the agent prompts for session restore (interactive mode only; pipe mode skips this).
- If primary state is corrupted, falls back to `.bak`.
- The restore prompt goes through `ui.security_prompt.confirm_session_restore()`, so it is governed by the **same global policy** as every other gate (§3.2): refused under `auto_deny`, and fails closed under `prompt` when no TTY exists.
- `cleanup_state()` removes `.state.json`, its `.tmp` and its `.bak`.
- Cancel requests are handled exclusively via `POST /cancel` HTTP endpoint (no file-based cancel mechanism exists).
### 4.5 Network Configuration
**Default:** Standard Docker bridge network (no explicit `network_mode` in compose).
To expose the status server port, add port mapping manually:
```bash
docker run -p 8080:8080 e-va-base
```
Or via compose: add `ports: ["8080:8080"]` to the service.

> **⚠️ Port drift:** because `M.start()` walks forward through `port + 10` (§4.1), a fixed host mapping
> such as `-p 8080:8080` can silently target the wrong container port when 8080 is already taken inside
> the container. Pin `EVA_STATUS_PORT` and verify the bound port from `/status` or the startup log.
The container reaches the host LLM server via `LLM_BASE_URL` env var (default: `http://localhost:8000/v1/chat/completions`). For Docker, use `host.docker.internal` or the Docker bridge gateway IP.
### 4.6 Additional Interfaces (Browser/Desktop Modules)
| Service | Port | Protocol | Module |
|---------|------|----------|--------|
| Chrome CDP | 9222 | WebSocket | `Dockerfile.browser` |
| VNC | 5900 | RFB | `Dockerfile.browser` / `Dockerfile.desktop` |
---
## 5. CONFIGURATION REFERENCE
### 5.1 Config Loading Order
```
1. config.lua (base, in repo)
2. .e-va-conf/config.lua (project-specific, overrides base)
3. Environment variables (highest priority for specific keys)
```
Merge is **deep** (recursive) via `utils.deep_merge()` — you can override individual fields of any nested table without replacing the entire structure. `.e-va-conf/config.lua` must return a table — either directly (`return { ... }`) or via a module with a `get()` function (`local M = {}; function M.get() return { ... } end; return M`).
After merge, environment variables (`LLM_API_KEY`, `LLM_BASE_URL`, `LLM_MODEL`) are applied as **highest-priority overrides** to all agents and `AGENT_DEFAULTS`.
### 5.2 LIMITS
All values below are the **actual defaults in `config.lua`** (`cfg.LIMITS`), not illustrative numbers.
| Parameter | Value | Description |
|-----------|-------|-------------|
| `MAX_CONTEXT` | 150000 | Maximum context window tokens |
| `RESERVED_OUTPUT` | 5000 | Tokens reserved for model output |
| `SYSTEM_PROMPT_ESTIMATE` | 6000 | Estimated system prompt size |
| `MEMORY_RATIO` | 0.8 | Fraction of MAX_CONTEXT available for conversation |
| `CHARS_PER_TOKEN` | 3.5 | Approximation for byte→token conversion |
| `MCP_MAX_OUTPUT_TOKENS` | 16000 | Max tokens from MCP tool responses |
| `SHELL_TIMEOUT` | 60 | Shell command timeout (seconds) |
| `MCP_READ_TIMEOUT` | 30 | MCP IPC read timeout (seconds) — **not** part of `cfg.LIMITS`; consumed by the MCP/FIFO layer with its own default |
| `MS_EPISODE_MAX_SECONDS` | 300 | Wall-clock cap per ro/mixed episode |

#### Top-level keys set outside `LIMITS`
These live directly on the config table and are easy to miss when grepping only `LIMITS`:
| Parameter | Default | Description |
|-----------|---------|-------------|
| `PROJECT_ROOT` | `os.getenv("PROJECT_ROOT") or "."` | Root used to resolve `.e-va-conf/`, state file, workspace paths |
| `TEST_COMMAND` | `./run_tests.sh` | Advertised in the ENVIRONMENT section **only if the path exists**; override via `E_VA_TEST_COMMAND` |
| `ENV_TTL_SECONDS` | 60 | TTL for recomputing volatile facts (git branch / dirty count); also capped at one recompute per turn; override via `E_VA_ENV_TTL` |
| `MCP_SERVERS` | `{}` | Server name → command line map (Docker/browser example is commented out in `config.lua`) |
| `PICTURES_DIR` | `.e-va-conf/pictures` | Directory scanned for images attached to each turn (auto-created) |
| `CREATE_BACKUPS` | `false` | When true, `patch` writes a `.bak` backup next to the edited file |
| `ALLOW_EXISTING_FILE_OVERWRITE` | `false` | Multi-stage overwrite guard: refuses `create_file` on an existing path unless enabled |
| `EPISODE_GROUPS` | MSV6 | Named tool groups used to scope episodes; `research = { search, read_file, read_chunk, outline }` |
### 5.3 CONTEXT_FLOW
#### storage
| Parameter | Value | Description |
|-----------|-------|-------------|
| `max_history_messages` | 100 | Max messages in conversation history |
| `max_history_tokens` | 50000 | Token budget for history |
| `include_pinned_in_recency` | true | Pinned files count toward recency block |
#### context_injection
| Parameter | Value | Description |
|-----------|-------|-------------|
| `mode` | `"append_to_last_user"` | How file context is injected |
| `recency_block_enabled` | true | Enable recent-files block |
| `search_digest_enabled` | true | Enable search results digest |
| `max_recency_tokens` | 20000 | Token budget for recency block |
| `max_search_digest_tokens` | 20000 | Token budget for search digest |
#### compression
| Parameter | Value | Description |
|-----------|-------|-------------|
| `max_tool_output_bytes` | 131072 | Max bytes (128KB) for a single tool output before truncation |
#### command_flow
| Parameter | Value | Description |
|-----------|-------|-------------|
| `max_retries` | 3 | Retry count for malformed commands |
| `tool_syntax_guard` | true | Enable the tool-syntax guard |
| `max_syntax_retries` | 3 | Retries allowed by the syntax guard |
| `syntax_reinject_manifest` | false | `true` = re-inject the full manifest even on the 1st attempt |
| `syntax_guard_ignore_code_fences` | true | Ignore ```lua / ```text examples inside prose |
| `auto_squash_on_mutation` | true | Squash history after file mutations |
| `continuation_prompt` | `"ok"` | Prompt injected on continuation. **Must stay in sync** with `context/config.lua` `DEFAULT_CONFIG.command_flow.continuation_prompt` — `agent/recovery.lua` reads the RAW UNMERGED config, so a missing key here silently changes the prompt |
| `dedup_exceptions` | see below | Tools exempt from deduplication |
**dedup_exceptions:** `task_complete*`, `delegate_plan*`, `shell*`, `mcp_browser_*`, `search*`, `read_file*`, `read_chunk*`
Patterns ending in `*` are prefix wildcards (`mcp_browser_*` covers `mcp_browser_go_to`, `mcp_browser_click`, …).
#### token_estimation
Mirrors the `LIMITS` values above but is stored separately under `CONTEXT_FLOW`:
| Parameter | Value | Description |
|-----------|-------|-------------|
| `chars_per_token` | 3.5 | Byte→token divisor |
| `system_prompt_estimate` | 6000 | System prompt token estimate |
| `reserved_output` | 5000 | Output reservation |
#### model_profiles
Per-model-type overrides, selected by the agent's `is_reasoning` flag:
```lua
model_profiles = {
    reasoning = {
        context_injection = { mode = "separate_message" },
        command_flow = { max_retries = 5 },
        storage = { squash_threshold_tokens = 90000 }
    },
    coding = {
        context_injection = { mode = "append_to_last_user", max_recency_tokens = 50000 },
        command_flow = { auto_squash_on_mutation = true },
        storage = { max_history_tokens = 40000 }
    }
}
```
There is no `strict_parsing` and no `reinforcement_interval` key anywhere in the codebase — do not add them expecting an effect.
> **⚠️ CFG-PRECEDENCE TRAP:** `context/context_flow.lua` builds the effective config as
> `utils.deep_merge(M.DEFAULT_CONFIG, flow_config or {})`, where `M.DEFAULT_CONFIG` comes from
> `context/config.lua` and `flow_config` is `cfg.CONTEXT_FLOW` from **this** file. Therefore
> **`config.lua` WINS on every overlapping key**: editing a value in `context/config.lua` has **no
> effect** for any key repeated in `cfg.CONTEXT_FLOW`. Known divergent keys include
> `storage.max_history_messages` (100 vs 200), `model_profiles.coding.max_recency_tokens`
> (50000 vs 6000) and `model_profiles.coding.storage.max_history_tokens` (40000 vs 120000).
> Changing a number in `config.lua` changes runtime behaviour — do not "reconcile" the two files casually.
### 5.4 PIPELINE_SETTINGS
| Parameter | Value | Description |
|-----------|-------|-------------|
| `MAX_TURNS` | 420 | Hard limit on total turns across all stages |
| `ABORT_ON_FATAL` | true | Exit immediately on fatal error |
| `CONTEXT_INJECTION_MODE` | `"separate_message"` | **DEPRECATED / INERT** — no code reads this key. The effective injection mode is `CONTEXT_FLOW.context_injection.mode`. Kept only for backward compatibility |
| `SHELL_SECURITY` | `M.resolve_security_mode()` → `"auto_approve"` | Global policy for ALL confirmation gates (shell tool, manifest HITL, session restore), in both TTY and non-TTY runs. Overridden by `EVA_SECURITY_MODE`, then legacy `EVA_NON_TTY_MODE`; invalid values fall back to `auto_approve`. See §3.2 |
### 5.5 HANDOFF
| Parameter | Value | Description |
|-----------|-------|-------------|
| `enabled` | true | Enable inter-stage handoff |
| `clear_history` | `"smart"` | Strategy: smart/always/never |
| `preserve_task_anchor` | true | Keep original task in context |
| `memo_sections` | 5 sections | What to include in handoff memo |
| `max_memo_tokens` | 12000 | Token budget for handoff memo |
| `pass_knowledge_base` | true | Pass KB files to next agent |
| `pass_pinned_files` | true | Pass pinned files |
| `pass_requested_files` | true | Pass explicitly requested files |
| `pass_recent_tool_outputs` | false | Do NOT pass recent tool outputs |
| `auto_load_plan_files` | true | Auto-load files from execution plan |
| `max_knowledge_base_files` | 100 | Max KB files to transfer |
| `pin_plan_targets` | true | Pin plan target files on receive |
| `max_delegate_file_tokens` | 15000 | Max tokens per auto-loaded file |
| `max_delegate_files` | 15 | Max number of plan targets `delegate_plan` auto-loads |
| `feedback_to_architect` | true | Send completion feedback back |
| `feedback_sections` | 5 sections | What to include in feedback |
| `max_feedback_tokens` | 8192 | Token budget for feedback |
| `lazy_mode` | false | When true, every NON-plan file handed to the next stage becomes a one-line `<handoff_file .../>` stub instead of full content; the receiver pulls bodies on demand via `read_file`. Execution-plan targets are ALWAYS injected in full regardless of this flag |
| `max_handoff_file_size` | 50000 | Byte ceiling above which a file is forced into lazy form even when `lazy_mode` is off (measured against raw character length) |
| `evict_from_kb_after_handoff` | false | Drop a file from the knowledge_base once injected into the next agent's history. Plan targets are never evicted |
**memo_sections:** `execution_plan`, `decisions`, `files_modified`, `remaining_tasks`, `pinned_files`
**feedback_sections:** `tasks_completed`, `tasks_failed`, `errors_encountered`, `plan_deviations`, `recommendations`
### 5.6 CIRCUIT_BREAKER
| Parameter | Value | Description |
|-----------|-------|-------------|
| `enabled` | true | Enable circuit breaker |
| `threshold` | 3 | Consecutive failures before trip |
| `cooldown_turns` | 5 | Turns to wait after reset |
| `warning_message` | true | Print warning on trip |
### 5.7 IMAGE_CONFIG
| Parameter | Value | Description |
|-----------|-------|-------------|
| `max_images_per_turn` | 10 | Max images attached per turn |
| `max_images_base64_bytes` | 4194304 (4MB) | Max total base64 payload |
| `max_image_age_hours` | 168 (7 days) | Ignore older images |
| `max_image_dimension` | 1024 | Resize threshold |
| `compression_quality` | 85 | JPEG quality for compression |
### 5.8 SAMPLERS Presets
Available in base config for agent parameter inheritance (via `utils.deep_merge(BASE_PARAMS, SAMPLERS.X)`):
| Parameter | ANALYTICAL | ENGINEERING |
|-----------|-----------|-------------|
| `max_tokens` | 16384 | 16384 |
| `temperature` | 0.3 | 0.2 |
| `top_p` | 0.95 | 0.80 |
| `top_k` | 20 | 20 |
| `min_p` | 0.0 | 0.0 |
| `thinking_token_budget` | 4096 | 4096 |
| `reasoning_effort` | "low" | "low" |
| `chat_template_kwargs` | `{enable_thinking=true, preserve_thinking=false}` | same |
| `presence_penalty` | 1.5 | 1.5 |
| `repetition_penalty` | 1.0 | 1.0 |
Both presets include `stream = true` from `BASE_PARAMS`.
### 5.9 MCP_OBSERVE (optional)
Per-server post-action observation for mutating MCP episodes:
```lua
MCP_OBSERVE = { browser = { tool = "screenshot", args = "{}" } }
```
The observe tool runs after each mutating MCP action; its text/images are appended to the worker tail. Define in `.e-va-conf/config.lua`.
### 5.10 MCP_POLICY (optional, MSV4)
Per-tool episode policy overrides for servers without annotations:
```lua
MCP_POLICY = {
  browser = {
    navigate = { read_only = true, max_steps = 4 },
    click    = { hitl_on_mutate = true, retry_on_fail = false },
  },
}
```
Fields: `read_only`, `dedup`, `max_steps`, `hitl_on_mutate`, `retry_on_fail`.
Overrides are applied inside `mcp.build_manifest` (single source of truth).
### 5.11 Multi-stage wildcards (MSV4)
`multi_stage_tools` supports exact names, prefix patterns (`mcp_browser_*`) and `*`.
The same matcher (`tool_registry.is_ms_tool`) drives routing, the `[MS]` manifest tag and lazy docs.
### 5.12 Message kinds (MSV4)
History messages may carry `kind="tool"|"engine"`. Task-context selection filters by kind first,
prefix heuristics remain as fallback for legacy snapshots. Kinds survive state snapshots.
### 5.13 Reasoning echo (MSV5)
`CONTEXT_FLOW.context_injection.reasoning_echo = {enabled, max_thoughts, max_chars, max_turn_age}`. Agent thoughts are tagged with the agent name; the echo is injected into the recency block (end of prompt, KV-safe). For multi-stage workers: `multi_stage_reasoning_echo=false` disables thinking in tail; `multi_stage_reasoning_chars` caps the length.

Shipped values differ between the two config files:
| Key | `config.lua` (`cfg.CONTEXT_FLOW`) | `context/config.lua` (`DEFAULT_CONFIG`) |
|-----|-----------------------------------|------------------------------------------|
| `enabled` | `true` | `true` |
| `max_thoughts` | `1` | `1` |
| `max_chars` | `false` — **disables the length cap entirely** | `1500` |
| `max_turn_age` | `3` | `3` |

Because of the CFG-PRECEDENCE rule in §5.3, the `config.lua` value wins: out of the box the echo is
unbounded in length. Set `max_chars` explicitly if you want a cap.
### 5.14 Window quantum (MSV5)
`context_injection.window_quantum` (default 8): the prefix head moves in quanta, not one message per turn. Setting to `1` restores old greedy behavior. Tradeoff: up to Q−1 messages of context are dropped in exchange for stable cache hits across turns.
### 5.15 Mutation domain (MSV5)
`manifest.ms.mutation_domain` — `"disk" | "external" | "none"`. Determines the summary wording after a multi-stage episode (e.g., "APPLIED TO DISK" vs. "EXECUTED EXTERNALLY").
### 5.16 Other MSV5 features
- Unified `classify_result` via registry (pcall-guarded).
- `stream_options.include_usage` + sticky `finish_reason` for accurate token accounting.
- Image send-ack: images are marked as sent only after a real LLM response arrives. Recovery-strategy injections may re-send on the next turn (accepted tradeoff).
- HITL parity: manifest `hitl_on_mutate` gate is enforced in the direct lane and fast-path, not just inside episodes.
- Mid-episode steering: ESC during an episode captures a user correction (TTY-only) and appends it to the tail instead of aborting.
- Recency cap: `max_recency_tokens` is now enforced; oversized recency blocks are truncated with a marker.
- `save_state` is called after each multi-stage episode completes.
---
## 6. CUSTOM AGENTS
### 6.1 Overview
The base `config.lua` ships with two default agents: **ARCHITECT**, **CODER**. These serve as templates and can be overridden or extended in your project's `.e-va-conf/config.lua`. The merge is **deep** (recursive) — you can override individual fields of specific agents without replacing the entire `AGENTS` table. For example, defining only `CODER.params.temperature` in your local config will merge into the base CODER definition while preserving all other fields.
**Default agents in base config:**
| Agent | Role | is_reasoning | Key Tools |
|-------|------|:---:|-----------|
| ARCHITECT | Architecture & delegation | true | read_file, read_chunk, search, explore_tree, shell, delegate_plan, task_complete, outline, pin, unpin, optimize_context |
| CODER | Implementation | false | search, explore_tree, outline, pin, unpin, optimize_context, delegate_plan, patch, create_file, read_file, shell, read_chunk, task_complete |

> **Note:** In the base config CODER already ships with selective multi-stage ENABLED:
> `use_selective_multi_stage = true`, `multi_stage_tools = { "patch", "create_file" }`, and
> `ms_fast_path = true` (a command that already carries a complete valid payload is executed directly
> instead of being regenerated by a worker). No local override is required to get multi-stage
> `patch`/`create_file`; override only to add or remove tools from that set.
**Default pipeline:** `REVIEW_AND_CHAT` (ARCHITECT, `mode = "interactive"`) → `IMPLEMENTATION` (CODER, `mode = "sequential"`).
Under `--pipe` both stages are converted to `mode = "pipe"` automatically (§3.2), so the IMPLEMENTATION stage runs without waiting for input.
### 6.2 Agent Definition Schema
```lua
MY_AGENT = {
    -- Identity
    name = "MY_AGENT",              -- Display name (optional, defaults to key)
    
    -- LLM Connection
    url = "http://localhost:8080/v1/chat/completions",  -- OpenAI-compatible endpoint
    token = "sk-...",               -- API key (or use env var)
    model = "local_model",           -- Model identifier
    
    -- Behavior
    is_reasoning = true,             -- Enables reasoning profile overrides
    prompt_file = "prompts/my_agent.md",  -- System prompt file (relative to .e-va-conf/)
    
    -- Sampling Parameters (override SAMPLERS preset if set)
    params = {
        stream = true,
        temperature = 0.3,
        top_p = 0.95,
        top_k = 60,
        min_p = 0.02,
        max_tokens = 16384,
        -- Reasoning-specific (only if is_reasoning=true):
        thinking_token_budget = 10000,
        reasoning_effort = "high",   -- "low" | "medium" | "high"
        chat_template_kwargs = { enable_thinking = true },
        -- General:
        presence_penalty = 0.0,
        repetition_penalty = 1.0,
    },
    
    -- Tool Access Control
    allowed_tools = {
        "read_file", "read_chunk", "search", "explore_tree",
        "shell", "patch", "create_file", "task_complete"
    },
    
    -- Multi-stage tools (trigger Intent→Generate→Review pipeline)
    multi_stage_tools = {"patch", "create_file"},
    use_selective_multi_stage = true,  -- Only multi-stage for listed tools
    -- Optional MS tuning:
    -- ms_fast_path = true,                  -- valid payloads execute directly
    -- multi_stage_max_iterations = 3,
    -- multi_stage_max_context_chars = 16000,
    -- multi_stage_execution_timeout = 120,
    -- multi_stage_max_tokens_cap = 32768,   -- length-recovery ceiling
}
```
### 6.3 Available Tools Reference
| Tool | Description | Multi-stage? |
|------|-------------|:---:|
| `read_file` | Load full file content into context. Cached after first read (zero-I/O on repeat). | No |
| `read_chunk` | Read specific line range from a file (1-based, inclusive). Loads full file into KB as side-effect. | No |
| `search` | Fast case-insensitive fixed-string search across codebase (RipGrep-based). Results truncated at 4000 chars. | No |
| `explore_tree` | Explore directory tree showing files with line counts. Depth parameter optional. | No |
| `shell` | Execute POSIX shell commands with 60s timeout. Supports interactive sessions for sudo/ssh. Circuit breaker on test/build failures. | No |
| `patch` | Apply SEARCH/REPLACE blocks to modify files in-place. Multi-stage: Intent→Generate→Review. | **Yes** |
| `create_file` | Create or overwrite a file with new content. Multi-stage: Intent→Generate→Review. | **Yes** |
| `delegate_plan` | Delegate execution plan to next agent. Auto-loads up to 15 target files (max 15000 tokens each) and pins them. Triggers PIPELINE_NEXT_STAGE. | **Yes** |
| `task_complete` | Advance execution plan by one step, or signal ALL tasks complete if at last step. | No |
| `outline` | Generate signature-level outline of a file. Detects function/class/struct/interface/type declarations. Best for C, Lua, JS/TS. | No |
| `pin` | Pin a file in knowledge_base so context compression will never evict it. | No |
| `unpin` | Remove pin status from a file, making it eligible for eviction. | No |
| `optimize_context` | Optimize context: remove files from KB, pin/unpin files, update task summary, or summarize history. | No |
| `read_files` | Batch read of several files in one call (cheaper than N × `read_file`). | No |
| `ask_user` | Human-in-the-loop question to the operator. Gated by the global security policy (§3.2): denied under `auto_deny`, fails closed under `prompt` without a TTY. | No |
| `shell_session` | Persistent interactive session backing `shell` interactive mode (sudo/ssh/repl style workflows). | No |
| `update_summary` | Update the running task summary carried across turns and handoffs. | No |
| `mcp_client` | Raw MCP JSON-RPC transport over the FIFO bridge. Exposes `read_timeout` from `LIMITS.MCP_READ_TIMEOUT` (default 30). | No |

Beyond these built-ins the registry also exposes:
| Tool | Description | Multi-stage? |
|------|-------------|:---:|
| `mcp_<server>_<tool>` | Dynamically registered MCP tools bridged over FIFO by `ipc_mcp.so` (e.g. `mcp_browser_navigate`). Names come from `cfg.MCP_SERVERS`. | Per `MCP_POLICY` / annotations |
| `<custom>` | Any tool registered by `.e-va-conf/custom_tools.lua` (§6.7). Must be listed in `allowed_tools`. | No |

Built-in tools are implemented in `tools/*.lua` (`ask_user.lua`, `create_file.lua`, `delegate_plan.lua`,
`explore_tree.lua`, `init.lua`, `mcp_client.lua`, `optimize_context.lua`, `outline.lua`, `patch.lua`,
`pin.lua`, `read_chunk.lua`, `read_file.lua`, `read_files.lua`, `search.lua`, `shell.lua`,
`shell_session.lua`, `task_complete.lua`, `unpin.lua`, `update_summary.lua`, plus `pty_input_probe.py`)
and wired up by `tool_registry.lua` / `command_executor.lua`. User tools come from
`.e-va-conf/custom_tools.lua` (§6.7).

Slash commands (`/help`, `/messages`, …) are NOT tools — they are handled by `command_registry.lua`
and never appear in an agent's `allowed_tools`. See §6.8.
### 6.4 Example: Full `.e-va-conf/config.lua`
```lua
local M = {}
function M.get()
    return {
        AGENTS = {
            ARCHITECT = {
                name = "ARCHITECT",
                is_reasoning = true,
                model = "qwen3-235b",
                url = "http://localhost:8000/v1/chat/completions",  -- or use resolve_env("LLM_BASE_URL", ...)
                token = os.getenv("LLM_API_KEY") or "sk-local",
                prompt_file = "prompts/architect.md",
                allowed_tools = {
                    "read_file", "read_chunk", "search", "explore_tree",
                    "outline", "pin", "unpin", "optimize_context",
                    "delegate_plan", "task_complete"
                },
                multi_stage_tools = {"delegate_plan"},
                use_selective_multi_stage = true,
                params = {
                    stream = true,
                    temperature = 0.1,
                    max_tokens = 16384,
                    thinking_token_budget = 10000,
                    reasoning_effort = "high"
                }
            },
            
            CODER = {
                name = "CODER",
                is_reasoning = false,
                model = "qwen3-coder-480b",
                url = "http://localhost:8000/v1/chat/completions",  -- or use resolve_env("LLM_BASE_URL", ...)
                token = os.getenv("LLM_API_KEY") or "sk-local",
                prompt_file = "prompts/coder.md",
                allowed_tools = {
                    "read_file", "read_chunk", "search", "explore_tree",
                    "shell", "patch", "create_file", "task_complete",
                    "pin", "unpin", "optimize_context"
                },
                multi_stage_tools = {"patch", "create_file"},
                use_selective_multi_stage = true,
                params = {
                    stream = true,
                    temperature = 0.3,
                    max_tokens = 32768
                }
            }
        },
        
        PIPELINE = {
            { stage = "REVIEW_AND_CHAT", agents = {"ARCHITECT"}, mode = "interactive" },
            { stage = "IMPLEMENTATION",   agents = {"CODER"},     mode = "sequential" }
        },
        
        HANDOFF = { enabled = true, clear_history = "smart" }
    }
end
return M
```
> The IMPLEMENTATION stage uses `mode = "sequential"` in the shipped base config; the example above
> mirrors it. Setting `"interactive"` there makes the stage wait for user input between turns when
> run outside pipe mode.
### 6.5 Pipeline Modes
| Mode | Behavior |
|------|----------|
| `interactive` | Agent waits for user input between turns. Supports slash commands. HITL session. |
| `sequential` | Agents run one after another without user input. Each agent runs until it emits a signal. |
| `parallel` | Multiple agents run concurrently via coroutines. First `PIPELINE_NEXT_STAGE` completes the stage. |
### 6.6 CLI Flags for Agent Selection
```bash
# Run specific agent directly (skip pipeline)
e-va --agent CODER
# Bootstrap mode (alternative startup)
e-va --bootstrap
# Pipe mode
e-va --pipe
```
### 6.7 Custom Tools
Custom tools are loaded by `agent/custom_tools.lua` (29 lines) from a **single file**:
`$PROJECT_ROOT/.e-va-conf/custom_tools.lua`. There is no `.e-va-conf/tools/` directory scan — one
chunk, one setup function.

The chunk must **return a function**, which is then called as:
```lua
-- .e-va-conf/custom_tools.lua
return function(registry, utils, Context)
    registry.register("my_tool", {
        description = "Does something custom",
        parameters  = { type = "object", properties = { path = { type = "string" } } },
        func = function(args)
            -- args: parsed arguments from the LLM command
            return "result string"
        end,
    })
end
```
Contract details:
- The file is **optional**. If `loadfile` fails (absent or syntax error) nothing is logged and no tool is registered.
- Registration happens inside a `pcall`; any runtime error is reported via `logger.error("Failed to load custom tools: ...")` and does **not** abort startup.
- A returned value that is not a function is silently ignored.
- Registering a name that collides with a built-in overrides it — use distinct names.
- Add the new name to an agent's `allowed_tools` (and optionally to `dedup_exceptions`) or the model cannot call it.
### 6.8 Custom Slash Commands
User-defined slash commands are loaded by `agent/custom_commands.lua` from
`$PROJECT_ROOT/.e-va-conf/custom_commands.lua` and registered into `command_registry.lua`
(via `registry.register(name, description, usage, handler)`). They are dispatched as the
`CUSTOM_COMMAND` action in `agent/task.lua` and listed by `/help`.

Two accepted shapes of the returned value:
```lua
-- (a) imperative
return function(registry, utils, config, logger)
    registry.register("deploy", "Deploy the build", "/deploy <env>", function(args)
        return "deployed to " .. tostring(args)
    end)
end
```
```lua
-- (b) declarative map (names sorted, so registration order is deterministic)
return {
    deploy = { desc = "Deploy the build", usage = "/deploy <env>", handler = function(args) ... end },
    ping   = function() return "pong" end,   -- bare handler function
}
```
Contract details:
- Absent file is the **normal** case: returns `0` and logs nothing.
- Returns the number of successfully registered commands (a registry returning nothing counts as success; an explicit `false` does not).
- One malformed entry (non-function handler) is skipped with a `[CUSTOM COMMANDS] skipped '<name>'` log line; the rest still load.
- On success an info line is logged: `[CUSTOM COMMANDS] loaded N command(s) from .e-va-conf/custom_commands.lua`.
- Requires `config.PROJECT_ROOT` and a registry exposing `register()`; otherwise `0` is returned.
### 6.9 Stream Handler (TTS / live tap on streamed text)
`agent/stream_handler.lua` wraps the stream token printer **once at startup** so final assistant
TEXT can be tapped while generation continues — primary use is piping sentences to TTS and speaking
live. Loaded by `agent/init.lua` step 4.6 from `$PROJECT_ROOT/.e-va-conf/stream_handler.lua`.

```lua
-- .e-va-conf/stream_handler.lua
return {
    on_start   = function(agent_name) end,
    on_chunk   = function(text, agent_name) end,  -- return false => "I am saturated"
    on_drain   = function(agent_name) return true end,  -- truthy => caught up
    on_finish  = function(agent_name) end,
}
```
Config keys (all under `STREAM_HANDLER`, deep-merged over base config):

| Key | Default | Meaning |
|-----|---------|---------|
| `enabled` | `true` | `false` disables the tap entirely |
| `path` | `.e-va-conf/stream_handler.lua` | Absolute or project-relative handler file |
| `max_wait_seconds` | `30` | Cap on total parked time per printer |
| `poll_interval` | `0.05` | Seconds between `on_drain` polls while parked |

Contract details:
- The file is **optional**; absent means disabled and `utils.stream_token_printer` is left byte-identical.
- **TEXT ONLY.** Reasoning/thinking tokens never reach the handler — it tracks the same `<thinking>` boundaries as `ui/stream.lua`.
- Hooks are **synchronous on the streaming path** and MUST be non-blocking; queue internally and use `on_drain` for backpressure. Sleeping inside a hook stalls the whole stream.
- Every hook call is `pcall`-guarded: a broken handler logs and never crashes the agent. After the cap is exceeded one warning is logged and the tap stays non-blocking forever.
- `on_tool_call` is RESERVED and inert today — defining it changes nothing.
- See `prompts/bootstrapper.md` §9.3 and `agent/__tests__/test_stream_handler.lua` for the full reference.
---
## 7. SECURITY & LIMITATIONS
### 7.1 Security Posture
| Layer | Mechanism | Status |
|-------|-----------|--------|
| Network isolation | Default bridge network | ⚠️ Manual — `docker-compose.sandbox.yml` declares NO port mappings; add `-p` / `ports:` yourself |
| Privilege drop | gosu → agentuser (system-assigned UID, typically 1000) | ✅ Active |
| No new privileges | `security_opt: no-new-privileges:true` | ❌ **NOT configured** — absent from `docker-compose.sandbox.yml`; add it manually if you need it |
| Wayland display (desktop module) | `cage` compositor — a vendored upstream Wayland compositor, NOT a seccomp sandbox (C, 3115 lines across 7 files: `cage.c` 744, `seat.c` 996, `output.c` 426, `xdg_shell.c` 437, `view.c` 217, `xwayland.c` 226, `idle_inhibit_v1.c` 69) | Optional — requires GPU `/dev/dri` passthrough |
| Container boundary | Docker container + gosu privilege drop | ✅ Active — this is the ONLY real isolation present |
| IPC isolation | `ipc_mcp.c` (201 lines) FIFO bridge → `ipc_mcp.so` | ✅ Available |
| Shell circuit breaker | 3 consecutive failures → STOP | ✅ Active |
### 7.2 Known Limitations
| # | Limitation | Severity | Notes |
|---|-----------|----------|-------|
| 1 | Container has internet access via NAT | MEDIUM | Standard Docker bridge behavior. Mitigate with custom iptables if needed. |
| 2 | Status server is cooperative (not async) | LOW | Poll-driven; may have up to 1 turn-latency in response. Adequate for monitoring, not for real-time control. |
| 3 | No TLS on status server | LOW | Bind to localhost or use reverse proxy for production. |
| 4 | Single-process model | LOW | No horizontal scaling. One agent instance per container. |
| 5 | Context window is finite (150K tokens, `LIMITS.MAX_CONTEXT`) | INFO | Managed by context_optimizer with compression/eviction. |
| 6 | Quantized window may drop up to Q-1 messages that formally fit | INFO | Deliberate tradeoff for stable KV-cache hits across turns. Set `window_quantum=1` to disable. |
| 7 | Status server port is not fixed | LOW | Binds `EVA_STATUS_PORT` (default 8080) and walks forward up to 10 attempts (8080–8090); if all are taken it warns and continues without a server. Pin the port if you poll it from outside. |
### 7.3 Loop Protection (current)
`loop_guard.lua` was removed (dead code). Actual protection layers:
1. Command dedup (scoped MS markers, cleared per plan step)
2. Circuit breaker with cooldown decay (direct + MS lanes)
3. Multi-stage iteration/token budgets (PARTIAL/UNFINISHED results)
4. Read-only episode step caps
5. Global MAX_TURNS cap
6. DENIED outcomes are never recorded as executed (MSV4)
7. Invalid-command streak persists across turns (MSV4)
8. Message kinds (`tool`/`engine`) filter task-context selection (MSV4)
9. HITL parity: manifest `hitl_on_mutate` gate enforced in direct lane and fast-path (MSV5)
10. Image send-ack: images marked sent only after real LLM response; recovery may re-send (MSV5)
11. Per-step dedup + circuit breaker inside multi-stage episodes (MSV5)
12. Mid-episode steering: ESC correction appended to tail instead of aborting (MSV5, TTY-only)
---
## 8. QUICK REFERENCE
### 8.1 Running the Agent
```bash
# Build image
docker build -f docker/Dockerfile.base -t e-va-base .
# Run with compose (from docker/ directory)
cd docker && docker compose -f docker-compose.sandbox.yml up
# Run directly (pipe mode, default CMD)
# NOTE: stdin is fully buffered by init.sh — the entire input is delivered at once.
echo "Your task here" | docker run --rm -i 
  -v $(pwd)/.env:/opt/e-va/.env:ro 
  -e LLM_BASE_URL=http://host.docker.internal:8000/v1/chat/completions 
  e-va-base
# Interactive mode (override CMD)
docker run --rm -it e-va-base -- "."
```
### 8.2 Health Check
```bash
curl http://localhost:8080/health
# {"status":"ok"}
curl http://localhost:8080/status
# {"agent_name":"ARCHITECT","current_turn":1,...}
```
### 8.3 Project Structure (Relevant)
```
project-root/
├── .e-va-conf/           # Project-specific config (in .dockerignore; must be mounted into /workspace)
│   ├── config.lua        # Agent definitions, pipeline, overrides
│   ├── custom_tools.lua  # OPTIONAL single-file custom tool loader (§6.7)
│   ├── custom_commands.lua # OPTIONAL single-file slash-command loader (§6.8)
│   ├── pictures/         # Screenshots/images (PICTURES_DIR, auto-created by agent)
│   ├── .state.json       # Session state (auto-created, used for crash recovery)
│   ├── .multi_stage_state*.json # Multi-stage episode checkpoints
│   ├── task.txt          # Host-mounted task input (picked up by init.sh, §2.5)
│   ├── ref_task.txt      # Reference task copy
│   ├── structured.log    # JSON logger output
│   └── shell_audit.log   # Shell command audit trail
├── agent/                # Core agent logic: turn, pipeline, task (pipe), dispatch,
│                         # bootstrap, cli, ms_router, multi_stage, custom_{tools,commands}
├── context/              # ContextFlow: builder, knowledge_base, handoff, feedback,
│                         # images, limits, tokenizer, thoughts, environment
├── llm_handler/          # request/stream/cqueues/dedup
├── multi_stage_executor/ # Multi-stage episode runner (episode, states, parsers, ...)
├── patcher/              # diff/matcher/parser for SEARCH/REPLACE application
├── protocol/             # markers.lua (pipe-mode marker constants)
├── ui/                   # CLI, colors, command_parser, diagnostics, input/
├── scripts/              # luapath.sh helper
├── docker/
│   ├── Dockerfile.base   # Main image
│   ├── Dockerfile.test   # Test image
│   ├── Dockerfile.browser
│   ├── Dockerfile.desktop
│   ├── docker-compose.sandbox.yml
│   ├── init.sh           # Active init script (module detection, gosu)
│   ├── wayvnc/           # VNC support for desktop/browser modules
│   └── cage/             # vendored Wayland compositor source (7 .c files)
├── tools/                # Built-in tool implementations (ask_user, create_file, delegate_plan,
│                         # explore_tree, mcp_client, optimize_context, outline, patch, pin,
│                         # read_chunk, read_file, read_files, search, shell, shell_session,
│                         # task_complete, unpin, update_summary, pty_input_probe.py)
├── utils/                # config, diff, directory, encoding, file_io, images, strings, staleness
├── __tests__/            # Top-level busted specs; per-module suites live in <module>/__tests__/
│                         # (agent/, context/, tools/, ui/, llm_handler/, multi_stage_executor/)
│                         # — NOT spec/
├── command_registry.lua  # Slash-command registry (built-ins + custom)
├── tool_registry.lua     # Tool registry (built-ins + MCP + custom)
├── command_executor.lua  # Tool dispatch, circuit breaker
├── command_syntax.lua    # Command-block parsing/validation
├── context_flow.lua      # Effective CONTEXT_FLOW assembly (deep_merge of context/config.lua)
├── context_optimizer.lua # Compression / eviction heuristics
├── llm_providers.lua     # Provider abstraction layer
├── logger.lua            # Plain logger
├── json_logger.lua       # Structured JSON logger (.e-va-conf/structured.log)
├── status_server.lua     # HTTP API (267 lines)
├── ipc_mcp.c / .so       # FIFO bridge to MCP servers (201 lines)
├── patcher_core.c / .so  # Patch application + SIGINT handling
├── Makefile              # Builds patcher_core.so + ipc_mcp.so; targets: all, check (staleness
│                         # gate), clean
├── config.lua            # Base configuration (440 lines)
├── prompts/              # System prompt files (architect.md, coder.md, ...)
├── run_tests.sh          # Single test-suite entry point (TEST_COMMAND)
├── test_shim.lua         # Loaded via LUA_INIT by run_tests.sh
├── .busted               # busted config: pattern test_.*, coverage on, picky = true
├── check_syntax.sh       # Syntax-check helper
├── script.sh             # Ad-hoc helper script
├── AUDIT.md              # Audit notes
├── e-va                  # Entry point script
└── init.sh               # Legacy local init (NOT used in Docker)
```
> Built-in tools are implemented under `tools/*.lua` and wired up by `tool_registry.lua` /
> `command_executor.lua`; user-defined tools come from `.e-va-conf/custom_tools.lua` (§6.7).
---
*End of document.*