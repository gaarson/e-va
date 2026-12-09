-- utils/staleness.lua
-- Diagnostic: WHICH SOURCE FILES ARE NEWER THAN THE RUNNING PROCESS?
--
-- WHY THIS EXISTS
--   The agent is a long-lived Lua process. Modules land in package.loaded at startup and there
--   is NO hot-reload, so editing tools/*.lua changes DISK, not the running runtime. A test
--   suite spawns a FRESH interpreter, reads the fixed source and goes green while the live
--   process keeps executing the OLD image. Everything looks verified; nothing is. This module
--   makes that gap observable instead of letting an agent confidently report success.
--
-- RULES (do not violate):
--   * Exactly ONE subprocess per scan, routed through the injectable probe seam owned by
--     context/environment.lua (env.probe.popen). Calling io.popen here would make the tests
--     scan the REAL filesystem -- where files genuinely ARE newer than process start -- and
--     fail non-deterministically.
--   * Every I/O call is wrapped in pcall. ANY failure => EMPTY list. Silence is correct: a
--     missing `find`, a missing probe or a hostile root must never raise, never print, and
--     never emit a partial result.
--   * This module never prints to the screen and never guesses a value.
local M = {}

--- Wall-clock stamp captured ONCE, at module load. For a long-lived process this IS the
--- process start time: anything modified strictly after it is on disk but NOT live.
M.process_start = os.time()

--- Hard cap on reported paths so the diagnostic can never blow up the prompt.
local DEFAULT_MAX_REPORT = 5
--- Subtrees scanned in addition to top-level *.lua files.
local DEFAULT_SUBTREES = { "tools" }
--- Path segments that are never reported (vendored deps, VCS metadata, backups).
local EXCLUDED_SEGMENTS = { lua_modules = true, [".git"] = true }

local function trim(s)
    if type(s) ~= "string" then return nil end
    local t = s:gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" then return nil end
    return t
end

--- Resolve the probe table. Looked up LAZILY for two reasons: tests swap
--- context.environment.probe wholesale, and environment.lua requires this module (a top-level
--- require here would close the cycle).
local function resolve_probe(opts)
    if type(opts) == "table" and type(opts.probe) == "table" then return opts.probe end
    local ok, env = pcall(require, "context.environment")
    if ok and type(env) == "table" and type(env.probe) == "table" then return env.probe end
    return nil
end

--- Should this relative path be reported?
-- Mirrors the find-side pruning on purpose: when the probe is injected the shell filters are
--- never executed, so the Lua-side filter is what the tests actually exercise.
local function is_reportable(rel, subtrees)
    if type(rel) ~= "string" or rel == "" then return false end
    if rel:sub(1, 1) == "/" then return false end
    for seg in rel:gmatch("[^/]+") do
        if EXCLUDED_SEGMENTS[seg] then return false end
        if seg:sub(-4) == ".bak" then return false end
    end
    -- Top-level files only, plus the configured subtrees.
    if not rel:find("/", 1, true) then return true end
    for _, sub in ipairs(subtrees or DEFAULT_SUBTREES) do
        if rel:sub(1, #sub + 1) == sub .. "/" then return true end
    end
    return false
end

--- Scan for source files whose mtime is STRICTLY GREATER than the process start stamp.
-- @param opts table optional: root (string), now (epoch override), probe (table),
--                      subtrees (list), max_report (number), timeout (number)
-- @return list of { path = <relative>, mtime = <number|nil> }; ALWAYS a table, {} on any failure.
function M.scan(opts)
    opts = (type(opts) == "table") and opts or {}
    local ok, result = pcall(function()
        local probe = resolve_probe(opts)
        if not probe or type(probe.popen) ~= "function" then return {} end
        local root = trim(opts.root) or "."
        root = root:gsub("/+$", "")
        if root == "" then root = "/" end
        local epoch = tonumber(opts.now) or M.process_start
        -- One batched subprocess. -newermt is strictly-greater-than; -printf carries the mtime
        -- so no per-file stat() spawn is needed. Pruned dirs keep the walk cheap.
        local cmd = string.format(
            "find %s \\( -name .git -o -name lua_modules -o -name '*.bak' \\) -prune "
            .. "-o -type f -name '*.lua' -newermt @%d -printf '%%T@ %%p\\n' 2>/dev/null",
            root, epoch)
        local out = probe.popen(cmd, tonumber(opts.timeout) or 2)
        if type(out) ~= "string" or out == "" then return {} end
        local prefix = (root:sub(-1) == "/") and root or (root .. "/")
        local files = {}
        for line in out:gmatch("[^\r\n]+") do
            local secs, path = line:match("^([%d%.]+)%s+(.*)$")
            local rel = path or ""
            if rel:sub(1, #prefix) == prefix then rel = rel:sub(#prefix + 1) end
            rel = rel:gsub("^%./", "")
            if is_reportable(rel, opts.subtrees) then
                files[#files + 1] = { path = rel, mtime = tonumber(secs) }
            end
        end
        return files
    end)
    if not ok then return {} end
    if type(result) ~= "table" then return {} end
    return result
end

--- Same scan, but capped and counted -- the shape the prompt block needs.
-- @return table { count = <total>, files = <capped list>, overflow = <number hidden> }
function M.report(opts)
    opts = (type(opts) == "table") and opts or {}
    local files = M.scan(opts)
    local max_n = tonumber(opts.max_report) or DEFAULT_MAX_REPORT
    if max_n < 1 then max_n = DEFAULT_MAX_REPORT end
    local shown = {}
    for i = 1, math.min(#files, max_n) do shown[i] = files[i] end
    return { count = #files, files = shown, overflow = math.max(0, #files - max_n) }
end

return M