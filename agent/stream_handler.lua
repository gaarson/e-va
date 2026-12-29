
local M = {}

-- ============================================================================
-- [STREAM-HANDLER] USER-PROVIDED TAP ON THE MODEL'S STREAMED OUTPUT
-- ============================================================================
-- A handler file (default: PROJECT_ROOT/.e-va-conf/stream_handler.lua) may be
-- dropped in by the user. When present it is loaded once at startup and every
-- stream token printer created afterwards is WRAPPED so that final assistant
-- TEXT is also forwarded to the handler while generation continues.
--
-- HARD GUARANTEES:
--   * Reasoning / thinking tokens NEVER reach the handler. The base printer
--     receives reasoning wrapped in thinking tags, so this module tracks those
--     boundaries itself and forwards only outside-tag segments.
--   * Nothing here can crash the agent: every handler invocation is pcall'd and
--     errors are logged, never propagated.
--   * Missing file => feature disabled, utils.stream_token_printer untouched,
--     byte-identical behaviour to before this module existed.
--
-- IMPORTANT FOR HANDLER AUTHORS:
--   Handler invocations are SYNCHRONOUS and happen on the streaming path. They
--   MUST be fast and non-blocking. TTS (or any other consumer) will lag behind
--   generation, so the handler is responsible for queueing internally - its own
--   process, thread or coroutine. Sleeping INSIDE a hook stalls the whole stream.
--
-- [BACKPRESSURE] OPT-IN PARKING (the one sanctioned way to make the core wait):
--   * on_chunk(text, agent_name) MAY RETURN a value. Returning false (or the
--     table { block = true }) means "I am saturated, stop feeding me". Any other
--     return (nil, true, ...) keeps the old fire-and-forget behaviour exactly.
--   * While parked the core repeatedly calls the OPTIONAL on_drain(agent_name)
--     -> boolean, sleeping STREAM_HANDLER.poll_interval between attempts, and
--     resumes emitting as soon as it returns truthy.
--   * Total parked time per printer is capped by STREAM_HANDLER.max_wait_seconds;
--     afterwards ONE warning is logged and the tap goes permanently non-blocking.
--     It can therefore never deadlock the pipeline.
--   * flush() performs one FINAL bounded drain wait (after the base flush and the
--     held-back tag tail, BEFORE on_finish) so the last sentence finishes being
--     spoken before the next pipeline step advances.
--   * Parking affects ONLY the handler tap. The base printer keeps printing, so
--     the terminal UI never freezes.
--   * With neither a blocking on_chunk nor an on_drain the whole path is inert:
--     zero extra calls, zero sleeps, identical output ordering.
-- ============================================================================

--- Documentation-only list of recognised hook names.
M.HOOK_NAMES = { "on_start", "on_chunk", "on_finish", "on_tool_call", "on_drain" }

-- Backpressure defaults. Both keys live under config.STREAM_HANDLER and are
-- deep-merged over the base config, so a project can override them alone.
local DEFAULT_MAX_WAIT_SECONDS = 30
local DEFAULT_POLL_INTERVAL    = 0.05

-- Markers used by llm_handler/stream.lua when it emits reasoning deltas to the UI.
-- Built via concatenation so the literal angle brackets survive any tooling that
-- strips HTML-ish sequences out of source files.
local TAG_OPEN  = "<" .. "thinking>"
local TAG_CLOSE = "</" .. "thinking>"

-- Idempotency registry for M.install (weak keys: factories are per-config).
local _wrapped = setmetatable({}, { __mode = "k" })

--- Return true when `s` ends with a proper prefix of `tag` (i.e. could become
--- that tag once more bytes arrive). Used to hold back partial tags so a fragment
--- such as '<thin' is never handed to the handler.
local function ends_with_partial(s, tag)
    local max = #tag - 1
    if max <= 0 then return false end
    local start = math.max(1, #s - max)
    for i = #s, start, -1 do
        local suffix = s:sub(i)
        if #suffix < #tag and tag:sub(1, #suffix) == suffix then
            return true
        end
    end
    return false
end

--- Coerce a config value to a number, falling back when it is junk.
-- A user project config may supply strings, nils, negatives or NaN; none of those
-- may reach the wait loop. NaN is rejected explicitly because every comparison
-- against it is false.
local function num_or(value, default, minimum)
    local n = tonumber(value)
    if n == nil or n ~= n or n < minimum then return default end
    return n
end

--- Lazily resolve a monotonic clock plus a matching sleep.
-- Production runs inside one cqueues thread, but this module must also work
-- standalone (specs, ad-hoc tooling) where cqueues may be missing, hence the
-- guarded fallback chain instead of a hard require:
--   1. cqueues        - what production actually uses
--   2. luasocket      - socket.sleep
--   3. luaposix       - posix.unistd.usleep (MICROseconds)
--   4. os.clock spin  - last resort only; burns CPU and should never be reached
-- Each step is pcall-guarded and the winner is memoised into _clock.
local _clock
local function get_clock()
    if _clock then return _clock end
    local ok, res = pcall(function()
        local cq = require("cqueues")
        return {
            now   = function() return cq.monotime() end,
            sleep = function(s) cq.sleep((s and s > 0) and s or 0) end,
        }
    end)
    if ok and res then
        _clock = res
        return _clock
    end
    _clock = {
        now = os.clock,
        sleep = function(s)
            if not s or s <= 0 then return end
            local ok_sock, sock = pcall(require, "socket")
            if ok_sock and type(sock.sleep) == "function" then
                pcall(sock.sleep, s)
                return
            end
            -- luaposix: usleep takes MICROseconds, so scale up and floor. Guard
            -- s > 0 because a negative/zero value would wrap or raise in C.
            local ok_posix, posix = pcall(require, "posix")
            if ok_posix and posix.unistd and type(posix.unistd.usleep) == "function" then
                if s > 0 then
                    pcall(posix.unistd.usleep, math.floor(s * 1e6))
                end
                return
            end
            -- FINAL fallback: busy-spin on the CPU clock. This BURNS A CORE for
            -- the whole wait (up to max_wait_seconds, default 30s), so it must
            -- never be reached in a normal install - cqueues, luasocket and
            -- luaposix are all present in any supported deployment. Kept only so
            -- a bare interpreter still terminates rather than erroring out.
            local deadline = os.clock() + s
            while os.clock() < deadline do end
        end,
    }
    return _clock
end

--- Load the handler file described by config.STREAM_HANDLER.
-- @param config table: effective config (needs PROJECT_ROOT, optional STREAM_HANDLER)
-- @param logger table: logger module (warn/error/debug/info)
-- @return table|nil { hooks = {...}, name = path } or nil when the feature is off
function M.load(config, logger)
    -- Never let a broken config/logger raise out of load().
    local ok_all, result = pcall(function()
        config = config or {}
        logger = logger or { debug = function() end, warn = function() end, error = function() end, info = function() end }
        local sh_cfg = config.STREAM_HANDLER or {}
        if sh_cfg.enabled == false then
            return nil
        end
        local path = sh_cfg.path
        if type(path) ~= "string" or path == "" then
            path = ".e-va-conf/stream_handler.lua"
        end
        if not path:match("^/") then
            path = tostring(config.PROJECT_ROOT or ".") .. "/" .. path
        end
        -- loadfile returns (nil) silently for a MISSING path (the default-off case)
        -- but (nil, errmsg) for a file that exists and does not compile. Distinguish
        -- them so a broken handler is reported loudly instead of looking disabled.
        local chunk, compile_err = loadfile(path)
        if not chunk then
            if compile_err then
                logger.error("[STREAM_HANDLER] failed to load: " .. tostring(compile_err))
            else
                logger.debug("[STREAM_HANDLER] no handler file at " .. path .. " - streaming tap disabled")
            end
            return nil
        end
        local ok_run, produced = pcall(chunk)
        if not ok_run then
            logger.error("[STREAM_HANDLER] failed to load: " .. tostring(produced))
            return nil
        end
        -- Mirror custom_tools flexibility: a table, or a function returning a table.
        if type(produced) == "function" then
            local ok_fn, fn_result = pcall(produced)
            if not ok_fn then
                logger.error("[STREAM_HANDLER] failed to load: " .. tostring(fn_result))
                return nil
            end
            produced = fn_result
        end
        if type(produced) ~= "table" then
            logger.warn("[STREAM_HANDLER] " .. path .. " returned nothing usable; ignoring")
            return nil
        end
        -- Validate hooks: drop anything that is not a function instead of failing.
        local hooks = {}
        for _, name in ipairs(M.HOOK_NAMES) do
            local v = produced[name]
            if v ~= nil then
                if type(v) == "function" then
                    hooks[name] = v
                else
                    logger.warn(string.format("[STREAM_HANDLER] ignoring non-function hook '%s'", name))
                end
            end
        end
        return {
            hooks = hooks,
            name = path,
            -- Resolved ONCE here so make_printer never has to parse config itself
            -- (it does not receive the config table at all).
            timing = {
                max_wait_seconds = num_or(sh_cfg.max_wait_seconds, DEFAULT_MAX_WAIT_SECONDS, 0),
                poll_interval    = num_or(sh_cfg.poll_interval, DEFAULT_POLL_INTERVAL, 0.001),
            },
        }
    end)
    if not ok_all then
        if logger and type(logger.error) == "function" then
            logger.error("[STREAM_HANDLER] failed to load: " .. tostring(result))
        end
        return nil
    end
    return result
end

--- Build a printer API-compatible with ui/stream.lua's stream_token_printer.
-- Delegates everything to the base printer first (UI behaviour unchanged), then
-- forwards ONLY final-text segments to handler.hooks.on_chunk.
-- NOTE: the base printer is invoked with a SINGLE text argument, exactly like
-- llm_handler/stream.lua invokes the printer callback (pcall(cb, text)).
-- @param handler table: result of M.load
-- @param agent_cfg table: passed through to the base factory
-- @param utils table: utils module (fallback factory source)
-- @param logger table: logger module
-- @param base_factory OPTIONAL: the UNWRAPPED stream_token_printer factory.
--   M.install MUST pass it. Reading utils.stream_token_printer here resolves to
--   the wrapper install() just installed, so this function would call itself
--   forever (stack overflow at ~200k frames). The explicit parameter is what
--   breaks that cycle; the utils fallback only serves direct callers that
--   wrapped nothing.
-- @param opts OPTIONAL test seam: { sleeper = fn(seconds), now = fn() -> seconds,
--   max_wait_seconds = n, poll_interval = n }. Omitted in production, which keeps
--   real cqueues sleeping; specs inject a fake clock so they never actually wait.
-- @return table { on_token, flush } + __call metamethod
function M.make_printer(handler, agent_cfg, utils, logger, base_factory, opts)
    logger = logger or { error = function() end, warn = function() end }
    local factory = base_factory or (utils and utils.stream_token_printer)
    if type(factory) ~= "function" then
        -- No base printer: the tap still works, the UI just stays silent.
        logger.warn("[STREAM_HANDLER] no base printer factory; UI output disabled")
    end
    local base = factory and factory(agent_cfg)
    -- agent_cfg IS config.AGENTS[target_agent] (agent/pipeline.lua:181), so it
    -- carries the agent's `name`. Hooks receive it as a trailing argument so a
    -- handler can scope itself to one agent instead of tapping every turn.
    local agent_name = agent_cfg and agent_cfg.name
    local on_chunk = handler and handler.hooks and handler.hooks.on_chunk
    local on_start = handler and handler.hooks and handler.hooks.on_start
    local on_finish = handler and handler.hooks and handler.hooks.on_finish
    local on_drain = handler and handler.hooks and handler.hooks.on_drain

    -- Timing knobs: explicit opts win, then what M.load() resolved from config,
    -- then the module defaults.
    local timing = (handler and handler.timing) or {}
    local max_wait_seconds = num_or((opts and opts.max_wait_seconds) or timing.max_wait_seconds,
        DEFAULT_MAX_WAIT_SECONDS, 0)
    local poll_interval = num_or((opts and opts.poll_interval) or timing.poll_interval,
        DEFAULT_POLL_INTERVAL, 0.001)
    local now_fn = (opts and opts.now)
    local sleep_fn = (opts and opts.sleeper)

    local in_thought = false   -- currently inside a reasoning region?
    local started = false      -- on_start fired lazily on first token
    local pending = ""         -- text held back because it may end in a partial tag
    local held = ""            -- text queued while the handler is saturated
    local parked = false       -- handler declared itself behind
    local gave_up = false      -- cap exceeded: never park again for this printer
    local warned = false       -- at most ONE timeout warning per printer
    local waited_total = 0     -- wall-clock already spent parked
    -- Legitimate text that had to be thrown away because the handler parked
    -- exactly on a reasoning boundary. Purely diagnostic: see stats() below.
    local dropped_at_boundary = 0
    local boundary_warned = false  -- at most ONE discard notice per printer

    -- Safety valve: an empty marker would make string.find match at position 1
    -- forever and spin the scan loop below. With valid markers this never trips.
    local markers_ok = (#TAG_OPEN > 0 and #TAG_CLOSE > 0)

    --- True when on_chunk's return value means "I am saturated".
    -- Only an explicit false / { block = true } counts, so handlers that ignore
    -- the return value (the overwhelming majority) behave exactly as before.
    local function wants_block(result)
        if result == false then return true end
        return type(result) == "table" and result.block == true
    end

    --- Hand one fragment to on_chunk.
    -- @return boolean true when the handler asked to be parked
    local function emit(text)
        if not on_chunk or text == nil or text == "" then return false end
        local ok, ret, err = pcall(on_chunk, text, agent_name)
        if not ok then
            -- Log and CONTINUE: a bad handler must never abort the stream.
            pcall(function()
                logger.error("[STREAM_HANDLER] on_chunk error: " .. tostring(ret or err))
            end)
            return false
        end
        local block = wants_block(ret)
        -- Record saturation so on_token queues instead of feeding us more text.
        if block then parked = true end
        return block
    end

    --- Poll on_drain until the handler reports it has caught up.
    -- Three escape hatches, in order of importance: no on_drain at all (nothing to
    -- wait for), an error raised by the hook (treated as READY, logged), and the
    -- max_wait_seconds cap (warn once, then stay non-blocking forever).
    local function wait_for_drain()
        -- No on_drain hook => nothing to wait FOR. Clear the flag rather than
        -- leaving ourselves parked, or every later token would be swallowed.
        if not on_drain then parked = false return end
        -- Cap already exceeded: the tap is permanently non-blocking from here on,
        -- so never leave ourselves parked. Returning while parked would silently
        -- swallow the REST of the response into `held` instead of streaming it.
        if gave_up then parked = false return end
        local clock = get_clock()
        local now = now_fn or clock.now
        local nap = sleep_fn or clock.sleep
        while parked do
            local ok, ready = pcall(on_drain, agent_name)
            if not ok then
                pcall(function()
                    logger.error("[STREAM_HANDLER] on_drain error: " .. tostring(ready))
                end)
                parked = false
            elseif ready then
                parked = false
            else
                local t0 = now()
                pcall(nap, poll_interval)
                waited_total = waited_total + ((now() or t0) - (t0 or 0))
                if waited_total >= max_wait_seconds then
                    gave_up = true
                    parked = false
                    if not warned then
                        warned = true
                        pcall(function()
                            logger.warn(string.format(
                                "[STREAM_HANDLER] backpressure timed out after %.1fs; continuing without waiting",
                                max_wait_seconds))
                        end)
                    end
                end
            end
        end
    end

    --- Fire on_start once, lazily, on the first token of a response.
    local function ensure_started()
        if started then return end
        started = true
        if not on_start then return end
        pcall(on_start, agent_name)
    end

    --- Feed raw tagged text through the thinking-boundary tracker.
    -- @return string text NOT consumed (only non-empty when the handler parked
    --   mid-fragment; the caller re-queues it so nothing is ever dropped)
    local function feed(text)
        ensure_started()
        if not on_chunk or not markers_ok then return "" end
        local buf = pending .. text
        pending = ""
        while #buf > 0 do
            if not in_thought then
                local s, e = buf:find(TAG_OPEN, 1, true)
                if s then
                    if emit(buf:sub(1, s - 1)) then
                        -- Parked exactly at the reasoning boundary: enter thought
                        -- state and DISCARD the rest of this fragment. Re-queueing it
                        -- would replay reasoning to the handler later, once the tag
                        -- state is lost. Reasoning must NEVER leak.
                        -- The tradeoff is correct but was SILENT: post-reasoning text
                        -- riding in the same fragment vanished with no trace, so a TTS
                        -- user saw missing sentences and could not diagnose why. Count
                        -- it and say so ONCE (debug, not warn - under backpressure this
                        -- is expected behaviour, not an error).
                        local tail = buf:sub(e + 1)
                        dropped_at_boundary = dropped_at_boundary + #tail
                        if not boundary_warned then
                            boundary_warned = true
                            pcall(function()
                                logger.debug(string.format(
                                    "[STREAM_HANDLER] %d char(s) discarded at a reasoning boundary while parked",
                                    #tail))
                            end)
                        end
                        in_thought = true
                        return ""
                    end
                    buf = buf:sub(e + 1)
                    in_thought = true
                elseif ends_with_partial(buf, TAG_OPEN) then
                    -- Hold back the trailing fragment; it may complete the tag.
                    local keep = math.min(#buf, #TAG_OPEN - 1)
                    emit(buf:sub(1, #buf - keep))
                    pending = buf:sub(#buf - keep + 1)
                    return ""
                else
                    -- Delivered to on_chunk even though it asked us to park, so it
                    -- counts as CONSUMED. Returning it as leftover would make
                    -- on_token feed it a second time after the drain (duplicate).
                    emit(buf)
                    return ""
                end
            else
                local s, e = buf:find(TAG_CLOSE, 1, true)
                if s then
                    buf = buf:sub(e + 1)
                    in_thought = false
                elseif ends_with_partial(buf, TAG_CLOSE) then
                    local keep = math.min(#buf, #TAG_CLOSE - 1)
                    pending = buf:sub(#buf - keep + 1)
                    return ""
                else
                    -- Inside reasoning: swallow everything.
                    return ""
                end
            end
        end
        return ""
    end

    -- Accepts BOTH call conventions used across the codebase: printer(text)
    -- (llm_handler callback) and printer:on_token(text).
    -- The BASE printer always sees every token immediately - parking only holds
    -- back the handler tap, never the terminal.
    local function on_token(a, b)
        local t = (b ~= nil) and b or a
        if base and type(base.on_token) == "function" then base.on_token(t) end
        if t == nil then return end
        t = tostring(t)
        if parked then
            held = held .. t
            return
        end
        local leftover = feed(t)
        if #leftover > 0 then held = leftover end
        if parked then wait_for_drain() end
        -- Drain anything queued while we were parked, preserving arrival order.
        if not parked and #held > 0 then
            local queued = held
            held = ""
            local rest = feed(queued)
            if #rest > 0 then held = rest end
        end
    end

    local function flush()
        if base and type(base.flush) == "function" then base.flush() end
        -- Release any held-back tail (never a full tag body).
        if #pending > 0 and not in_thought then
            emit(pending)
        end
        pending = ""
        if #held > 0 then
            local queued = held
            held = ""
            local rest = feed(queued)
            if #rest > 0 then held = rest end
        end
        -- FINAL bounded drain wait: this is what makes the pipeline wait for the
        -- last sentence to finish being spoken before the next step advances.
        if parked then wait_for_drain() end
        if on_finish then
            pcall(on_finish, agent_name)
        end
    end

    -- `stats` is an ADDITIVE key: on_token/flush/__call are untouched, so every
    -- existing caller keeps working. It exists only so a user can tell "my TTS
    -- skipped a sentence" apart from "the model never said it".
    local printer = {
        on_token = on_token,
        flush = flush,
        stats = function() return { dropped_at_boundary = dropped_at_boundary } end,
    }
    setmetatable(printer, { __call = function(_, t) on_token(t) end })
    return printer
end

--- Wrap utils.stream_token_printer once so every printer gets the handler fan-out.
-- Idempotent: a second call is a no-op returning false.
-- @return boolean true when a wrapper was installed
function M.install(utils, config, logger)
    if not utils or type(utils.stream_token_printer) ~= "function" then return false end
    local orig = utils.stream_token_printer
    -- Functions cannot be indexed in Lua 5.4, so the idempotency flag lives in a
    -- weak-keyed registry instead of on the factory itself.
    if _wrapped[orig] then return false end
    local handler = M.load(config, logger)
    if not handler then
        -- Default behaviour: leave the factory completely untouched.
        return false
    end
    -- `orig` is passed explicitly so make_printer can never resolve the wrapper
    -- through utils.stream_token_printer and recurse into itself.
    local wrapped = function(agent_cfg)
        return M.make_printer(handler, agent_cfg, utils, logger, orig)
    end
    _wrapped[wrapped] = true
    utils.stream_token_printer = wrapped
    return true
end

--- Explicit documented no-op representing the DEFAULT state of the feature.
-- When no handler file exists, install() leaves utils.stream_token_printer
-- untouched, i.e. streaming behaves byte-identically to before this module.
-- @return always false
function M.stub_default(logger)
    if logger and type(logger.debug) == "function" then
        pcall(function()
            logger.debug("[STREAM_HANDLER] default stub: no handler installed, streaming unchanged")
        end)
    end
    return false
end

--- RESERVED / INERT extension point.
-- Intended for injecting tool documentation BEFORE the model invokes a tool.
-- Not wired into command execution yet - calling it changes nothing today.
-- Returns nil unless handler.hooks.on_tool_call exists, in which case the hook is
-- pcall-called and a returned (true, override_table) is honored.
-- @return table|nil override table, or nil
function M.call_tool_hook(handler, call, ctx)
    if not handler or not handler.hooks or type(handler.hooks.on_tool_call) ~= "function" then
        return nil
    end
    local ok, override, payload = pcall(handler.hooks.on_tool_call, call, ctx)
    if not ok then return nil end
    if override == true and type(payload) == "table" then
        return payload
    end
    return nil
end

return M
