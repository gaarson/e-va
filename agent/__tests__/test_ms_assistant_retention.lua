-- Busted test: assistant-message retention for the multi-stage lane.
-- Regression for [MSV8:cmd-echo]: the assistant reply that precedes a multi-stage
-- episode must keep its ||| COMMAND ||| block in history, so the agent can pair the
-- [MULTI-STAGE RESULT] report with the invocation it actually made.
-- NOTE: agent.turn is deliberately NOT required here; it pulls in socket, ui,
-- llm_handler and status_server at load time. Only the pure helper is exercised.
local router = require("agent.ms_router")

describe("MS Assistant Retention", function()
    it("preserves the command block byte-intact", function()
        local input = "Some reasoning here.\n\n||| COMMAND |||\npatch:docs/api.md\n||| END_COMMAND |||"
        local out = router.storage_content(input)

        assert.equals(input, out, "trimmed input must round-trip unchanged")

        local open_at = out:find("||| COMMAND |||", 1, true)
        local arg_at = out:find("patch:docs/api.md", 1, true)
        local close_at = out:find("||| END_COMMAND |||", 1, true)

        assert.is_truthy(open_at, "opening marker must survive")
        assert.is_truthy(arg_at, "command payload must survive")
        assert.is_truthy(close_at, "closing marker must survive")

        assert.is_true(open_at < arg_at, "marker must precede the command payload")
        assert.is_true(arg_at < close_at, "command payload must precede the closing marker")
        assert.is_truthy(out:find("Some reasoning here.", 1, true), "reasoning must survive too")
    end)

    it("trims leading and trailing whitespace only", function()
        local out = router.storage_content("\n\n   Some reasoning here.\n\n||| COMMAND |||\npatch:docs/api.md\n||| END_COMMAND |||\n\n  ")
        assert.equals("Some reasoning here.\n\n||| COMMAND |||\npatch:docs/api.md\n||| END_COMMAND |||", out)
        -- find() returns nil (not false) on no-match, so the negative checks must use is_falsy.
        assert.is_falsy(out:find("^%s"), "no leading whitespace")
        assert.is_falsy(out:find("%s$"), "no trailing whitespace")
    end)

    it("returns an empty string for nil", function()
        local out = router.storage_content(nil)
        assert.is_string(out)
        assert.equals("", out)
    end)

    it("returns an empty string for an empty string", function()
        local out = router.storage_content("")
        assert.is_string(out)
        assert.equals("", out)
    end)

    it("returns an empty string for whitespace-only input", function()
        local out = router.storage_content("   \n\t \n ")
        assert.equals("", out)
    end)
end)