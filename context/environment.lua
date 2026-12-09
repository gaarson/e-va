-- context/environment.lua
-- Single source of truth for ENVIRONMENT facts injected into the system prompt.
--
-- Design rules (do not violate):
--   * STATIC facts are computed at most once per session and cached in ctx._env_static.
--   * VOLATILE facts (git branch / dirty count) are TTL-cached in ctx._env_volatile and are
--     recomputed at most once per turn AND at most once per ENV_TTL_SECONDS.
--   * Every external call is wrapped in pcall, runs under a short `timeout`, and any failure
--     degrades to "fact absent" -- NEVER to a guess or an error message.
--   * This module never prints to the screen and never raises out of its public API.
local M = {}

-- ============================================================================
-- PROBE SEAMS (overridable, primarily for tests)
-- ============================================================================
--- Shell quoting: wrap in single quotes, escaping embedded single quotes.
local function shq(s)
    s = tostring(s or "")
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

--- Run a shell command with a hard wall-clock cap. Returns stdout string or nil.
-- Never raises: io.popen may be unavailable (sandboxed builds) and may itself error.
local function default_popen(cmd, timeout_seconds)
    if type(cmd) ~= "string" or cmd == "" then return nil end
    local t = tonumber(timeout_seconds) or 2
    local wrapped = string.format("timeout %d sh -c %s", t, shq(cmd))
    local ok, out = pcall(function()
        local f = io.popen(wrapped, "r")
        if not f then return nil end
        local data = f:read("*a")
        f:close()
        return data
    end)
    if not ok then return nil end
    return out
end

--- Cheap existence check. Files are probed with io.open (no process spawn); anything else
-- falls back to `test -e` so directories (.git, bin/) are detected correctly.
local function default_exists(path)
    if type(path) ~= "string" or path == "" then return false end
    local f = io.open(path, "r")
    if f then f:close() return true end
    local out = default_popen("test -e " .. shq(path) .. " && echo 1", 2)
    return out ~= nil and out:find("1", 1, true) ~= nil
end

--- Probe table. Tests replace these to simulate missing git / missing popen deterministically.
M.probe = {
    popen = default_popen,
    exists = default_exists,
}

-- ============================================================================
-- INTERNAL HELPERS
-- ============================================================================
local function trim(s)
    if type(s) ~= "string" then return nil end
    local t = s:gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then return nil end
    return t
end

--- First non-empty line of a command's output, trimmed. nil when nothing usable.
local function first_line(out)
    if type(out) ~= "string" then return nil end
    for line in out:gmatch("[^\r\n]+") do
        local t = trim(line)
        if t then return t end
    end
    return nil
end

--- Strip one trailing slash so joins never produce "//".
local function strip_trailing_slash(p)
    if type(p) ~= "string" then return p end
    while #p > 1 and p:sub(-1) == "/" do p = p:sub(1, -2) end
    return p
end

--- Resolve PROJECT_ROOT to an absolute path.
-- Returns the RAW value untouched when resolution fails -- we never invent a path.
local function resolve_root(raw_root)
    local raw = trim(raw_root)
    if not raw then return nil end
    if raw:sub(1, 1) == "/" then return strip_trailing_slash(raw) end
    local out = M.probe.popen(string.format("cd %s 2>/dev/null && pwd", shq(raw)), 2)
    local resolved = first_line(out)
    if resolved and resolved:sub(1, 1) == "/" then return strip_trailing_slash(resolved) end
    return raw -- unresolved: pass through verbatim, no guessing
end

--- Is this directory a git work tree? nil when git is absent or the probe fails.
local function detect_git(root)
    if not root then return nil end
    local out = M.probe.popen(string.format("git -C %s rev-parse --is-inside-work-tree 2>/dev/null", shq(root)), 2)
    local line = first_line(out)
    if line == "true" then return true end
    if line == "false" then return false end
    -- Probe unavailable: fall back to the .git marker so we still avoid a false claim.
    if M.probe.exists(root .. "/.git") then return true end
    return nil
end

local function cfg_of(ctx)
    return (type(ctx) == "table" and ctx.config) or {}
end

-- ============================================================================
-- STATIC FACTS
-- ============================================================================
--- Static, session-stable environment facts. Computed once, cached in ctx._env_static.
-- @return table with keys: project_root, git (bool|nil), runtime, busted (bool|nil), test_command (string|nil)
function M.static_facts(ctx)
    local cfg = cfg_of(ctx)
    local raw_root = cfg.PROJECT_ROOT or "."
    -- Cache is keyed by the configured root so a changed PROJECT_ROOT invalidates it.
    local cache = type(ctx) == "table" and rawget(ctx, "_env_static") or nil
    if type(cache) == "table" and cache.key == raw_root and type(cache.value) == "table" then
        return cache.value
    end

    local facts = {}
    local ok, err = pcall(function()
        facts.project_root = resolve_root(raw_root)
        facts.git = detect_git(facts.project_root or raw_root)
        facts.runtime = _VERSION
        if facts.project_root then
            facts.busted = M.probe.exists(facts.project_root .. "/lua_modules/bin/busted")
            local test_cmd = trim(cfg.TEST_COMMAND)
            -- Only advertise a test command that actually exists on disk.
            if test_cmd and M.probe.exists(facts.project_root .. "/" .. test_cmd) then
                facts.test_command = test_cmd
            end
        end
    end)
    if not ok then
        -- Degrade SILENTLY to an empty fact set. This module must never write to the screen,
        -- so the error is intentionally swallowed (err is kept only for local debugging).
        _ = err
        facts = {}
    end

    if type(ctx) == "table" then
        rawset(ctx, "_env_static", { key = raw_root, value = facts })
    end
    return facts
end

-- ============================================================================
-- VOLATILE FACTS
-- ============================================================================
--- Current git branch + dirty file count. Returns "" when git is unavailable -- never an error string.
local function read_volatile(root)
    if not root then return "" end
    local ok, value = pcall(function()
        local branch_out = M.probe.popen(
            string.format("git -C %s rev-parse --abbrev-ref HEAD 2>/dev/null", shq(root)), 2)
        local branch = first_line(branch_out)
        if not branch or branch == "HEAD" then return nil end
        local dirty_out = M.probe.popen(
            string.format("git -C %s status --porcelain 2>/dev/null | wc -l", shq(root)), 2)
        local dirty = tonumber(trim(dirty_out)) or 0
        return string.format("branch=%s, dirty=%d", branch, dirty)
    end)
    if not ok then return "" end
    return value or ""
end

--- Volatile facts with TTL + once-per-turn caching. Returns a string ("" when unavailable).
function M.volatile_facts(ctx)
    if type(ctx) ~= "table" then return "" end
    local cfg = cfg_of(ctx)
    local ttl = tonumber(cfg.ENV_TTL_SECONDS) or 60
    if ttl <= 0 then ttl = 60 end
    local turn = rawget(ctx, "current_turn")
    local cache = rawget(ctx, "_env_volatile")

    -- At most one recomputation per turn, regardless of TTL.
    if type(cache) == "table" and cache.turn ~= nil and cache.turn == turn then
        return cache.value or ""
    end
    -- Respect the TTL window before spending another process spawn.
    if type(cache) == "table" and type(cache.ts) == "number" and (os.time() - cache.ts) < ttl then
        rawset(ctx, "_env_volatile", { value = cache.value or "", turn = turn, ts = cache.ts })
        return cache.value or ""
    end

    local static = M.static_facts(ctx)
    if not static.git then
        -- No git: cache the empty result so we do not re-probe every turn.
        rawset(ctx, "_env_volatile", { value = "", turn = turn, ts = os.time() })
        return ""
    end

    local root = static.project_root or cfg.PROJECT_ROOT
    local value = read_volatile(root)
    rawset(ctx, "_env_volatile", { value = value, turn = turn, ts = os.time() })
    return value
end

--- One-line volatile summary tagged with the turn it was sampled at. "" when unavailable.
-- Used by the recency block so a stale reading is never mistaken for a fresh one.
function M.volatile_line(ctx)
    local value = M.volatile_facts(ctx)
    if type(value) ~= "string" or value == "" then return "" end
    local turn = (type(ctx) == "table" and rawget(ctx, "current_turn")) or "?"
    return string.format("git: %s (as of turn %s)", value, tostring(turn))
end

-- ============================================================================
-- STALENESS (disk vs. running-process drift)
-- ============================================================================
--- Source files newer than the RUNNING process, as one line. "" when nothing is stale.
--
-- WHY IT IS A SEPARATE ACCESSOR: this process is long-lived and there is no hot-reload, so a
-- module edited on disk is still executing its OLD image from package.loaded. A test suite
-- spawns a fresh interpreter, reads the fixed source and goes green while the live agent keeps
-- misbehaving. This line makes that gap visible.
-- It is deliberately NOT folded into volatile_facts()/volatile_line() (both pinned by exact
-- equality in the tests) and NOT into render()/static_facts() (those feed the KV-cache prefix).
--
-- Caching rides the SAME discipline as the volatile facts: at most one scan per turn AND at
-- most one per ENV_TTL_SECONDS, so no fresh subprocess is spawned per turn.
-- @return string line, or "" when nothing is stale / the scan is unavailable. Never raises.
function M.staleness_line(ctx)
    if type(ctx) ~= "table" then return "" end
    local cfg = cfg_of(ctx)
    local ttl = tonumber(cfg.ENV_TTL_SECONDS) or 60
    if ttl <= 0 then ttl = 60 end
    local turn = rawget(ctx, "current_turn")
    local cache = rawget(ctx, "_env_staleness")
    -- At most one recomputation per turn, regardless of TTL.
    if type(cache) == "table" and cache.turn ~= nil and cache.turn == turn then
        return cache.value or ""
    end
    -- Respect the TTL window before spending another process spawn.
    if type(cache) == "table" and type(cache.ts) == "number" and (os.time() - cache.ts) < ttl then
        rawset(ctx, "_env_staleness", { value = cache.value or "", turn = turn, ts = cache.ts })
        return cache.value or ""
    end
    local value = ""
    local ok = pcall(function()
        local st = require("utils.staleness")
        if type(st) ~= "table" or type(st.report) ~= "function" then return end
        -- Pass the probe table by REFERENCE: field lookups happen at call time, so swapping
        -- M.probe.popen in tests is observed without any extra seam.
        local rep = st.report({ root = (cfg.PROJECT_ROOT or "."), probe = M.probe })
        if type(rep) ~= "table" or type(rep.count) ~= "number" or rep.count <= 0 then return end
        local names = {}
        for _, f in ipairs(rep.files or {}) do
            if type(f) == "table" and f.path then names[#names + 1] = tostring(f.path) end
        end
        local line = string.format(
            "stale_sources: %d file(s) newer than the running process "
            .. "-- restart required for tool changes to take effect", rep.count)
        if #names > 0 then
            line = line .. "\n  " .. table.concat(names, ", ")
            if (rep.overflow or 0) > 0 then
                line = line .. string.format(", ...and %d more", rep.overflow)
            end
        end
        value = line
    end)
    if not ok then value = "" end
    rawset(ctx, "_env_staleness", { value = value, turn = turn, ts = os.time() })
    return value
end

-- ============================================================================
-- RENDER
-- ============================================================================
--- Assemble the ENVIRONMENT section for the system prompt.
-- Static facts only; volatile facts are pointed at <dynamic_context> instead of being duplicated.
-- @return string block, or nil when there is nothing worth stating. Never raises.
function M.render(ctx)
    local ok, block = pcall(function()
        local static = M.static_facts(ctx)
        if type(static) ~= "table" then return nil end
        local lines = {}
        if static.project_root then
            table.insert(lines, "- Project root: " .. tostring(static.project_root))
        end
        if static.runtime then
            local rt = tostring(static.runtime)
            if static.busted then rt = rt .. " (busted test runner available)" end
            table.insert(lines, "- Runtime: " .. rt)
        end
        -- Only claim git when the probe positively confirmed it. Absent => line omitted entirely.
        if static.git == true then
            table.insert(lines, "- Git repository: yes")
        end
        if static.test_command then
            table.insert(lines, "- Test command: " .. tostring(static.test_command))
        end
        if #lines == 0 then return nil end
        -- [CACHE-STABILITY] Must stay STATIC. This block lands in the system prompt (messages[1]),
        -- the first bytes of every request. Any per-turn value here invalidates the whole KV-cache
        -- prefix and drops cached_tokens to 0. Freshness stamps belong in the recency block instead.
        table.insert(lines, "Volatile facts are provided in <dynamic_context>.")
        return "=== ENVIRONMENT ===\n" .. table.concat(lines, "\n")
    end)
    if not ok then return nil end
    if type(block) ~= "string" or block == "" then return nil end
    return block
end

return M