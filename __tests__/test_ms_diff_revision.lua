-- Busted: revision context sends diff instead of full file when shorter.
local mse = require("multi_stage_executor")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
describe("MSV4 diff-on-revision", function()
    it("second iteration context is a shorter diff", function()
        local full = string.rep("local line = 1\n", 200)
        local ctx = {
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "patch" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } },
            knowledge_base = { ["a.lua"] = full }, thoughts = {}
        }
        local ex = mse.new(ctx, "A", { file_path = "a.lua" })
        ex:start_task_with_intent("fix a.lua", "", "patch", "h", "s", "a.lua")
        local c1 = ex:build_generate_system_context()
        assert.is_truthy(c1:find("local line = 1", 1, true), "first iteration must contain full file content")
        assert.is_falsy(c1:find("--- a.lua", 1, true), "first iteration must NOT contain diff header")
        -- Simulate revision: change KB content and bump iteration
        ctx.knowledge_base["a.lua"] = full:gsub("local line = 1\n", "local line = 2\n", 1)
        ex.iteration = 2
        local c2 = ex:build_generate_system_context()
        assert.is_truthy(c2:find("--- a.lua", 1, true), "revision must contain diff header")
        assert.is_truthy(c2:find("+++ a.lua", 1, true), "revision must contain diff +++ header")
        assert.is_true(#c2 < #c1, "diff context must be shorter than full file context")
    end)
end)