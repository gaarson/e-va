local registry = require("tool_registry")
local multi_stage = require("multi_stage_executor")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
registry.register("custom_tool", "custom", "usage", function() return {output="[OK]"} end, nil, {
    is_mutation = false,
    validate_payload = function(p) return p ~= "" end,
    ms = {
        target = "first_line", dedup = "target", read_only = true,
        policy = { max_steps = 3 },
        build_context = function(ctx, intent) return "<live_observation>DOM-HERE</live_observation>" end,
    },
}, false)
local ctx = { config={ PROJECT_ROOT=".", AGENTS={ A={ allowed_tools={"custom_tool"} } } }, knowledge_base={}, thoughts={} }
local ex = multi_stage.new(ctx, "A", { file_path = "target.txt" })
local step = ex:start_task_with_intent("task","ctx","custom_tool","hint","criteria","target.txt")
assert(step.system_context:find("DOM-HERE",1,true), "build_context hook must be used")
local s2 = ex:feed_response("PAYLOAD-BODY")
assert(s2.stage == "execute", "custom first_line tool must reach execute")
assert(s2.payload:sub(1, #"target.txt") == "target.txt", "first_line prepend must generalize")
local pm = registry.get_manifest("patch")
assert(pm.ms and pm.ms.dedup == "target")
print("PASSED: test_msv2_contract")