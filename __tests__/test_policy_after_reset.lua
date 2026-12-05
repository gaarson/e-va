-- Busted: retry_on_fail=false must survive start_* reset in the REAL runner path.
local ms = require("agent.multi_stage")
local mse = require("multi_stage_executor")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
require("ui").configure("silent")
describe("MSV4 policy wiring via runner", function()
  it("retry_on_fail=false survives start_* reset (no retry)", function()
    local ctx = { history = { A = { { role = "user", content = "TASK: x" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
      config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "shell" } } },
        LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } },
      executed_commands = {} }
    function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
    function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
    function ctx:add_executed_command(c) table.insert(self.executed_commands, c) end
    local exec_calls = 0
    local deps = {
      logger = { info = function() end, warn = function() end, error = function() end },
      utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
      llm = { send_request = function() return { choices = { { message = { content = "echo hi" } } } } end },
      registry = { execute = function() exec_calls = exec_calls + 1; return { output = "[ERROR] boom", signal = "FAILURE" } end },
    }
    local ex = mse.new(ctx, "A", { max_iterations = 3 })
    local sig = ms.run_multi_stage_loop(ex, "A", {}, "t", "TEST", true,
      { tool_name = "shell", payload_hint = "h", success_criteria = "s", profile = { policy = { retry_on_fail = false } } },
      ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
    assert.equals("ERROR", sig)
    assert.equals(1, exec_calls, "must NOT retry when retry_on_fail=false")
    assert.is_truthy(ctx.history.A[#ctx.history.A].content:find("retry_on_fail=false", 1, true))
  end)
end)