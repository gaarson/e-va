local registry = require("tool_registry")
local multi_stage = require("multi_stage_executor")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
describe("executor custom tool", function()
  local ctx, ex
  setup(function()
    registry.register("custom_tool", "custom", "usage", function() return {output="[OK]"} end, nil, {
        is_mutation = false,
        validate_payload = function(p) return p ~= "" end,
        ms = {
            target = "first_line", dedup = "target", read_only = true,
            policy = { max_steps = 3 },
            build_context = function(ctx, intent) return "<live_observation>DOM-HERE</live_observation>" end,
        },
    }, false)
  end)
  before_each(function()
    ctx = { config={ PROJECT_ROOT=".", AGENTS={ A={ allowed_tools={"custom_tool"} } } }, knowledge_base={}, thoughts={} }
    ex = multi_stage.new(ctx, "A", { file_path = "target.txt" })
  end)
  it("build_context hook is used in system context", function()
    local step = ex:start_task_with_intent("task","ctx","custom_tool","hint","criteria","target.txt")
    assert.is_truthy(step.system_context:find("DOM-HERE", 1, true), "build_context hook must be used")
  end)
  it("first_line tool reaches execute with target prepend", function()
    ex:start_task_with_intent("task","ctx","custom_tool","hint","criteria","target.txt")
    local s2 = ex:feed_response("PAYLOAD-BODY")
    assert.equals("execute", s2.stage, "custom first_line tool must reach execute")
    assert.equals("target.txt", s2.payload:sub(1, #"target.txt"), "first_line prepend must generalize")
  end)
  it("patch manifest has dedup=target", function()
    local pm = registry.get_manifest("patch")
    assert.is_not_nil(pm.ms)
    assert.equals("target", pm.ms.dedup)
  end)
end)