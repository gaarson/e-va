-- Busted: per-step retry policy reaches executor; dedup/CB attributed to the real tool.
local ms = require("agent.multi_stage")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
describe("MSV5 per-step policy", function()
    setup(function()
        registry.register("mcp_ps_click", "click", "u",
            function() return { output = "clicked" } end, nil,
            { is_mutation = true, classify = function() return true end,
              ms = { target = "none", dedup = "exact", read_only = false, policy = { max_steps = 3, retry_on_fail = true } } },
            false, { mcp_parent = "mcp_ps" })
        registry.register("mcp_ps_see", "see", "u",
            function() return { output = "seen" } end, nil,
            { is_mutation = false, classify = function() return true end,
              ms = { target = "none", dedup = "none", read_only = true, policy = { max_steps = 3, retry_on_fail = false } } },
            false, { mcp_parent = "mcp_ps" })
    end)
    it("dedup uses last tool's own policy (none means no recording)", function()
        local ctx = { history = { A = { { role = "user", content = "TASK: see" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "mcp_ps_see" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } },
            circuit_breaker_state = {}, executed_commands = {} }
        function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
        function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
        function ctx:add_executed_command(cmd) table.insert(self.executed_commands, cmd) end
        function ctx:record_ms_outcome(t, ok, f)
            self.circuit_breaker_state[t] = self.circuit_breaker_state[t] or { failures = 0 }
            local e = self.circuit_breaker_state[t]
            if ok then e.failures = 0 else e.failures = e.failures + (f or 1) end
        end
        local deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
            llm = { send_request = function()
                return { choices = { { message = { content = "<REVIEW>\nVERDICT: APPROVE\n</REVIEW>" } } } }
            end },
            registry = { execute = function(cmd)
                return { output = "seen" }
            end },
        }
        local ex = require("multi_stage_executor").new(ctx, "A", {})
        local profile = registry.get_manifest("mcp_ps_see").ms
        ms.run_multi_stage_loop(ex, "A", {}, "see", "TEST", true,
            { tool_name = "mcp_ps_see", payload_hint = "h", success_criteria = "s", profile = profile },
            ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
        for _, cmd in ipairs(ctx.executed_commands) do
            assert.is_falsy(cmd:find("mcp_ps_see:", 1, true), "dedup=none tool must not be recorded")
        end
    end)
    it("CB per-tool: failure then success resets count to 0", function()
        local cb_calls = {}
        local ctx = { history = { A = { { role = "user", content = "TASK: click" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "mcp_ps_click" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } },
            circuit_breaker_state = {}, executed_commands = {} }
        function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
        function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
        function ctx:add_executed_command(cmd) table.insert(self.executed_commands, cmd) end
        function ctx:record_ms_outcome(t, ok, f)
            cb_calls[#cb_calls + 1] = { tool = t, ok = ok, fails = f }
        end
        local exec_count = 0
        local deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
            llm = { send_request = function()
                return { choices = { { message = { content = "<REVIEW>\nVERDICT: APPROVE\n</REVIEW>" } } } }
            end },
            registry = { execute = function(cmd)
                exec_count = exec_count + 1
                if exec_count == 1 then
                    return { output = "failed", signal = "FAILURE" }
                end
                return { output = "clicked" }
            end },
        }
        local ex = require("multi_stage_executor").new(ctx, "A", {})
        local profile = registry.get_manifest("mcp_ps_click").ms
        ms.run_multi_stage_loop(ex, "A", {}, "click", "TEST", true,
            { tool_name = "mcp_ps_click", payload_hint = "h", success_criteria = "s", profile = profile },
            ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
        -- Find the final recording for mcp_ps_click
        local found_final = false
        for _, c in ipairs(cb_calls) do
            if c.tool == "mcp_ps_click" then
                found_final = true
                -- Last call should be ok=true, fails=0 (success resets)
                assert.is_true(c.ok, "final tool must be marked ok on success")
                assert.equals(0, c.fails, "failures reset to 0 on success")
            end
        end
        assert.is_true(found_final, "record_ms_outcome must be called for the tool")
    end)
    it("CB per-tool: persistent failure records own count", function()
        local cb_calls = {}
        local ctx = { history = { A = { { role = "user", content = "TASK: click" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "mcp_ps_click" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } },
            circuit_breaker_state = {}, executed_commands = {} }
        function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
        function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
        function ctx:add_executed_command(cmd) table.insert(self.executed_commands, cmd) end
        function ctx:record_ms_outcome(t, ok, f)
            cb_calls[#cb_calls + 1] = { tool = t, ok = ok, fails = f }
        end
        local deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
            llm = { send_request = function()
                return { choices = { { message = { content = "<REVIEW>\nVERDICT: APPROVE\n</REVIEW>" } } } }
            end },
            registry = { execute = function(cmd)
                return { output = "always fails", signal = "FAILURE" }
            end },
        }
        local ex = require("multi_stage_executor").new(ctx, "A", {})
        local profile = registry.get_manifest("mcp_ps_click").ms
        ms.run_multi_stage_loop(ex, "A", {}, "click", "TEST", true,
            { tool_name = "mcp_ps_click", payload_hint = "h", success_criteria = "s", profile = profile },
            ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
        -- All calls for mcp_ps_click should be ok=false with fails >= 1
        local found = false
        for _, c in ipairs(cb_calls) do
            if c.tool == "mcp_ps_click" then
                found = true
                assert.is_false(c.ok, "failing tool must be marked not-ok")
                assert.is_true(c.fails >= 1, "failure count must be at least 1")
            end
        end
        assert.is_true(found, "record_ms_outcome must be called for failing tool")
    end)
end)
