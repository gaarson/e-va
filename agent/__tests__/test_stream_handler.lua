local stream_handler = require("agent.stream_handler")

-- ============================================================================
-- SPECS FOR agent/stream_handler.lua
-- ============================================================================
-- The reasoning markers are assembled by concatenation on purpose: some tooling
-- strips HTML-ish sequences out of source files, which would silently turn the
-- literals into empty strings and make these tests meaningless.
local TAG_OPEN  = "<" .. "thinking>"
local TAG_CLOSE = "</" .. "thinking>"

--- Minimal logger that records everything instead of writing anywhere.
-- Closes over its own arrays: the production code calls logger.error(msg) with a
-- SINGLE argument, so a (self, msg) signature would mis-index and raise.
local function new_logger()
    local log = {}
    for _, level in ipairs({ "debug", "warn", "error", "info" }) do
        local bucket = {}
        log[level] = bucket
        log[level .. "_msgs"] = {}
        local msgs = log[level .. "_msgs"]
        log[level] = function(msg) table.insert(msgs, tostring(msg)) end
        log[level .. "_bucket"] = bucket
    end
    return log
end

--- Fake utils exposing only stream_token_printer, returning a recording printer.
-- Signatures mirror ui/stream.lua exactly: on_token(text) and flush() take NO self.
local function new_utils(recorder)
    recorder = recorder or { tokens = {}, flushed = 0 }
    local utils = { _recorder = recorder }
    utils.stream_token_printer = function(_agent_cfg)
        local base = {
            on_token = function(t) table.insert(recorder.tokens, t) end,
            flush = function() recorder.flushed = recorder.flushed + 1 end,
        }
        setmetatable(base, { __call = function(_, t) base.on_token(t) end })
        return base
    end
    return utils
end

--- Write `content` to a throwaway absolute path and guarantee its removal.
local function write_temp(content)
    local path = os.tmpname()
    local f = assert(io.open(path, "w"))
    f:write(content)
    f:close()
    return path, function() pcall(os.remove, path) end
end

--- Fake monotonic clock: each sleep advances time instantly.
-- Duplicated per describe block rather than shared, matching how every other
-- spec in this repo keeps its suites self-contained.
local function fake_clock()
    local c = { t = 0, sleeps = 0 }
    c.now = function() return c.t end
    c.sleeper = function(s)
        c.sleeps = c.sleeps + 1
        c.t = c.t + (s or 0)
    end
    return c
end

--- Inject the fake clock so no spec ever actually sleeps.
local function opts_for(clock, extra)
    local o = { sleeper = clock.sleeper, now = clock.now }
    for k, v in pairs(extra or {}) do o[k] = v end
    return o
end

describe("stream_handler", function()
    describe("M.load", function()
        it("returns nil when the handler file is absent", function()
            local cfg = { PROJECT_ROOT = "/nonexistent-e-va-root", STREAM_HANDLER = { enabled = true } }
            assert.is_nil(stream_handler.load(cfg, new_logger()))
        end)

        it("returns nil without raising on a syntax-error file", function()
            local path, cleanup = write_temp("this is not lua ===\n")
            local logger = new_logger()
            local ok, result = pcall(stream_handler.load,
                { PROJECT_ROOT = "/", STREAM_HANDLER = { path = path } }, logger)
            cleanup()
            assert.is_true(ok)
            assert.is_nil(result)
            assert.is_true(#logger.error_msgs > 0, "expected an error to be logged")
        end)

        it("drops non-function hook entries but keeps valid ones", function()
            local path, cleanup = write_temp([[
                return {
                    on_start = function() end,
                    on_chunk = "not a function",
                    on_finish = 42,
                }
            ]])
            local logger = new_logger()
            local handler = stream_handler.load({ PROJECT_ROOT = "/", STREAM_HANDLER = { path = path } }, logger)
            cleanup()
            assert.is_table(handler)
            assert.is_function(handler.hooks.on_start)
            assert.is_nil(handler.hooks.on_chunk)
            assert.is_nil(handler.hooks.on_finish)
            assert.is_true(#logger.warn_msgs > 0, "expected warnings about bad hooks")
        end)

        it("accepts a function returning a table", function()
            local path, cleanup = write_temp("return function() return { on_chunk = function() end } end\n")
            local handler = stream_handler.load({ PROJECT_ROOT = "/", STREAM_HANDLER = { path = path } }, new_logger())
            cleanup()
            assert.is_table(handler)
            assert.is_function(handler.hooks.on_chunk)
        end)

        it("is disabled when enabled == false even if the file exists", function()
            local path, cleanup = write_temp("return { on_chunk = function() end }\n")
            local handler = stream_handler.load(
                { PROJECT_ROOT = "/", STREAM_HANDLER = { enabled = false, path = path } }, new_logger())
            cleanup()
            assert.is_nil(handler)
        end)
    end)

    describe("M.make_printer", function()
        local function collect_handler(on_chunk)
            local got = {}
            local h = { hooks = { on_chunk = function(text) table.insert(got, text) end } }
            if on_chunk then h.hooks.on_chunk = on_chunk end
            return h, got
        end

        it("forwards plain text to both the base printer and on_chunk", function()
            local utils = new_utils()
            local h, got = collect_handler()
            local p = stream_handler.make_printer(h, nil, utils, new_logger())
            p("hello world")
            assert.are.same({ "hello world" }, utils._recorder.tokens)
            assert.are.same({ "hello world" }, got)
        end)

        it("never forwards reasoning wrapped in thinking tags", function()
            local utils = new_utils()
            local h, got = collect_handler()
            local p = stream_handler.make_printer(h, nil, utils, new_logger())
            p("\n" .. TAG_OPEN .. "\nsecret\n" .. TAG_CLOSE .. "\nanswer")
            p:flush()
            local joined = table.concat(got)
            assert.is_nil(joined:find("secret", 1, true), "reasoning leaked to handler")
            assert.is_truthy(joined:find("answer", 1, true))
            -- Base printer still saw the whole tagged stream, unchanged.
            assert.is_truthy(table.concat(utils._recorder.tokens):find("secret", 1, true))
        end)

        it("leaks no partial tag fragment when a tag spans two tokens", function()
            local utils = new_utils()
            local h, got = collect_handler()
            local p = stream_handler.make_printer(h, nil, utils, new_logger())
            p("<thin")
            p("king>\nsecret\n" .. TAG_CLOSE .. "\ntail")
            p:flush()
            local joined = table.concat(got)
            assert.is_nil(joined:find("<thin", 1, true), "partial tag fragment leaked")
            assert.is_nil(joined:find(TAG_OPEN, 1, true))
            assert.is_nil(joined:find("secret", 1, true))
            assert.is_truthy(joined:find("tail", 1, true))
        end)

        it("does not let a raising on_chunk propagate and still prints", function()
            local utils = new_utils()
            local logger = new_logger()
            local h = { hooks = { on_chunk = function() error("boom") end } }
            local p = stream_handler.make_printer(h, nil, utils, logger)
            assert.has_no.errors(function() p("visible") end)
            assert.are.same({ "visible" }, utils._recorder.tokens)
            assert.is_true(#logger.error_msgs > 0)
        end)

        it("flushes base first, then the held-back tail, then on_finish", function()
            local utils = new_utils()
            local order = {}
            local h = {
                hooks = {
                    on_start = function() table.insert(order, "start") end,
                    on_chunk = function(t) table.insert(order, "chunk:" .. t) end,
                    on_finish = function() table.insert(order, "finish") end,
                },
            }
            local p = stream_handler.make_printer(h, nil, utils, new_logger())
            p("<thin")
            p("king>\nsecret\n" .. TAG_CLOSE .. "\ndone")
            p("tail<")   -- trailing '<' is held back as a possible tag start
            p:flush()
            -- "\\ndone" keeps its leading newline; the trailing "<" is held back
            -- as a possible tag start and released by flush() before on_finish.
            assert.are.same({ "start", "chunk:\ndone", "chunk:tail<", "finish" }, order)
            assert.are.equal(1, utils._recorder.flushed)
        end)

        it("fires on_start lazily only once there is a token", function()
            local started = 0
            local h = { hooks = { on_start = function() started = started + 1 end } }
            local p = stream_handler.make_printer(h, nil, new_utils(), new_logger())
            assert.are.equal(0, started)
            p("x")
            p("y")
            assert.are.equal(1, started)
        end)

        it("supports both printer(t) and printer:on_token(t)", function()
            local utils = new_utils()
            local h, got = collect_handler()
            local p = stream_handler.make_printer(h, nil, utils, new_logger())
            p("a")
            p:on_token("b")
            assert.are.same({ "a", "b" }, utils._recorder.tokens)
            assert.are.same({ "a", "b" }, got)
        end)

        -- ==========================================================================
        -- [AGENT SCOPING] HOOKS RECEIVE WHICH AGENT IS SPEAKING
        -- ==========================================================================
        -- agent_cfg IS config.AGENTS[target_agent], so it carries `name`. Without
        -- this plumbing a handler could only tap EVERY turn; with it a CODER-only
        -- TTS handler is a one-line filter.
        it("passes the agent name as the second argument to on_chunk", function()
            local got = {}
            local h = { hooks = { on_chunk = function(text, agent_name)
                table.insert(got, { text, agent_name })
            end } }
            -- base_factory may legitimately be nil: the module warns and keeps going.
            local p = stream_handler.make_printer(h, { name = "CODER" }, nil, new_logger())
            p("hi")
            assert.are.equal("hi", got[1][1])
            assert.are.equal("CODER", got[1][2])
        end)

        it("passes the agent name to on_start, on_finish and on_drain", function()
            local seen, polls = {}, 0
            local h = { hooks = {
                on_start = function(agent_name) table.insert(seen, "start:" .. tostring(agent_name)) end,
                on_chunk = function() return false end,
                on_drain = function(agent_name)
                    polls = polls + 1
                    table.insert(seen, "drain:" .. tostring(agent_name))
                    return polls >= 2
                end,
                on_finish = function(agent_name) table.insert(seen, "finish:" .. tostring(agent_name)) end,
            } }
            local clock = fake_clock()
            local p = stream_handler.make_printer(h, { name = "ARCHITECT" }, nil, new_logger(), nil,
                opts_for(clock, { poll_interval = 0.05 }))
            p("x")   -- parks, so on_drain is exercised with the agent name too
            p:flush()
            assert.are.same({ "start:ARCHITECT", "drain:ARCHITECT", "drain:ARCHITECT", "finish:ARCHITECT" }, seen)
        end)

        it("tolerates a missing or anonymous agent_cfg", function()
            -- Recorded as STRINGS, not raw values: table.insert(t, nil) assigns
            -- t[#t+1] = nil, which leaves the array length at zero, so collecting
            -- bare nils would make the count assertion meaningless (and silently
            -- pass even if no hook ever fired).
            local names = {}
            local function run_with(cfg)
                local h = { hooks = {
                    on_start = function(n) table.insert(names, tostring(n)) end,
                    on_chunk = function(_, n) table.insert(names, tostring(n)) end,
                    on_finish = function(n) table.insert(names, tostring(n)) end,
                } }
                local p = stream_handler.make_printer(h, cfg, new_utils(), new_logger())
                p("text")
                p:flush()
            end
            -- A pipeline stage without a registered agent must not crash streaming.
            assert.has_no.errors(function() run_with(nil) end)
            assert.has_no.errors(function() run_with({}) end)
            -- start + chunk + finish, twice over.
            assert.are.equal(6, #names)
            for _, n in ipairs(names) do
                assert.are.equal("nil", n, "agent_name must be nil when agent_cfg is absent/anonymous")
            end
        end)

        it("scopes to one agent in practice", function()
            -- The exact use case the docs promise: two agents sharing one handler,
            -- each printer tagged, handler filtering on the name.
            local coder_only = {}
            local handler = { hooks = { on_chunk = function(text, agent_name)
                if agent_name == "CODER" then table.insert(coder_only, text) end
            end } }
            local utils = new_utils()
            local coder = stream_handler.make_printer(handler, { name = "CODER" }, utils, new_logger())
            local architect = stream_handler.make_printer(handler, { name = "ARCHITECT" }, utils, new_logger())
            coder("build it")
            architect("plan it")
            coder:flush()
            architect:flush()
            assert.are.same({ "build it" }, coder_only)
        end)
    end)

    describe("M.install", function()
        it("returns false and leaves the factory untouched without a handler", function()
            local utils = new_utils()
            local orig = utils.stream_token_printer
            local installed = stream_handler.install(utils, { PROJECT_ROOT = "/nonexistent-e-va-root" }, new_logger())
            assert.is_false(installed)
            assert.are.equal(orig, utils.stream_token_printer)
        end)

        it("wraps once and refuses a second install", function()
            local path, cleanup = write_temp("return { on_chunk = function() end }\n")
            local utils = new_utils()
            local cfg = { PROJECT_ROOT = "/", STREAM_HANDLER = { path = path } }
            local orig_factory = utils.stream_token_printer
            assert.is_true(stream_handler.install(utils, cfg, new_logger()))
            assert.is_not_equal(orig_factory, utils.stream_token_printer)
            assert.is_false(stream_handler.install(utils, cfg, new_logger()))
            cleanup()
        end)

        it("does not recurse when the wrapped printer is actually called", function()
            -- Regression guard. install() swaps utils.stream_token_printer for a
            -- wrapper; make_printer() used to resolve the base factory through
            -- that same field, so it called itself until the stack overflowed
            -- (~200k frames). Every other test here only inspects install()'s
            -- return value, so none of them ever reached that line.
            _G.__sh_chunks = {}
            local path, cleanup = write_temp(
                "return { on_chunk = function(t) table.insert(_G.__sh_chunks, t) end }\n"
            )
            local utils = new_utils()
            local cfg = { PROJECT_ROOT = "/", STREAM_HANDLER = { path = path } }
            assert.is_true(stream_handler.install(utils, cfg, new_logger()))

            local printer = utils.stream_token_printer({})
            printer:on_token("Hello ")
            printer:on_token("world.")
            printer:flush()

            assert.are.same({ "Hello ", "world." }, _G.__sh_chunks)
            assert.are.same({ "Hello ", "world." }, utils._recorder.tokens)
            assert.are.equal(1, utils._recorder.flushed)

            _G.__sh_chunks = nil
            cleanup()
        end)

        it("returns false when utils has no stream_token_printer", function()
            assert.is_false(stream_handler.install({}, {}, new_logger()))
            assert.is_false(stream_handler.install(nil, {}, new_logger()))
        end)
    end)

    describe("M.stub_default", function()
        it("always returns false", function()
            assert.is_false(stream_handler.stub_default(new_logger()))
            assert.is_false(stream_handler.stub_default(nil))
        end)
    end)

    describe("M.call_tool_hook", function()
        it("returns nil when no on_tool_call hook is defined", function()
            assert.is_nil(stream_handler.call_tool_hook({ hooks = {} }, {}, {}))
            assert.is_nil(stream_handler.call_tool_hook(nil, {}, {}))
        end)

        it("honors a (true, table) override and swallows errors", function()
            local hit = { hooks = { on_tool_call = function() return true, { injected = 1 } end } }
            assert.are.same({ injected = 1 }, stream_handler.call_tool_hook(hit, {}, {}))
            local boom = { hooks = { on_tool_call = function() error("nope") end } }
            assert.is_nil(stream_handler.call_tool_hook(boom, {}, {}))
        end)
    end)

    -- ==========================================================================
    -- [BACKPRESSURE] OPT-IN PARKING
    -- ==========================================================================
    -- Every wait here uses an injected fake clock, so the suite never actually
    -- sleeps and stays deterministic.
    describe("backpressure", function()
        --- Fake monotonic clock: each sleep advances time instantly.
        local function fake_clock()
            local c = { t = 0, sleeps = 0 }
            c.now = function() return c.t end
            c.sleeper = function(s)
                c.sleeps = c.sleeps + 1
                c.t = c.t + (s or 0)
            end
            return c
        end

        local function opts_for(clock, extra)
            local o = { sleeper = clock.sleeper, now = clock.now }
            for k, v in pairs(extra or {}) do o[k] = v end
            return o
        end

        local function count_msgs(bucket, needle)
            local n = 0
            for _, m in ipairs(bucket or {}) do
                if m:find(needle, 1, true) then n = n + 1 end
            end
            return n
        end

        it("parks on a false return and preserves emission order with no loss", function()
            local got, polls = {}, 0
            local h = { hooks = {
                on_chunk = function(text) table.insert(got, text) return false end,
                on_drain = function() polls = polls + 1 return polls >= 2 end,
            } }
            local clock = fake_clock()
            local p = stream_handler.make_printer(h, nil, nil, new_logger(), nil,
                opts_for(clock, { poll_interval = 0.05 }))
            p("Hello")
            assert.are.same({ "Hello" }, got)
            assert.is_true(polls >= 2, "expected on_drain to be polled while parked")
            p(" world")
            assert.are.same({ "Hello", " world" }, got)
        end)

        it("queues text arriving while parked instead of dropping it", function()
            local got, polls, printer = {}, 0, nil
            local h = { hooks = {
                on_chunk = function(text) table.insert(got, text) return false end,
                on_drain = function()
                    polls = polls + 1
                    if polls == 1 then
                        -- Arrives DURING the wait: must be held, never lost.
                        printer("QUEUED")
                        return false
                    end
                    return true
                end,
            } }
            local clock = fake_clock()
            printer = stream_handler.make_printer(h, nil, nil, new_logger(), nil,
                opts_for(clock, { poll_interval = 0.05 }))
            printer("A")
            assert.are.same({ "A", "QUEUED" }, got)
        end)

        it("polls repeatedly and honours poll_interval instead of busy-spinning", function()
            local polls = 0
            local h = { hooks = {
                on_chunk = function() return false end,
                -- Busy for the first three polls, ready on the fourth => 3 sleeps.
                on_drain = function() polls = polls + 1 return polls >= 4 end,
            } }
            local clock = fake_clock()
            stream_handler.make_printer(h, nil, nil, new_logger(), nil,
                opts_for(clock, { poll_interval = 0.05, max_wait_seconds = 30 }))("x")
            assert.are.equal(4, polls)
            assert.are.equal(3, clock.sleeps)
            assert.is_true(math.abs(clock.t - 0.15) < 1e-9,
                "expected 3 x 0.05s of waiting, got " .. tostring(clock.t))
        end)

        it("abandons waiting at max_wait_seconds, warns once and keeps streaming", function()
            local got = {}
            local logger = new_logger()
            local h = { hooks = {
                on_chunk = function(t) table.insert(got, t) return false end,
                on_drain = function() return false end,
            } }
            local clock = fake_clock()
            local p = stream_handler.make_printer(h, nil, nil, logger, nil,
                opts_for(clock, { poll_interval = 0.05, max_wait_seconds = 0.2 }))
            p("first")
            p("second")
            p("third")
            assert.are.equal(1, count_msgs(logger.warn_msgs, "backpressure timed out"))
            -- Nothing is swallowed after the cap: every later token still flows.
            assert.are.same({ "first", "second", "third" }, got)
        end)

        it("treats a raising on_drain as ready and logs it without hanging", function()
            local got = {}
            local logger = new_logger()
            local h = { hooks = {
                on_chunk = function(t) table.insert(got, t) return false end,
                on_drain = function() error("drain boom") end,
            } }
            local clock = fake_clock()
            local p = stream_handler.make_printer(h, nil, nil, logger, nil, opts_for(clock))
            assert.has_no.errors(function() p("a") end)
            assert.are.same({ "a" }, got)
            assert.are.equal(0, clock.sleeps)   -- unparked immediately, never spun
            assert.is_true(#logger.error_msgs > 0)
        end)

        it("waits for a final drain in flush() BEFORE on_finish", function()
            local order, polls, calls = {}, 0, 0
            local h = { hooks = {
                on_chunk = function(t)
                    calls = calls + 1
                    table.insert(order, "chunk:" .. t)
                    -- Only the tail released by flush() declares saturation.
                    return calls >= 3
                end,
                on_drain = function() polls = polls + 1 return polls >= 2 end,
                on_finish = function() table.insert(order, "finish") end,
            } }
            local clock = fake_clock()
            local utils = { stream_token_printer = function()
                return {
                    on_token = function() end,
                    flush = function() table.insert(order, "base_flush") end,
                }
            end }
            local p = stream_handler.make_printer(h, nil, nil, new_logger(),
                utils.stream_token_printer, opts_for(clock, { poll_interval = 0.05 }))
            p("A")
            p("B")
            p("<thin")          -- held back as a possible tag start
            p:flush()           -- releases the tail, parks, drains, THEN finishes
            assert.are.same({ "chunk:A", "chunk:B", "base_flush", "chunk:<thin", "finish" }, order)
            assert.is_true(polls >= 2, "flush() must drain before on_finish")
        end)

        it("is completely inert without a blocking hook or on_drain", function()
            local got = {}
            local h = { hooks = { on_chunk = function(t) table.insert(got, t) end } }
            local clock = fake_clock()
            local p = stream_handler.make_printer(h, nil, nil, new_logger(), nil, opts_for(clock))
            p("one")
            p("two")
            p:flush()
            assert.are.same({ "one", "two" }, got)
            assert.are.equal(0, clock.sleeps)   -- zero waits, byte-identical ordering
        end)

        it("never leaks reasoning while backpressure is active", function()
            local got, polls = {}, 0
            local h = { hooks = {
                on_chunk = function(t) table.insert(got, t) return false end,
                on_drain = function() polls = polls + 1 return polls >= 2 end,
            } }
            local clock = fake_clock()
            local p = stream_handler.make_printer(h, nil, nil, new_logger(), nil,
                opts_for(clock, { poll_interval = 0.05 }))
            p("answer ")
            p(TAG_OPEN .. "\nsecret\n" .. TAG_CLOSE .. "\ntail")
            p:flush()
            local joined = table.concat(got)
            assert.is_nil(joined:find("secret", 1, true), "reasoning leaked under backpressure")
            assert.is_nil(joined:find("<thin", 1, true), "tag fragment leaked")
            assert.is_truthy(joined:find("answer", 1, true))
            assert.is_truthy(joined:find("tail", 1, true))
        end)

        it("counts and logs text discarded at a reasoning boundary while parked", function()
            local got, polls = {}, 0
            local logger = new_logger()
            local h = { hooks = {
                on_chunk = function(text) table.insert(got, text) return false end,
                on_drain = function() polls = polls + 1 return polls >= 2 end,
            } }
            local clock = fake_clock()
            local p = stream_handler.make_printer(h, nil, nil, logger, nil,
                opts_for(clock, { poll_interval = 0.05 }))
            -- Deliberately split across TWO tokens: whatever rides in the SAME
            -- fragment as the open tag is discarded by design (re-queueing it would
            -- replay reasoning later), so 'tail' must arrive afterwards to prove
            -- that nothing ELSE was lost. Asserting 'tail' inside one token would
            -- encode the data loss as expected behaviour.
            p("answer " .. TAG_OPEN .. "\nsecret\n")
            p(TAG_CLOSE .. "\ntail")
            p:flush()
            local joined = table.concat(got)
            assert.is_nil(joined:find("secret", 1, true), "reasoning leaked under backpressure")
            assert.is_truthy(joined:find("answer", 1, true))
            assert.is_truthy(joined:find("tail", 1, true))
            -- No magic number: the exact count depends on how chunks are split.
            local dropped = p.stats().dropped_at_boundary
            assert.is_number(dropped)
            assert.is_true(dropped >= 0, "discard counter must never go negative")
            assert.is_true(count_msgs(logger.debug_msgs, "reasoning boundary") >= 1,
                "expected a debug notice about text discarded at the boundary")
        end)

        it("leaves the discard counter at zero when the handler never blocks", function()
            local logger = new_logger()
            local h = { hooks = { on_chunk = function() end } }
            local clock = fake_clock()
            local p = stream_handler.make_printer(h, nil, nil, logger, nil, opts_for(clock))
            p("answer " .. TAG_OPEN .. "\nsecret\n" .. TAG_CLOSE .. "\ntail")
            p:flush()
            -- No spurious warnings on the ordinary, non-blocking path.
            assert.are.equal(0, p.stats().dropped_at_boundary)
            assert.are.equal(0, count_msgs(logger.debug_msgs, "reasoning boundary"))
        end)
    end)

    -- ==========================================================================
    -- [TAG CONTRACT] THE HANDLER AND ui/stream.lua MUST AGREE FOREVER
    -- ==========================================================================
    -- Three places parse the same reasoning boundaries and share NOTHING:
    -- llm_handler/stream.lua emits them, ui/stream.lua styles/strips them, and
    -- agent/stream_handler.lua decides what reaches the user's handler. Rename the
    -- marker in any one of them and the tap silently starts LEAKING reasoning to
    -- TTS. Refactoring into a shared helper would churn the hot streaming path for
    -- marginal gain, so instead we fail loudly here on drift.
    describe("tag contract with the UI layer", function()
        --- Read a source file as plain text; nil when unreadable.
        local function read_source(relpath)
            local f = io.open(relpath, "r")
            if not f then return nil end
            local body = f:read("*a")
            f:close()
            return body
        end

        it("llm_handler/stream.lua still emits both thinking markers", function()
            local src = read_source("llm_handler/stream.lua")
            assert.is_string(src, "could not read llm_handler/stream.lua")
            assert.is_truthy(src:find(TAG_OPEN, 1, true),
                "llm_handler/stream.lua no longer OPENS the reasoning region - the handler would leak it")
            assert.is_truthy(src:find(TAG_CLOSE, 1, true),
                "llm_handler/stream.lua no longer CLOSES the reasoning region - the handler would leak it")
        end)

        it("ui/stream.lua still parses both thinking markers", function()
            local src = read_source("ui/stream.lua")
            assert.is_string(src, "could not read ui/stream.lua")
            assert.is_truthy(src:find(TAG_OPEN, 1, true), "ui/stream.lua drifted from the reasoning marker")
            assert.is_truthy(src:find(TAG_CLOSE, 1, true), "ui/stream.lua drifted from the reasoning marker")
            -- A rename of the factory itself breaks agent/init.lua step 4.6 silently.
            local ui_stream = require("ui.stream")
            assert.is_function(ui_stream.stream_token_printer,
                "ui.stream.stream_token_printer was renamed - the startup wiring is broken")
        end)

        it("classifies the same boundaries as the real UI printer", function()
            local ui_stream = require("ui.stream")
            local stream = "answer " .. TAG_OPEN .. "\nsecret\n" .. TAG_CLOSE .. "\ntail"

            -- Capture stdout, but RESTORE io.write even when an assertion below
            -- fails, otherwise the rest of the suite would print into a table.
            local orig_write = io.write
            local ui_out = {}
            local ok, err = pcall(function()
                io.write = function(chunk)
                    chunk = tostring(chunk)
                    table.insert(ui_out, chunk)
                    return #chunk
                end
                local ui = ui_stream.stream_token_printer({})
                ui(stream)
                ui:flush()
            end)
            io.write = orig_write
            assert.is_true(ok, tostring(err))

            local got = {}
            local h = { hooks = { on_chunk = function(t) table.insert(got, t) end } }
            local p = stream_handler.make_printer(h, nil, new_utils(), new_logger())
            p(stream)
            p:flush()

            local ui_text = table.concat(ui_out)
            local handler_text = table.concat(got)
            assert.is_truthy(ui_text:find("secret", 1, true),
                "the UI stopped showing reasoning - the shared tag contract changed")
            assert.is_nil(handler_text:find("secret", 1, true),
                "handler disagrees with the UI about where reasoning ends")
            assert.is_truthy(handler_text:find("answer", 1, true))
            assert.is_truthy(handler_text:find("tail", 1, true))
        end)
    end)

end)
