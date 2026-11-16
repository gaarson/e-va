-- Busted: mutating multi-step episode with tool switch; per-step policy resolution.
local ms = require("agent.multi_stage")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
describe("MSV4 mixed episode", function()
    setup(function()
        registry.register("mcp_mix_click", "click", "u", function() return { output = "clicked" } end, nil,
            { is_mutation = true, classify = function() return true end,
              ms = { target = "none", dedup = "none", read_only = false, policy = { max_steps = 3, hitl_on_mutate = false } } },
            false, { mcp_parent = "mcp_mix" })
        registry.register("mcp_mix_see", "see", "u", function() return { output = "seen" } end, nil,
            { is_mutation = false, classify = function() return true end,
              ms = { target = "none", dedup = "none", read_only = true, policy = { max_steps = 3 } } },
            false, { mcp_parent = "mcp_mix" })
    end)
    it("mutating tool with max_steps>1 runs episode loop and can switch to read-only sibling", function()
        local ctx = { history = { A = { { role = "user", content = "TASK: browse" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "mcp_mix_click", "mcp_mix_see" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } } }
        function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
        function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
        function ctx:add_executed_command() end
        local executed, n = {}, 0
        local deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
            llm = { send_request = function()
                n = n + 1
                if n == 1 then return { choices = { { message = { content = 'mcp_mix_see:{"url":"x"}' } } } } end
                return { choices = { { message = { content = "DONE" } } } }
            end },
            registry = { execute = function(cmd) executed[#executed + 1] = cmd; return { output = "ok" } end },
        }
        local ex = require("multi_stage_executor").new(ctx, "A", {})
        local profile = registry.get_manifest("mcp_mix_click").ms
        local sig = ms.run_multi_stage_loop(ex, "A", {}, "browse", "TEST", true,
            { tool_name = "mcp_mix_click", payload_hint = "h", success_criteria = "s", profile = profile,
              initial_payload = "{}", episode_tools = { "mcp_mix_click", "mcp_mix_see" } },
            ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
        assert.equals("AUTO_LOOP", sig)
        assert.equals(2, #executed)
        assert.is_truthy(executed[1]:find("mcp_mix_click:", 1, true))
        assert.is_truthy(executed[2]:find("mcp_mix_see:", 1, true))
        local last_msg = ctx.history.A[#ctx.history.A].content
        assert.is_truthy(last_msg:find("steps=2", 1, true), "crystal must show real step count")
    end)
end)