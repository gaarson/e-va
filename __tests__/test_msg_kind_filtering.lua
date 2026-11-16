-- Busted: semantic kind filtering + snapshot persistence.
local manager = require("context.manager")
local router = require("agent.ms_router")
local registry = require("tool_registry")
describe("MSV4 msg kind", function()
    it("kind stored and tool output is not task context", function()
        local ctx = {
            history = {},
            flow_config = { storage = { max_history_messages = 100, max_history_tokens = 50000 }, compression = { max_tool_output_bytes = 4096 } },
            config = { AGENTS = { A = { allowed_tools = { "create_file" } } } }
        }
        manager.add_message(ctx, "A", "user", "TASK: real goal")
        manager.add_message(ctx, "A", "user", "Page content: <html>DOM snapshot</html>", "tool")
        assert.equals("tool", ctx.history.A[2].kind)
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "create_file" } }
        local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
        local r = router.route("||| COMMAND |||\ncreate_file:a.txt\nhello\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        assert.is_truthy(r.task_desc:find("TASK: real goal", 1, true))
        assert.is_falsy(r.task_desc:find("DOM snapshot", 1, true))
    end)
    it("engine messages are not task context", function()
        local ctx = {
            history = {},
            flow_config = { storage = { max_history_messages = 100, max_history_tokens = 50000 }, compression = { max_tool_output_bytes = 4096 } },
            config = { AGENTS = { A = { allowed_tools = { "create_file" } } } }
        }
        manager.add_message(ctx, "A", "user", "TASK: do something")
        manager.add_message(ctx, "A", "system", "[MULTI-STAGE RESULT] Tool: create_file. Iterations: 1.\nSTATUS: OK\nDone.", "engine")
        assert.equals("engine", ctx.history.A[2].kind)
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "create_file" } }
        local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
        local r = router.route("||| COMMAND |||\ncreate_file:b.txt\nworld\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        assert.is_truthy(r.task_desc:find("TASK: do something", 1, true))
        assert.is_falsy(r.task_desc:find("MULTI-STAGE RESULT", 1, true))
    end)
    it("kind survives snapshot round-trip", function()
        local ContextFlow = require("context_flow")
        local c = ContextFlow.new(nil, { PROJECT_ROOT = ".", AGENTS = { A = {} } })
        c:add_message("A", "user", "tool output here", "tool")
        local snap = c:snapshot()
        local c2 = ContextFlow.new(nil, { PROJECT_ROOT = ".", AGENTS = { A = {} } })
        assert.is_true(c2:load_from_snapshot(snap))
        assert.equals("tool", c2.history.A[1].kind)
    end)
    it("messages without kind still pass through (backward compat)", function()
        local ctx = {
            history = {},
            flow_config = { storage = { max_history_messages = 100, max_history_tokens = 50000 }, compression = { max_tool_output_bytes = 4096 } },
            config = { AGENTS = { A = { allowed_tools = { "create_file" } } } }
        }
        -- No kind set (old-style message)
        table.insert(ctx.history, {})
        ctx.history.A = { { role = "user", content = "TASK: legacy style" } }
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "create_file" } }
        local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
        local r = router.route("||| COMMAND |||\ncreate_file:c.txt\nx\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        assert.is_truthy(r.task_desc:find("TASK: legacy style", 1, true))
    end)
end)