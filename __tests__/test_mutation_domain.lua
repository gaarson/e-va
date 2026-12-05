-- Busted: external (MCP) mutations must not claim disk writes.
local ms = require("agent.multi_stage")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
describe("MSV5 mutation domain", function()
    setup(function()
        registry.register("mcp_dom_click", "click", "u",
            function() return { output = "clicked" } end, nil,
            { is_mutation = true, classify = function() return true end,
              ms = { target = "none", dedup = "none", read_only = false, mutation_domain = "external", policy = { max_steps = 2 } } },
            false, { mcp_parent = "mcp_dom" })
    end)
    it("mixed MCP episode summary says external, not disk", function()
        local ctx = { history = { A = { { role = "user", content = "TASK: click" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "mcp_dom_click" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } } }
        function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
        function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
        function ctx:add_executed_command() end
        local deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
            llm = { send_request = function() return { choices = { { message = { content = "DONE" } } } } end },
            registry = { execute = function() return { output = "clicked" } end },
        }
        local ex = require("multi_stage_executor").new(ctx, "A", {})
        local profile = registry.get_manifest("mcp_dom_click").ms
        ms.run_multi_stage_loop(ex, "A", {}, "click", "TEST", true,
            { tool_name = "mcp_dom_click", payload_hint = "h", success_criteria = "s", profile = profile, initial_payload = "{}" },
            ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
        local sum = ctx.history.A[#ctx.history.A].content
        assert.is_falsy(sum:find("APPLIED TO DISK", 1, true), "must NOT claim disk write for external tool")
        assert.is_truthy(sum:find("external state changed", 1, true), "must say external state changed")
    end)
    it("file tools still report disk domain", function()
        assert.equals("disk", registry.get_manifest("patch").ms.mutation_domain)
        assert.equals("disk", registry.get_manifest("create_file").ms.mutation_domain)
    end)
end)