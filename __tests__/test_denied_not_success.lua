-- Busted: denial must not be reported as success, must not record dedup.
local ms = require("agent.multi_stage")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
require("ui").configure("silent")
local function run_case(exec_result)
  local ctx = { history = { A = { { role = "user", content = "TASK: x" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
    config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "shell" } } },
      LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } },
    executed_commands = {} }
  function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
  function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
  function ctx:add_executed_command(c) table.insert(self.executed_commands, c) end
  local deps = {
    logger = { info = function() end, warn = function() end, error = function() end },
    utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
      stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
    llm = { send_request = function() return { choices = { { message = { content = "echo hi" } } } } end },
    registry = { execute = function() return exec_result end },
  }
  local ex = require("multi_stage_executor").new(ctx, "A", {})
  local sig = ms.run_multi_stage_loop(ex, "A", {}, "t", "TEST", true,
    { tool_name = "shell", payload_hint = "h", success_criteria = "s", profile = {} },
    ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
  return sig, ctx
end
describe("MSV4 denied outcome", function()
  it("legacy denial text (no signal) is detected", function()
    local sig, ctx = run_case({ output = "\n[SYSTEM]: Command execution DENIED by user." })
    assert.equals("AUTO_LOOP", sig)
    local sum = ctx.history.A[#ctx.history.A].content
    assert.is_truthy(sum:find("NOT EXECUTED", 1, true))
    assert.is_falsy(sum:find("APPLIED TO DISK", 1, true))
    assert.equals(0, #ctx.executed_commands, "denied command must not be recorded as executed")
  end)
  it("DENIED signal is detected", function()
    local sig, ctx = run_case({ output = "nope", signal = "DENIED" })
    assert.equals("AUTO_LOOP", sig)
    assert.is_truthy(ctx.history.A[#ctx.history.A].content:find("NOT EXECUTED", 1, true))
    assert.equals(0, #ctx.executed_commands)
  end)
end)