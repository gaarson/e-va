-- Busted: non-MCP episode groups; authorization intersection; ro first_line target survives.
local router = require("agent.ms_router")
local ms = require("agent.multi_stage")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
require("ui").configure("silent")

local config = {
    LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 },
    EPISODE_GROUPS = { research = { tools = { "grp_a", "grp_b" } } },
}

describe("MSV6 episode groups", function()
    setup(function()
        registry.register("grp_a", "a", "u", function() return { output = "A" } end, nil,
            { classify = function() return true end,
              ms = { target = "none", dedup = "none", read_only = true, policy = { max_steps = 3 }, episode_group = "research" } }, false)
        registry.register("grp_b", "b", "u", function() return { output = "B" } end, nil,
            { classify = function() return true end,
              ms = { target = "none", dedup = "none", read_only = true, policy = { max_steps = 3 } } }, false)
    end)

    it("router builds episode_tools from explicit group (no MCP parent)", function()
        local ctx = { history = { A = { { role = "user", content = "TASK: research" } } },
            config = { AGENTS = { A = { allowed_tools = { "grp_a", "grp_b" } } } } }
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "grp_a" }, allowed_tools = { "grp_a", "grp_b" } }
        local r = router.route('||| COMMAND |||\ngrp_a:{"q":1}\n||| END_COMMAND |||', "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        local tools = r.intent_params.episode_tools
        assert.is_not_nil(tools)
        assert.equals(2, #tools)
    end)

    it("group is intersected with allowed_tools", function()
        local ctx = { history = { A = { { role = "user", content = "TASK: x" } } },
            config = { AGENTS = { A = { allowed_tools = { "grp_a" } } } } }
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "grp_a" }, allowed_tools = { "grp_a" } }
        local r = router.route('||| COMMAND |||\ngrp_a:{"q":1}\n||| END_COMMAND |||', "A", cfg, ctx, config, {}, 1)
        assert.equals(1, #r.intent_params.episode_tools)
    end)

    it("runner executes a non-MCP research episode with tool switch", function()
        local ctx = { history = { A = { { role = "user", content = "TASK: research" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "grp_a", "grp_b" } } },
                LIMITS = config.LIMITS } }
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
                if n == 1 then return { choices = { { message = { content = 'grp_b:{"q":2}' } } } } end
                return { choices = { { message = { content = "DONE" } } } }
            end },
            registry = { execute = function(cmd) executed[#executed + 1] = cmd; return { output = "ok" } end },
        }
        local ex = require("multi_stage_executor").new(ctx, "A", {})
        local profile = registry.get_manifest("grp_a").ms
        local sig = ms.run_multi_stage_loop(ex, "A", {}, "research", "TEST", true,
            { tool_name = "grp_a", payload_hint = "h", success_criteria = "s", profile = profile,
              initial_payload = '{"q":1}', episode_tools = { "grp_a", "grp_b" } },
            ctx, config, deps)
        assert.equals("AUTO_LOOP", sig)
        assert.equals(2, #executed)
        assert.is_truthy(executed[2]:find("grp_b:", 1, true))
    end)
end)