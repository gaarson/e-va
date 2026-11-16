-- Busted: MS lane uses shared sanitizer + authorization (same rules as direct lane).
local ms = require("agent.multi_stage")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
require("ui").configure("silent")
local function run(tool, payload, allowed)
  local ctx = { history = { A = { { role = "user", content = "TASK: x" } } }, file_tree = "", knowledge_base = {}, thoughts = {},
    config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = allowed } },
      LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } } }
  function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
  function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
  local executed = 0
  local deps = {
    logger = { info = function() end, warn = function() end, error = function() end },
    utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
      stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
    llm = { send_request = function() return { choices = { { message = { content = payload } } } } end },
    registry = { execute = function() executed = executed + 1; return { output = "ok" } end },
  }
  local ex = { intent = { TOOL = tool } }
  function ex:start_task_with_intent() return { stage = "generate", prompt = "G" } end
  function ex:feed_response() return { stage = "execute", tool = tool, payload = payload } end
  function ex:feed_execution_result() return { stage = "done", result = "r", iterations = 1 } end
  function ex:save_state() end
  local sig = ms.run_multi_stage_loop(ex, "A", {}, "t", "TEST", true,
    { tool_name = tool, payload_hint = "h", success_criteria = "s", profile = {} },
    ctx, { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }, deps)
  return sig, executed, ctx.history.A[#ctx.history.A].content
end
describe("MSV4 sanitize parity", function()
  it("blocks /usr/sbin redirect (rule missing in old inline copy)", function()
    local sig, executed, sum = run("shell", "echo x >/usr/sbin/foo", { "shell" })
    assert.equals("ERROR", sig)
    assert.equals(0, executed)
    assert.is_truthy(sum:find("Command rejected", 1, true))
  end)
  it("blocks unauthorized tool", function()
    local sig, executed, sum = run("patch", "whatever", { "shell" })
    assert.equals("ERROR", sig)
    assert.equals(0, executed)
    assert.is_truthy(sum:find("Unauthorized", 1, true))
  end)
  it("allows valid shell", function()
    local sig, executed = run("shell", "echo ok", { "shell" })
    assert.equals("AUTO_LOOP", sig)
    assert.equals(1, executed)
  end)
end)