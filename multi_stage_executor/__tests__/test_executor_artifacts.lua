-- Busted: crystallized summary lists changed files as artifacts.
local mse = require("multi_stage_executor")
local registry = require("tool_registry")
describe("MSV4 artifacts", function()
    setup(function()
        registry.register("shell", "run shell", "usage", function() return { output = "" } end)
    end)
    it("lists files whose state changed during the episode", function()
        local ctx = {
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "shell" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } },
            knowledge_base = {}, thoughts = {}, file_states = { ["old.lua"] = "READ" }
        }
        local ex = mse.new(ctx, "A", {})
        ex:start_readonly("g", "shell", "echo", { policy = { max_steps = 1 } })
        ctx.file_states["new.lua"] = "RECENTLY_MODIFIED"
        ex:feed_readonly_result({ output = "data" })
        local c = ex:get_crystallized()
        assert.is_truthy(c:find("artifacts: new.lua", 1, true))
        assert.is_falsy(c:find("old.lua", 1, true))
    end)
    it("does not report artifacts when no files changed", function()
        local ctx = {
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "shell" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } },
            knowledge_base = {}, thoughts = {}, file_states = { ["old.lua"] = "READ" }
        }
        local ex = mse.new(ctx, "A", {})
        ex:start_readonly("g", "shell", "echo", { policy = { max_steps = 1 } })
        ex:feed_readonly_result({ output = "data" })
        local c = ex:get_crystallized()
        assert.is_falsy(c:find("artifacts:", 1, true))
    end)
end)