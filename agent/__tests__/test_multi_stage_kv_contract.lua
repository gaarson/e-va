-- Busted test: KV-cache contract of the multi-stage episode runner.
local ms = require("agent.multi_stage")
require("ui").configure("silent")

describe("Multi-stage KV-cache contract", function()
    local BASE, ctx, exec, captured, deps, config

    before_each(function()
        BASE = {
            { role = "system", content = "SYSTEM PROMPT" },
            { role = "user",   content = "TASK: demo" },
        }
        ctx = {
            history = { A = { { role = "user", content = "TASK: demo" } } },
            file_tree = "",
            config = {},
        }
        function ctx:build_context()
            return { messages = { BASE[1], BASE[2] } }
        end
        function ctx:add_message(agent, role, content)
            table.insert(self.history[agent], { role = role, content = content })
        end
        function ctx:add_executed_command() end

        exec = { intent = { TOOL = "create_file" }, file_path = "a.txt", n = 0 }
        function exec:start_task_with_intent()
            return { stage = "generate", system_context = "CTX-1", prompt = "GEN-1" }
        end
        function exec:feed_response()
            self.n = self.n + 1
            if self.n == 1 then
                return { stage = "execute", tool = "create_file", payload = "a.txt\nhello" }
            end
            return { stage = "done", result = "written", iterations = 1 }
        end
        function exec:feed_execution_result()
            return { stage = "review", prompt = "REVIEW-1" }
        end
        function exec:save_state() end

        captured = {}
        deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = {
                trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end,
                flush_stream_buffer = function() end,
            },
            llm = {
                send_request = function(cfg, msgs, opts)
                    opts = opts or {}
                    assert.is_nil(opts.override_params and opts.override_params.chat_template_kwargs,
                        "chat_template_kwargs overridden mid-episode (breaks KV cache)")
                    table.insert(captured, msgs)
                    return { choices = { { message = { content = "RESP" } } } }
                end,
            },
            registry = { execute = function() return { output = "[OK] written" } end },
        }
        config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }
    end)

    it("returns AUTO_LOOP signal", function()
        local sig = ms.run_multi_stage_loop(exec, "A", {}, "task", "TEST", true,
            { tool_name = "create_file", payload_hint = "h", success_criteria = "s", file_path = "a.txt" },
            ctx, config, deps)
        assert.equals("AUTO_LOOP", sig)
    end)

    it("makes exactly 2 LLM calls (generate + review)", function()
        ms.run_multi_stage_loop(exec, "A", {}, "task", "TEST", true,
            { tool_name = "create_file", payload_hint = "h", success_criteria = "s", file_path = "a.txt" },
            ctx, config, deps)
        assert.equals(2, #captured)
    end)

    it("keeps message prefix stable across calls (KV-cache safe)", function()
        ms.run_multi_stage_loop(exec, "A", {}, "task", "TEST", true,
            { tool_name = "create_file", payload_hint = "h", success_criteria = "s", file_path = "a.txt" },
            ctx, config, deps)
        for i, msgs in ipairs(captured) do
            assert.is_true(#msgs >= 2, "message list too short at call " .. i)
            for j = 1, 2 do
                assert.equals(BASE[j].role, msgs[j].role, "prefix role changed at call " .. i .. ", msg " .. j)
                assert.equals(BASE[j].content, msgs[j].content, "prefix content changed at call " .. i .. ", msg " .. j)
            end
        end
    end)

    it("tail is append-only between consecutive calls", function()
        ms.run_multi_stage_loop(exec, "A", {}, "task", "TEST", true,
            { tool_name = "create_file", payload_hint = "h", success_criteria = "s", file_path = "a.txt" },
            ctx, config, deps)
        for i = 2, #captured do
            assert.is_true(#captured[i] > #captured[i - 1],
                "tail not append-only between calls " .. (i - 1) .. " and " .. i)
        end
    end)

    it("history grows by exactly 1 after rollback", function()
        local before = #ctx.history.A
        ms.run_multi_stage_loop(exec, "A", {}, "task", "TEST", true,
            { tool_name = "create_file", payload_hint = "h", success_criteria = "s", file_path = "a.txt" },
            ctx, config, deps)
        assert.equals(before + 1, #ctx.history.A)
    end)

    it("appends a MULTI-STAGE RESULT summary message", function()
        ms.run_multi_stage_loop(exec, "A", {}, "task", "TEST", true,
            { tool_name = "create_file", payload_hint = "h", success_criteria = "s", file_path = "a.txt" },
            ctx, config, deps)
        local last = ctx.history.A[#ctx.history.A]
        assert.is_truthy(last.content:find("%[MULTI%-STAGE RESULT%]", 1), "summary message missing")
    end)
end)