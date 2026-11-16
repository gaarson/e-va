-- Busted: max_tokens restored to nil when originally absent.
local ms = require("agent.multi_stage")
local registry = require("tool_registry")
describe("MSV4 tokens restore", function()
    setup(function()
        registry.register("shell", "run shell", "usage", function() return { output = "hi" } end)
    end)
    it("max_tokens nil is restored after length-recovery bump", function()
        local ctx = {
            history = { A = { { role = "user", content = "TASK: x" } } },
            file_tree = "", knowledge_base = {}, thoughts = {},
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "shell" } } },
                LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
        }
        function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
        function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
        function ctx:add_executed_command() end
        function ctx:is_duplicate_command() return false end
        local agent_cfg = { params = {} }
        local n = 0
        local deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
            llm = { send_request = function()
                n = n + 1
                if n == 1 then return { choices = { { message = { content = "par" } } }, finish_reason = "length" } end
                if n == 2 then return { choices = { { message = { content = "echo hi" } } } } end
                return { choices = { { message = { content = "<REVIEW>\nVERDICT: APPROVE\n</REVIEW>" } } } }
            end },
            registry = { execute = function() return { output = "hi" } end },
        }
        local multi_exec = require("multi_stage_executor").new(ctx, "A", {})
        ms.run_multi_stage_loop(multi_exec, "A", agent_cfg, "t", "TEST", true,
            { tool_name = "shell", payload_hint = "h", success_criteria = "s", profile = {} },
            ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
        assert.is_nil(agent_cfg.params.max_tokens, "must restore nil after episode")
    end)
end)