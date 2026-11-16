-- Busted: ro failures tracked for CB; single retry honors retry_on_fail.
local mse = require("multi_stage_executor")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
local function ctx0()
  return { config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "shell" } } },
    LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } },
    knowledge_base = {}, thoughts = {} }
end
describe("MSV6 ro failure handling", function()
  it("failure retries once then errors; tool_failures tracked", function()
    local ex = mse.new(ctx0(), "A", {})
    ex:start_readonly("g", "shell", "echo", { policy = { max_steps = 5, retry_on_fail = true } })
    local s1 = ex:feed_readonly_result({ output = "boom", signal = "FAILURE" })
    assert.equals("execute", s1.stage, "first failure must retry")
    assert.equals(1, ex.tool_failures["shell"])
    local s2 = ex:feed_readonly_result({ output = "boom", signal = "FAILURE" })
    assert.equals("error", s2.stage, "second failure must error")
    assert.equals(2, ex.tool_failures["shell"])
  end)
  it("retry_on_fail=false errors immediately", function()
    local ex = mse.new(ctx0(), "A", {})
    ex:start_readonly("g", "shell", "echo", { policy = { max_steps = 5, retry_on_fail = false } })
    local s = ex:feed_readonly_result({ output = "boom", signal = "FAILURE" })
    assert.equals("error", s.stage)
    assert.equals(1, ex.tool_failures["shell"])
  end)
end)