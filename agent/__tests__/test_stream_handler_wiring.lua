local stream_handler = require("agent.stream_handler")
local ui_stream = require("ui.stream")

-- ============================================================================
-- WIRING SPECS FOR agent/stream_handler.lua
-- ============================================================================
-- The unit spec (test_stream_handler.lua) exercises M.load / M.make_printer /
-- M.install against fake factories. That leaves the part that actually breaks
-- silently untested: does agent/init.lua "step 4.6" really swap the factory, and
-- does a MISSING handler file leave streaming byte-identical through the real
-- startup path?
--
-- Requiring agent/init.lua directly is not viable - it starts a status server,
-- hooks os.exit and loads the whole pipeline. So instead we test the CONTRACT
-- init.lua relies on, using the REAL ui/stream factory so the assertions cover
-- production behaviour rather than a mock.
--
-- IMPORTANT: M.install guards idempotency with a module-level weak registry keyed
-- on the factory function. Every spec here shares the SAME real
-- ui.stream.stream_token_printer object, so at most ONE successful wrapping
-- install can happen per process. Exactly one test below wraps; the missing-file
-- test returns early and registers nothing. Do not add a second wrapping test.

-- Built by concatenation on purpose: some tooling strips HTML-ish sequences out
-- of source files, which would turn these literals into empty strings and make
-- the reasoning assertions vacuously true.
local TAG_OPEN  = "<" .. "thinking>"
local TAG_CLOSE = "</" .. "thinking>"

--- Minimal logger recording everything instead of writing anywhere.
-- Duplicated from the unit spec rather than shared: spec files in this repo keep
-- their suites self-contained. Production calls logger.error(msg) with ONE arg,
-- so a (self, msg) signature would mis-index and raise.
local function new_logger()
    local log = {}
    for _, level in ipairs({ "debug", "warn", "error", "info" }) do
        local msgs = {}
        log[level .. "_msgs"] = msgs
        log[level] = function(msg) table.insert(msgs, tostring(msg)) end
    end
    return log
end

--- Build utils shaped EXACTLY like utils/init.lua:12-13, i.e. precisely what
-- agent/init.lua hands to stream_handler.install().
local function new_utils()
    return {
        stream_token_printer = ui_stream.stream_token_printer,
        flush_stream_buffer  = ui_stream.flush_stream_buffer,
    }
end

--- Write `content` to a throwaway absolute path and guarantee its removal.
local function write_temp(content)
    local path = os.tmpname()
    local f = assert(io.open(path, "w"))
    f:write(content)
    f:close()
    return path, function() pcall(os.remove, path) end
end

--- Read a project file as plain text; nil when unreadable.
local function read_source(relpath)
    local f = io.open(relpath, "r")
    if not f then return nil end
    local body = f:read("*a")
    f:close()
    return body
end

describe("stream_handler wiring (agent/init.lua step 4.6 contract)", function()

    it("missing handler file leaves the factory untouched", function()
        -- This is the byte-identical guarantee: no .e-va-conf/stream_handler.lua
        -- means the feature is disabled and NOT ONE function is swapped.
        local utils = new_utils()
        local orig = utils.stream_token_printer
        local installed = stream_handler.install(utils, {
            PROJECT_ROOT   = "/nonexistent-e-va-root",
            STREAM_HANDLER = { enabled = true },
        }, new_logger())
        assert.is_false(installed)
        -- Same FUNCTION OBJECT, not merely an equal-looking closure.
        assert.are.equal(orig, utils.stream_token_printer)
        assert.is_function(utils.stream_token_printer)
    end)

    it("install wraps and the wrapped printer drives the real UI factory without raising", function()
        local chunks = {}
        local path, cleanup = write_temp(
            "return { on_chunk = function(t) table.insert(_G.__sh_wiring_chunks, t) end }\n"
        )

        local utils = new_utils()
        local orig = utils.stream_token_printer
        local ok_install = stream_handler.install(utils, {
            PROJECT_ROOT   = "/",
            STREAM_HANDLER = { path = path },
        }, new_logger())
        -- Set the recorder only once the wrapper exists, so a failed install
        -- cannot leave the global dangling for later specs.
        _G.__sh_wiring_chunks = chunks
        assert.is_true(ok_install, "expected the wrapper to be installed")
        assert.is_not_equal(orig, utils.stream_token_printer)

        -- The real ui printer writes to stdout; capture it and RESTORE io.write
        -- before ANY assertion runs, otherwise a failing assert would hijack
        -- stdout for the rest of the suite. For the same reason the "did not
        -- raise" check is expressed as assert.is_nil(err) rather than
        -- assert.has_no.errors(...): the latter would have to wrap the very call
        -- whose stdout we still owe the suite.
        local orig_write = io.write
        local ok, err = pcall(function()
            local printer = utils.stream_token_printer({ name = "CODER" })
            printer("Hello" .. TAG_OPEN .. "\nsecret\n" .. TAG_CLOSE .. " world")
            printer:flush()
        end)
        io.write = orig_write
        cleanup()
        _G.__sh_wiring_chunks = nil

        assert.is_nil(err, "wrapped printer raised against the real UI factory: " .. tostring(err))
        assert.is_true(ok)

        local joined = table.concat(chunks)
        assert.is_truthy(joined:find("Hello", 1, true), "handler never saw the leading text")
        assert.is_truthy(joined:find("world", 1, true), "handler never saw the trailing text")
        assert.is_nil(joined:find("secret", 1, true), "reasoning leaked to the handler")
        assert.is_nil(joined:find("<thin", 1, true), "partial tag fragment leaked")
    end)

    it("every production call site terminates in flush", function()
        -- The final bounded drain (and therefore on_finish, and the last spoken
        -- sentence) only fires if each streaming call site flushes its printer.
        -- Cheap structural drift guard over the guarantee the docs promise.
        local sites = { "agent/turn.lua", "agent/stage_call.lua", "agent/recovery.lua" }
        for _, relpath in ipairs(sites) do
            local src = read_source(relpath)
            assert.is_string(src, "could not read " .. relpath)
            assert.is_truthy(src:find("flush_stream_buffer(", 1, true),
                relpath .. " no longer flushes its printer - "
                .. "the stream handler final drain will not fire")
        end
    end)
end)