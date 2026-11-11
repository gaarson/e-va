-- Standalone test: generic multi-stage routing.
local registry = require("tool_registry")
local router = require("agent.ms_router")
registry.register("create_file", "create", "usage", function() return { output = "ok" } end)
registry.register("read_file", "read", "usage", function() return { output = "ok" } end)
local ctx = {
  history = { A = {
    { role = "user", content = "TASK: create the config file" },
    { role = "user", content = "[SHELL] ls output noise" },
  } },
  config = { AGENTS = { A = { allowed_tools = { "create_file", "read_file" } } } },
}
function ctx:is_duplicate_command() return false end
function ctx:add_message() end
function ctx:add_executed_command() end
local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "create_file" } }
local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
-- Test 1: create_file with payload must route to MS
local content = "I will create the config now.\n||| COMMAND |||\ncreate_file:a.txt\nhello world\n||| END_COMMAND |||"
local r = router.route(content, "A", cfg, ctx, config, {}, 1)
assert(r and r.action == "run", "FAIL: create_file with payload must route to MS")
assert(r.intent_params.file_path == "a.txt", "FAIL: file_path not extracted")
assert(r.task_desc:find("I will create the config now.", 1, true), "FAIL: agent reasoning was lost")
assert(r.task_desc:find("TASK: create the config file", 1, true), "FAIL: task anchor not used (tool output picked instead)")
-- Test 2: bare tool name must not route (doc request)
local bare = "||| COMMAND |||\ncreate_file\n||| END_COMMAND |||"
assert(router.route(bare, "A", cfg, ctx, config, {}, 1) == nil, "FAIL: bare tool name must not route (doc request)")
-- Test 3: non-MS tool must not route
local other = "||| COMMAND |||\nread_file:a.txt\n||| END_COMMAND |||"
assert(router.route(other, "A", cfg, ctx, config, {}, 1) == nil, "FAIL: non-MS tool must not route")
print("PASSED: test_ms_router")