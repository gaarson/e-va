-- Busted: mutation clears target dedup key; router unblocks short-form afterwards.
local manager = require("context.manager")
local router = require("agent.ms_router")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
describe("MSV6 dedup invalidation", function()
  it("mark_file_mutated clears matching keys (dots in path are literal)", function()
    local ctx = { ms_executed = {} }
    manager.add_ms_executed(ctx, "patch:src/main.c")
    manager.add_ms_executed(ctx, "patch:other.lua")
    manager.mark_file_mutated(ctx, "src/main.c")
    assert.is_falsy(manager.is_ms_executed(ctx, "patch:src/main.c"))
    assert.is_true(manager.is_ms_executed(ctx, "patch:other.lua"))
  end)
  it("router allows bare short-form after invalidation", function()
    local ctx = { history = { A = { { role = "user", content = "TASK: edit" } } },
      config = { AGENTS = { A = { allowed_tools = { "patch" } } } },
      executed_commands = {}, ms_executed = {} }
    function ctx:is_duplicate_command() return false end
    function ctx:is_ms_executed(k) return self.ms_executed[k] == true end
    function ctx:add_message() end
    function ctx:mark_file_mutated(p) manager.mark_file_mutated(self, p) end
    local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "patch" } }
    local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
    manager.add_ms_executed(ctx, "patch:a.lua")
    local r1 = router.route("||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
    assert.equals("duplicate", r1.action)
    ctx:mark_file_mutated("a.lua")
    local r2 = router.route("||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
    assert.equals("run", r2.action)
  end)
end)