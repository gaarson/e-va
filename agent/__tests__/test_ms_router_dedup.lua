local registry = require("tool_registry")
local router = require("agent.ms_router")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
local manager = require("context.manager")
describe("MS router dedup", function()
  local ctx, cfg, config, D2
  local function full(d) return "||| COMMAND |||\npatch:a.lua\n"..d.."\n||| END_COMMAND |||" end
  before_each(function()
    ctx = { history={A={{role="user",content="TASK: edit"}}}, config={AGENTS={A={allowed_tools={"patch"}}}}, executed_commands={}, ms_executed={} }
    function ctx:is_duplicate_command(c) for _,e in ipairs(self.executed_commands) do if e==c then return true end end return false end
    function ctx:is_ms_executed(k) return self.ms_executed[k]==true end
    function ctx:add_message() end
    cfg = {use_selective_multi_stage=true, multi_stage_tools={"patch"}}
    config = {LIMITS={MAX_CONTEXT=10000, RESERVED_OUTPUT=1000, SYSTEM_PROMPT_ESTIMATE=1000, CHARS_PER_TOKEN=3.5}}
    D2 = "<<<<<<< SEARCH\np\n=======\nq\n>>>>>>> REPLACE"
  end)
  it("bare re-declaration is blocked as duplicate", function()
    manager.add_ms_executed(ctx, "patch:a.lua")
    local r1 = router.route("||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
    assert.is_not_nil(r1)
    assert.equals("duplicate", r1.action)
  end)
  it("fresh payload passes even when bare is blocked", function()
    manager.add_ms_executed(ctx, "patch:a.lua")
    local r2 = router.route(full(D2), "A", cfg, ctx, config, {}, 1)
    assert.is_not_nil(r2)
    assert.equals("run", r2.action)
  end)
  it("after clear_ms_executed, bare is allowed again", function()
    manager.add_ms_executed(ctx, "patch:a.lua")
    manager.clear_ms_executed(ctx)
    local r3 = router.route("||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
    assert.is_not_nil(r3)
    assert.equals("run", r3.action)
  end)
  -- [MS-SHORTFORM] The duplicate-block notice must steer back to the SHORT FORM. It used to say
  -- "issue the FULL command with a new payload", which contradicted the manifest mandate and asked
  -- for a body the worker regenerates anyway.
  describe("duplicate-block guidance", function()
    local captured
    before_each(function()
      captured = {}
      function ctx:add_message(agent, role, content, kind)
        table.insert(captured, { agent = agent, role = role, content = content, kind = kind })
      end
    end)
    it("recommends the short form and never asks for a payload", function()
      manager.add_ms_executed(ctx, "patch:a.lua")
      local r = router.route("||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
      assert.is_not_nil(r)
      assert.equals("duplicate", r.action)
      assert.equals(1, #captured)
      local msg = captured[1].content
      assert.is_not_nil(msg:find("SAME SHORT FORM", 1, true))
      assert.is_not_nil(msg:find("NEVER paste file content", 1, true))
      assert.is_nil(msg:find("issue the FULL command", 1, true))
      -- The blocked command must still be echoed so the agent knows WHICH one was refused.
      assert.is_not_nil(msg:find("patch:a.lua", 1, true))
    end)
    it("mark_file_mutated clears the key so the same bare command runs again", function()
      manager.add_ms_executed(ctx, "patch:a.lua")
      manager.mark_file_mutated(ctx, "a.lua")
      local r = router.route("||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||", "A", cfg, ctx, config, {}, 1)
      assert.is_not_nil(r)
      assert.equals("run", r.action)
      assert.equals(0, #captured)
    end)
  end)
end)