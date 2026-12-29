local M = {}
local os = require("os")
local utils = require("utils")
-- Cache for .env file values (fallback when os.getenv is empty)
local _env_cache = {}
-- Optional dependency: used ONLY to reject non-regular files (directories, fifos, ...)
-- before opening them. Must stay optional — absence of lfs just means we rely on
-- the pcall guards below.
local lfs_ok, lfs = pcall(require, "lfs")
--- Parse a single .env file into _env_cache. NEVER raises.
-- Why this exists: on Linux/glibc fopen(dir, "r") SUCCEEDS — the EISDIR ("Is a directory")
-- error only surfaces when the stream is actually READ. So a directory-valued ENV_PATH (or any
-- unreadable/non-regular path) used to raise inside f:lines() and kill the agent at require
-- time. Every step here is therefore guarded: bad input, missing file, directory, permission
-- error or a mid-read failure are all silently skipped so agent startup can never abort.
-- @param path string|nil candidate .env path
-- @return boolean true when the file was parsed, nil otherwise
local function load_env_file(path)
    if type(path) ~= "string" or path == "" then return nil end
    -- Cheap pre-check when lfs is available: skip anything that is not a regular file.
    if lfs_ok and lfs then
        local attrs = lfs.attributes(path, "mode")
        if attrs ~= "file" then return nil end
    end
    local ok_open, f = pcall(io.open, path, "r")
    if not ok_open or not f then return nil end
    -- Reading is where EISDIR / I/O errors surface, so iterate under pcall too.
    local ok_read = pcall(function()
        for line in f:lines() do
            line = line:gsub("^%s+", ""):gsub("%s+$", "")
            if line ~= "" and not line:match("^#") then
                local k, v = line:match("^([A-Za-z_][A-Za-z0-9_]*)=(.*)")
                if k and v then
                    v = v:gsub('^"', ''):gsub('"$', ''):gsub("^'", ''):gsub("'$", "")
                    _env_cache[k] = v
                end
            end
        end
    end)
    pcall(function() f:close() end)
    if not ok_read then return nil end
    return true
end
--- Resolve an environment variable, falling back to .env file parsing.
-- Tries os.getenv first, then parses .env files from known paths.
local function resolve_env(key, default)
    local val = os.getenv(key)
    if val and val ~= "" then
        return val
    end
    -- Check cache first
    if _env_cache[key] then
        return _env_cache[key]
    end
    -- Parse .env files from known paths (order and precedence are significant: first hit wins)
    local env_paths = {
        os.getenv("ENV_PATH"),
        os.getenv("AGENT_HOME") and os.getenv("AGENT_HOME") .. "/.env",
        os.getenv("PROJECT_ROOT") and os.getenv("PROJECT_ROOT") .. "/.env",
        "./.env",
    }
    local seen = {}
    for _, path in ipairs(env_paths) do
        if type(path) == "string" and path ~= "" and not seen[path] then
            seen[path] = true
            load_env_file(path)
        end
    end
    val = _env_cache[key]
    if val and val ~= "" then
        return val
    end
    return default
end
-- Valid values for the global security policy (mirrors ui/security_prompt.lua VALID_MODES).
local VALID_SECURITY_MODES = { auto_approve = true, prompt = true, auto_deny = true }
--- Resolve the effective shell security policy.
-- Precedence: EVA_SECURITY_MODE env var -> legacy EVA_NON_TTY_MODE -> 'auto_approve'.
-- An invalid value falls back to the default instead of failing the run.
-- @param lookup function|nil: key -> value resolver; defaults to resolve_env (which also
--   parses .env files). Injectable ONLY so tests can fake the environment without os.setenv.
-- @return string one of 'auto_approve' | 'prompt' | 'auto_deny'
function M.resolve_security_mode(lookup)
    lookup = lookup or resolve_env
    local raw = lookup('EVA_SECURITY_MODE') or lookup('EVA_NON_TTY_MODE')
    if raw == nil or raw == '' then return 'auto_approve' end
    raw = tostring(raw):gsub('^%s+', ''):gsub('%s+$', '')
    if VALID_SECURITY_MODES[raw] then return raw end
    return 'auto_approve'
end
local function get_api_key()
    local key = os.getenv("LLM_API_KEY")
    if not key or key == "" then
        key = os.getenv("OPENAI_API_KEY")
    end
    if not key or key == "" then
        return "UNSET_LLM_API_KEY"
    end
    return key
end
function M.get()
    local cfg = {}
    cfg.PROJECT_ROOT = os.getenv("PROJECT_ROOT") or "."
    -- [ENV] Single entry point for running the test suite. context/environment.lua advertises it in
    -- the ENVIRONMENT section ONLY when this path actually exists on disk, so a stale/renamed script
    -- can never be claimed as available. Override with E_VA_TEST_COMMAND.
    cfg.TEST_COMMAND = os.getenv("E_VA_TEST_COMMAND") or "./run_tests.sh"
    -- [ENV] TTL (seconds) for recomputing VOLATILE facts (git branch / dirty count). Also capped at
    -- one recomputation per turn regardless of this value. Invalid/absent values fall back to 60.
    cfg.ENV_TTL_SECONDS = tonumber(os.getenv("E_VA_ENV_TTL")) or 60

    cfg.MCP_SERVERS = {}

    -- FOR DOCKER
    -- MCP_SERVERS = {
    --     browser = "npx -y chrome-devtools-mcp@latest --headless=new --isolated --screenshot-format=jpeg --screenshot-quality=70 --screenshot-max-width=1024 --screenshot-max-height=768 --no-usage-statistics --no-performance-crux"
    -- }

    cfg.LIMITS = {
        MAX_CONTEXT = 150000,
        RESERVED_OUTPUT = 5000,
        SYSTEM_PROMPT_ESTIMATE = 6000,
        MEMORY_RATIO = 0.8,
        CHARS_PER_TOKEN = 3.5,
        MCP_MAX_OUTPUT_TOKENS = 16000,
        SHELL_TIMEOUT = 60,           -- seconds, hard timeout for non-interactive shell
        MS_EPISODE_MAX_SECONDS = 300, -- [MSV6:episode-budget] wall-clock cap per ro/mixed episode
    }
    -- ========================================================================
    -- [CFG-PRECEDENCE] PRECEDENCE TRAP: this table vs. context/config.lua
    --
    -- context/context_flow.lua builds the effective config as:
    --     self.flow_config = utils.deep_merge(M.DEFAULT_CONFIG, flow_config or {})
    -- where M.DEFAULT_CONFIG comes from context/config.lua and flow_config is
    -- cfg.CONTEXT_FLOW from THIS file. Therefore THIS FILE WINS on every
    -- overlapping key: any key repeated below overrides the context/config.lua
    -- value, and editing that value there has NO effect for those keys.
    --
    -- Currently divergent keys (here vs. context/config.lua default):
    --   storage.max_history_messages                     100     vs 200
    --   storage.max_history_tokens                      50000   vs 160000
    --   context_injection.mode                          append_to_last_user vs stable_append
    --   context_injection.max_recency_tokens            20000   vs 4000
    --   context_injection.max_search_digest_tokens      20000   vs 2000
    --   model_profiles.coding.max_recency_tokens        50000   vs 6000
    --   model_profiles.coding.storage.max_history_tokens 40000  vs 120000
    --
    -- Changing a number here changes runtime behaviour. Do not "reconcile" the
    -- two files casually.
    -- ========================================================================
    cfg.CONTEXT_FLOW = {
        storage = {
            max_history_messages = 100,
            max_history_tokens = 50000,
            include_pinned_in_recency = true,
        },
        context_injection = {
            mode = "append_to_last_user", -- Меняйте на "separate_message" для моделей с коротким контекстом
            recency_block_enabled = true,
            search_digest_enabled = true,
            max_recency_tokens = 20000,
            max_search_digest_tokens = 20000,
            -- [MSV5:reasoning-echo] Replay the agent's OWN previous chain-of-thought into the
            -- recency block so it continues instead of re-deriving. Values mirror the defaults in
            -- context/config.lua (M.DEFAULT_CONFIG.context_injection.reasoning_echo); this table is
            -- merged over those defaults key-by-key, so keep them in sync if you change behavior.
            reasoning_echo = {
                enabled = true,      -- false disables injection entirely (no <your_previous_reasoning> block)
                max_thoughts = 1,    -- how many recent thoughts are replayed (newest first)
                max_chars = false,    -- per-thought cap; longer text is utf8_safe_truncate'd + "...[truncated]"
                max_turn_age = 3,    -- freshness window in turns; older thoughts are skipped
            },
        },
        compression = {
            max_tool_output_bytes = 131072,
        },
        command_flow = {
            max_retries = 3,
            tool_syntax_guard = true,
            max_syntax_retries = 3,
            syntax_reinject_manifest = false,      -- true = full manifest even on 1st attempt
            syntax_guard_ignore_code_fences = true,-- ignore ```lua/```text examples in prose
            auto_squash_on_mutation = true,
            -- [SYNC] Must stay in sync with context/config.lua DEFAULT_CONFIG.command_flow.continuation_prompt.
            -- agent/recovery.lua reads the RAW UNMERGED config, so a missing key here silently
            -- changes the continuation prompt instead of agreeing with the merged default.
            continuation_prompt = "ok",
            -- Commands exempt from dedup. Patterns ending with '*' are treated as prefix wildcards
            -- (e.g., "mcp_browser_*" exempts all mcp_browser_* variants like mcp_browser_go_to, mcp_browser_click, etc.)
            -- "shell*" exempts all shell:* commands (shell:ls, shell:npm run build, etc.)
            -- "task_complete*" exempts task_complete and task_complete:... variants
            -- "delegate_plan*" exempts delegate_plan and delegate_plan:... variants
            dedup_exceptions = { "task_complete*", "delegate_plan*", "shell*", "mcp_browser_*", "search*", "read_file*", "read_chunk*" },
        },
        token_estimation = {
            chars_per_token = 3.5,
            system_prompt_estimate = 6000,
            reserved_output = 5000,
        },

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
    }

    cfg.PIPELINE_SETTINGS = {
        MAX_TURNS = 420,
        ABORT_ON_FATAL = true,
        -- DEPRECATED/INERT: no code reads this key. The effective injection mode is
        -- CONTEXT_FLOW.context_injection.mode. Kept for backward compatibility only.
        CONTEXT_INJECTION_MODE = "separate_message", -- "separate_message" or "append_to_last_user"
        -- Security policy for ALL confirmation gates (shell tool, manifest HITL,
        -- session restore). Applies in BOTH interactive terminal and non-TTY runs.
        -- "auto_approve" = run without asking | "prompt" = ask when a TTY exists | "auto_deny" = block
        -- This default may be overridden by the EVA_SECURITY_MODE env var (or legacy
        -- EVA_NON_TTY_MODE), which takes precedence over it. Invalid values fall back to auto_approve.
        SHELL_SECURITY = M.resolve_security_mode(),
    }

    cfg.HANDOFF = {
        enabled = true,
        clear_history = "smart",
        preserve_task_anchor = true,
        memo_sections = { "execution_plan", "decisions", "files_modified", "remaining_tasks", "pinned_files" },
        max_memo_tokens = 12000,
        pass_knowledge_base = true,        -- Передавать все файлы из базы знаний
        pass_pinned_files = true,          -- Передавать зафиксированные файлы
        pass_requested_files = true,       -- Передавать файлы, запрошенные на предыдущем этапе
        pass_recent_tool_outputs = false,   -- Передавать результаты последних инструментов
        auto_load_plan_files = true,       -- Автоматически подгружать файлы из плана
        max_knowledge_base_files = 100,    -- Increased from 50 to 100
        pin_plan_targets = true,           -- NEW: Automatically pin all execution plan target files
        max_delegate_file_tokens = 15000,  -- NEW: Max tokens per file for delegate_plan auto-loading
        max_delegate_files = 15,           -- NEW: Max number of plan targets delegate_plan auto-loads
        -- NEW: Enable CODER to send error summaries back to ARCHITECT for plan adjustment
        feedback_to_architect = true,
        feedback_sections = { "tasks_completed", "tasks_failed", "errors_encountered", "plan_deviations", "recommendations" },
        max_feedback_tokens = 8192,
        -- NEW: Lazy handoff mode. When true, every NON-plan file handed to the next
        -- stage is injected as a one-line <handoff_file .../> stub instead of its full
        -- content; the receiving agent pulls bodies on demand via read_file.
        -- Execution-plan targets are ALWAYS injected in full regardless of this flag.
        lazy_mode = false,
        -- NEW: Byte ceiling above which a file is forced into lazy form even when
        -- lazy_mode is off. Measured against raw file content length in characters.
        max_handoff_file_size = 50000,
        -- NEW: Drop a file from the knowledge_base once it has been injected into the
        -- next agent's history, freeing memory. Plan targets are never evicted.
        evict_from_kb_after_handoff = false,
    }
    -- Circuit breaker configuration for tool failures
    cfg.CIRCUIT_BREAKER = {
        enabled = true,
        threshold = 3,           -- Number of consecutive failures before triggering
        cooldown_turns = 5,      -- Number of turns to wait before retrying the failed tool
        warning_message = true,  -- Whether to inject a warning message to the agent
    }
    -- ========================================================================
    -- STREAM_HANDLER: user-provided tap on the model's STREAMED output.
    --
    -- When `path` exists it is loaded once at startup (agent/stream_handler.lua)
    -- and every stream token printer created afterwards is wrapped so that the
    -- assistant TEXT is ALSO forwarded to the handler while generation continues.
    -- Typical use: pipe sentences to a TTS service and speak them live.
    --
    --   * TEXT ONLY — reasoning / thinking tokens are stripped out and NEVER
    --     reach the handler.
    --   * NON-BLOCKING REQUIRED — hooks run synchronously on the streaming path.
    --     A consumer that lags behind generation (TTS!) must queue internally
    --     (own process / thread / coroutine). Blocking here stalls the stream.
    --   * MISSING FILE = FEATURE DISABLED — utils.stream_token_printer stays
    --     untouched, behaviour is byte-identical to having no such key.
    --   * on_tool_call is a RESERVED future hook (inject tool docs before a tool
    --     runs); it is inert today and not wired into command execution.
    --   * [BACKPRESSURE] OPT-IN PARKING — the sanctioned way to make the core wait:
    --     on_chunk(text, agent_name) MAY return false (or { block = true }) to mean
    --     "I am saturated". The core then polls on_drain(agent_name) -> boolean every
    --     poll_interval seconds and resumes emitting once it returns truthy.
    --     Total parked time is capped by max_wait_seconds; afterwards ONE warning is
    --     logged and the tap stays non-blocking forever, so it can never deadlock.
    --     flush() does one final bounded drain wait so the last sentence finishes being
    --     spoken before the next pipeline step advances. Parking holds back ONLY the
    --     handler tap — the terminal UI keeps printing and never freezes.
    --     Inert unless the handler defines these hooks: zero extra calls, zero sleeps.
    --
    -- Overridable per project via .e-va-conf/config.lua. See
    -- .e-va-conf/stream_handler.example.lua for a commented template.
    -- ========================================================================
    cfg.STREAM_HANDLER = {
        enabled = true,
        path = ".e-va-conf/stream_handler.lua",
        -- [BACKPRESSURE] How long the core will PARK emission for a saturated
        -- handler before giving up and continuing non-blocking forever.
        max_wait_seconds = 30,
        -- Seconds between on_drain() polls while parked (not a busy spin).
        poll_interval = 0.05,
    }
    -- ========================================================================
    -- KEYBINDINGS: user-configurable keyboard interception.
    --
    -- Same extension mechanism as STREAM_HANDLER / custom commands: the feature
    -- is OPTIONAL and INERT unless the user supplies
    --     <PROJECT_ROOT>/.e-va-conf/custom_keybindings.lua
    -- Without that file every key keeps its builtin meaning and behaviour is
    -- byte-identical to having no such key at all.
    --
    --   * stream.trigger  — what aborts generation while a model is streaming.
    --     'esc' (default, historical behaviour), 'ctrl+c', 'f12', or a chord /
    --     double tap such as 'ctrl+d ctrl+d'. Applied by patcher_core before the
    --     monitor thread starts reading tty bytes.
    --   * stream.double_tap_ms — how long partial-match state survives between
    --     keystrokes of a multi-token trigger. Bytes arriving later than this
    --     discard the partial match, so an arrow-key ESC sequence can never
    --     leave stale state that mis-fires the trigger afterwards.
    --   * chat.allow_override — control bytes the interactive prompt may remap.
    --     Everything else is PROTECTED (see key_registry.PROTECTED_BYTES):
    --     Ctrl+C cancel, Ctrl+D submit, Enter/newline, Backspace, the ESC state
    --     machine and the arrows/Home/End. Remapping those could brick the
    --     prompt permanently, so they are rejected at registration time AND
    --     defensively inside ui/input/parser.lua.
    --
    -- Overridable per project via .e-va-conf/config.lua. See
    -- .e-va-conf/custom_keybindings.example.lua for a commented template.
    -- ========================================================================
    cfg.KEYBINDINGS = {
        enabled = true,
        path = ".e-va-conf/custom_keybindings.lua",
        stream = {
            -- Default reproduces today's behaviour exactly: a single ESC byte.
            trigger = "esc",
            double_tap_ms = 400,
        },
        chat = {
            -- Advisory list only; enforcement lives in key_registry.PROTECTED_BYTES.
            allow_override = { "ctrl+a", "ctrl+e", "ctrl+k", "ctrl+u", "ctrl+w", "ctrl+l" },
        },
    }
    -- [MSV6:episode-groups] non-MCP episode toolsets (entry tool opts in via manifest.ms.episode_group)
    cfg.EPISODE_GROUPS = {
        research = { tools = { "search", "read_file", "read_chunk", "outline" } },
    }
    cfg.TASKS = {}
    cfg.CREATE_BACKUPS = false
    -- [MS-OVERWRITE-GUARD] create_file REFUSES to touch an existing path unless this is true.
    -- Multi-stage collapsed the cost of an overwrite to a single token ('create_file:config.lua'),
    -- and with CREATE_BACKUPS = false plus ms.policy.hitl_on_mutate = false there is no backup and
    -- no confirmation gate left. Off by default; flip it only for throwaway sandboxes.
    cfg.ALLOW_EXISTING_FILE_OVERWRITE = false
    -- ========================================================================
    -- PICTURES_DIR: Directory for screenshots and images.
    --
    -- Pipeline architecture (entry point → processing → injection):
    --   1. agent/turn.lua: Calls ctx:load_images() every turn.
    --   2. context/images.lua: Orchestrates loading, filtering, trimming, injection,
    --      and token estimation. Calls utils.load_images_from_dir() for I/O.
    --   3. utils/images.lua: Low-level I/O, compression (ffmpeg/ImageMagick),
    --      base64 encoding, hashing, dimension detection.
    --
    -- Full pipeline per turn:
    --   scan → compress → base64 encode → age-filter → budget-filter → dedup →
    --   inject into last user message as multipart content.
    -- ========================================================================
    cfg.PICTURES_DIR = ".e-va-conf/pictures"
    -- ========================================================================
    -- IMAGE_CONFIG: Configuration for image processing pipeline.
    -- ========================================================================
    cfg.IMAGE_CONFIG = {
        -- max_images_per_turn: Hard cap on images sent per turn.
        -- Used by trim_images() Phase 2 (count budget) and add_image() as rejection threshold.
        -- When exceeded, oldest images (head of array) are removed first.
        max_images_per_turn = 10,
        -- max_images_base64_bytes: Total base64 size budget for all images (default 4MB).
        -- Used by load_images() budget filter AND trim_images() Phase 3 (byte budget).
        -- Images are sorted newest-first; oldest are dropped when budget is exceeded.
        -- Reduced to 4MB since compressed images are significantly smaller than originals.
        max_images_base64_bytes = 4 * 1024 * 1024,
        -- max_image_age_hours: Images older than this (checked via stat mtime in load_images())
        -- are silently skipped during directory scan. Default 168 hours (7 days).
        -- Prevents loading stale screenshots no longer relevant to the current task.
        max_image_age_hours = 168,
        -- max_image_dimension: Maximum pixel dimension for the longest side during compression.
        -- Passed to compress_image() as max_dim. Images exceeding this on any axis are
        -- resized via ffmpeg (primary) or ImageMagick (fallback). Quality controlled by compression_quality field.
        -- Files < 200KB or already within bounds are skipped. Value 512px chosen for
        -- aggressive token economy (Option A).
        max_image_dimension = 1024,
        -- compression_quality: JPEG quality (1-100) used during image compression.
        -- Passed to compress_image() as the quality parameter. Higher = better quality, larger file.
        compression_quality = 85,
    }

    -- Source .env file early to populate cache for AGENT_DEFAULTS
    resolve_env("LLM_BASE_URL", "")
    local BASE_PARAMS = {
        stream = true,
    }
    local SAMPLERS = {
        ANALYTICAL = {
            max_tokens = 16384,
            temperature = 0.3,
            top_p = 0.95,
            top_k = 20,
            min_p = 0.0,
            chat_template_kwargs = {
              enable_thinking = true,
              preserve_thinking = false,
            },
            thinking_token_budget = 4096,
            reasoning_effort = "low",
            -- enable_thinking = true,
            presence_penalty = 1.5,
            repetition_penalty = 1.0
        },
        ENGINEERING = {
            max_tokens = 16384,
            temperature = 0.2,
            top_p = 0.80,
            top_k = 20,
            min_p = 0.0,
            thinking_token_budget = 4096,
            reasoning_effort = "low",
            chat_template_kwargs = {enable_thinking = true, preserve_thinking = false},
            presence_penalty = 1.5,
            repetition_penalty = 1.0
        }
    }

    cfg.AGENT_DEFAULTS = {
        url = resolve_env("LLM_BASE_URL", "http://localhost:8000/v1/chat/completions"),
        model = resolve_env("LLM_MODEL", "default-model"),
        token = get_api_key(),
        is_reasoning = false,
        min_max_tokens = 1024,
        params = utils.deep_merge(BASE_PARAMS, SAMPLERS.ANALYTICAL),
        -- reasoning_config = {
        --     auto_toggle = true, -- Разрешить агенту самому включать/выключать мысли
        --     complexity_threshold = 0.7, -- Если оценка сложности > 0.7, включаем мысли
        --     max_thought_tokens = 2048 -- Лимит токенов на один блок мыслей
        -- }
    }

    cfg.AGENTS = {
        ARCHITECT = {
            name = "ARCHITECT",
            url = resolve_env("LLM_BASE_URL", "http://localhost:8000/v1/chat/completions"),
            token = get_api_key(),
            is_reasoning = true,
            model = resolve_env("LLM_MODEL", "local_model"),
            params = utils.deep_merge(BASE_PARAMS, SAMPLERS.ANALYTICAL),
            prompt_file = "prompts/architect.md",
            allowed_tools = {
              "read_file",
              "read_chunk",
              "search",
              "explore_tree",
              "shell",
              "delegate_plan",
              "outline",
              "pin",
              "unpin",
              "task_complete",
              "optimize_context",
            }
        },
        CODER = {
            name = "CODER",
            url = resolve_env("LLM_BASE_URL", "http://localhost:8000/v1/chat/completions"),
            token = get_api_key(),
            is_reasoning = false,
            model = resolve_env("LLM_MODEL", "local_model"),
            params = utils.deep_merge(BASE_PARAMS, SAMPLERS.ENGINEERING),
            -- [MS-SHORTFORM] patch/create_file route through the multi-stage pipeline: the model
            -- declares only 'patch:<path>' / 'create_file:<path>' and an isolated worker episode
            -- generates the payload, so the diff/content never enters the main context.
            use_selective_multi_stage = true,
            multi_stage_tools = { "patch", "create_file" },
            -- [MS-FASTPATH] agent/ms_router.lua gates on this key. When set, a command that ALREADY
            -- carries a complete valid payload is executed directly instead of being regenerated by
            -- a worker — so if the model ever does paste a full payload, it costs one execution
            -- rather than a wasted round trip.
            ms_fast_path = true,
            prompt_file = "prompts/coder.md",
            allowed_tools = {
              "search",
              "explore_tree",
              "outline",
              "pin",
              "unpin",
              "optimize_context",
              "delegate_plan",
              "patch",
              "create_file",
              "read_file",
              "shell",
              "read_chunk",
              "task_complete",
            }
        }
    }

    cfg.PIPELINE = {
        { stage = "REVIEW_AND_CHAT", agents = { "ARCHITECT" }, mode = "interactive" },
        { stage = "IMPLEMENTATION", agents = { "CODER" }, mode = "sequential" }
    }
    return cfg
end
-- Exposed for specs ONLY (__tests__/test_config_env_loader.lua). Not part of the public API:
-- production code must go through M.get() / M.resolve_security_mode().
M._load_env_file = load_env_file
M._env_cache = _env_cache
return M
