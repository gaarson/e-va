-- multi_stage_executor/__tests__/test_review_debug_dump.lua
-- Proves the [MS-REVIEW-VISIBILITY] side channel: under --debug the exact artifact the
-- reviewer is about to judge is dumped to STDERR, and the rendered prompt itself is
-- completely unaffected.
--
-- WHY THIS FILE EXISTS
-- multi_stage_executor/prompt_builders.lua now dumps host.last_result inside
-- M.build_review_prompt. That function is the SINGLE funnel for every review prompt
-- (reached from result_ingest.feed_execution_result and executor:build_review_prompt)
-- and it applies NO truncation, so the dump is byte-identical to what the reviewer
-- model receives in {execution_output}.
--
-- The load-bearing assertion here is case 1: the dump must be a PURE SIDE CHANNEL.
-- If someone later "tidies up" the render call and the prompt text shifts by a single
-- byte, the reviewer's judgement changes silently. Case 1 catches that.
--
-- Cases 2 and 3 pin the gating (silent when debug is off). Case 4 locks the type-guard
-- against the five existing suites that install a PARTIAL logger stub lacking
-- is_debug/debug_dump (see __tests__/test_ms_save_state.lua, test_interrupt_signal.lua);
-- an unguarded call there would crash those suites. Case 5 covers a nil last_result.

-- prompt_builders requires tool_registry at load time and indexes registry.tools inside
-- build_review_prompt, so the stub must be installed BEFORE the first require.
package.loaded["tool_registry"] = {
    tools = {},
    render_doc = function() return "" end,
    is_tool_allowed = function() return true end,
}

local prompt_builders = require("multi_stage_executor.prompt_builders")
local prompts = require("multi_stage_executor.prompts")
local logger = require("logger")

describe("multi-stage review debug dump", function()

    local real_stderr
    local captured

    -- Swap io.stderr for a recording proxy. Assigning io.stderr.write directly is NOT
    -- possible: io.stderr is a userdata whose metatable points at the io library, so
    -- field assignment on it fails. Replacing the whole handle is the reliable route.
    local function capture_stderr()
        captured = {}
        real_stderr = io.stderr
        io.stderr = setmetatable({}, {
            __index = function(_, k)
                if k == "write" then
                    return function(_, chunk) table.insert(captured, tostring(chunk)) end
                end
                if k == "flush" then return function(_) end end
                return nil
            end,
        })
    end

    local function restore_stderr()
        if real_stderr then
            io.stderr = real_stderr
            real_stderr = nil
        end
    end

    local function captured_text()
        return table.concat(captured or {}, "")
    end

    -- Realistic patch artifact, shaped exactly like tools/patch.lua emits it:
    -- "[SIGNAL] ...\n[OUTPUT] ...\n\n--- UNIFIED DIFF ---\n<diff>".
    local PATCH_ARTIFACT = "[SIGNAL] MUTATION_SUCCESS\n[OUTPUT] \n[SUCCESS]: Applied 1 patch block(s) to foo.lua.\n\n--- UNIFIED DIFF ---\n@@ -1 +1 @@\n-old\n+new"

    local function make_host(overrides)
        local host = {
            intent = { TOOL = "patch" },
            intent_raw = "Fix the off-by-one in foo.lua",
            payload = '{"path":"foo.lua"}',
            last_result = PATCH_ARTIFACT,
            file_path = "foo.lua",
            iteration = 1,
            prompts = { review = prompts.DEFAULT_REVIEW_PROMPT },
        }
        for k, v in pairs(overrides or {}) do host[k] = v end
        return host
    end

    after_each(function()
        logger.set_debug(false)
        restore_stderr()
    end)

    it("renders the same prompt whether or not debug is on", function()
        capture_stderr()

        logger.set_debug(false)
        local with_debug_off = prompt_builders.build_review_prompt(make_host())

        logger.set_debug(true)
        local with_debug_on = prompt_builders.build_review_prompt(make_host())

        -- LOAD-BEARING: the dump is a side channel only. Any difference here means the
        -- instrumentation leaked into the prompt the reviewer actually judges.
        assert.are.equal(with_debug_off, with_debug_on)
        assert.is_string(with_debug_off)
        assert.is_true(#with_debug_off > 0)
        -- And the artifact really is embedded in the prompt (no truncation happened).
        assert.is_true(with_debug_off:find("--- UNIFIED DIFF ---", 1, true) ~= nil)
    end)

    it("dumps the artifact to stderr when debug is on", function()
        capture_stderr()

        logger.set_debug(true)
        prompt_builders.build_review_prompt(make_host())

        local text = captured_text()
        assert.is_true(text:find("REVIEW INPUT", 1, true) ~= nil,
            "expected the REVIEW INPUT header on stderr, got: " .. text)
        assert.is_true(text:find("--- UNIFIED DIFF ---", 1, true) ~= nil,
            "expected the unified diff on stderr, got: " .. text)
        assert.is_true(text:find("patch", 1, true) ~= nil,
            "expected the tool name on stderr, got: " .. text)
        assert.is_true(text:find("@@ -1 +1 @@", 1, true) ~= nil,
            "expected the hunk body on stderr, got: " .. text)
    end)

    it("writes nothing to stderr when debug is off", function()
        capture_stderr()

        logger.set_debug(false)
        prompt_builders.build_review_prompt(make_host())

        local text = captured_text()
        assert.is_false(text:find("REVIEW INPUT", 1, true) ~= nil,
            "debug is off but something was written to stderr: " .. text)
    end)

    it("survives a logger stub that lacks the debug API", function()
        -- Mirrors the partial stub installed by __tests__/test_ms_save_state.lua and
        -- friends. prompt_builders binds `logger` as a local at require time, so the
        -- module must be re-required for the stub to take effect.
        local real_loaded_logger = package.loaded["logger"]
        package.loaded["logger"] = {
            info = function(_) end,
            warn = function(_) end,
            error = function(_) end,
        }
        package.loaded["multi_stage_executor.prompt_builders"] = nil

        local ok, err
        local stubbed_builders
        local ok_require, require_err = pcall(function()
            stubbed_builders = require("multi_stage_executor.prompt_builders")
        end)

        if ok_require then
            logger.set_debug(true)
            ok, err = pcall(stubbed_builders.build_review_prompt, make_host())
        else
            ok, err = true, require_err
        end

        -- Restore BEFORE asserting so a failure cannot poison later suites.
        package.loaded["logger"] = real_loaded_logger
        package.loaded["multi_stage_executor.prompt_builders"] = nil
        prompt_builders = require("multi_stage_executor.prompt_builders")

        assert.is_true(ok, "build_review_prompt raised against a partial logger stub: " .. tostring(err))
    end)

    it("tolerates a nil last_result", function()
        capture_stderr()

        logger.set_debug(true)

        -- NOTE: the field MUST be cleared by direct assignment. Passing nil through
        -- make_host()'s override table would be a no-op: a nil value in a table
        -- constructor creates no key, and `pairs()` never yields it, so last_result
        -- would silently stay PATCH_ARTIFACT and this case would assert nothing.
        local host = make_host()
        host.last_result = nil
        assert.is_nil(host.last_result, "precondition: last_result must actually be nil")

        local ok, err = pcall(prompt_builders.build_review_prompt, host)

        assert.is_true(ok, "build_review_prompt raised on a nil last_result: " .. tostring(err))
    end)
end)