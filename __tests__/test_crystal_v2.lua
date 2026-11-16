-- Busted: crystal shows domain, tool chain, follow_ups.
local mse = require("multi_stage_executor")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
local function ctx0()
  return { config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "shell" } } },
    LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } },
    knowledge_base = {}, thoughts = {}, file_states = {} }
end
describe("MSV6 crystal v2", function()
  it("domain + tools chain after switch", function()
    local ex = mse.new(ctx0(), "A", {})
    ex:start_readonly("g", "shell", "echo", { policy = { max_steps = 3 }, mutation_domain = "external" })
    ex.episode_tools = { "shell", "read_file" }
    ex:feed_readonly_result({ output = "data" })
    ex:feed_next_action('read_file:a.txt')
    ex:feed_readonly_result({ output = "content" })
    local done = ex:feed_next_action("DONE")
    assert.equals("done", done.stage)
    local c = ex:get_crystallized()
    assert.is_truthy(c:find("domain=external", 1, true))
    assert.is_truthy(c:find("tools: read_file -> shell", 1, true))
  end)
  it("follow_ups from last reviewer correction", function()
    local ex = mse.new(ctx0(), "A", {})
    ex:start_readonly("g", "shell", "echo", { policy = { max_steps = 1 } })
    ex.review = { correction = "verify the output with a test" }
    ex:feed_readonly_result({ output = "data" })
    assert.is_truthy(ex:get_crystallized():find("follow_ups: verify the output", 1, true))
  end)
end)