-- Busted: terminal signal propagation + partial-mutation visibility.
local ms = require("agent.multi_stage")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
local function make_ctx()
  local ctx = {
    history = { A = { { role="user", content="TASK: demo" } } },
    file_tree = "", knowledge_base = {}, thoughts = {},
    config = { PROJECT_ROOT=".", AGENTS={ A={ allowed_tools={"delegate_plan","shell"} } },
      LIMITS={ MAX_CONTEXT=10000, RESERVED_OUTPUT=1000, SYSTEM_PROMPT_ESTIMATE=1000, CHARS_PER_TOKEN=3.5 } },
  }
  function ctx:build_context() return { messages={ {role="system",content="SYS"}, {role="user",content="TASK: demo"} } } end
  function ctx:add_message(a,r,c) table.insert(self.history[a], {role=r,content=c}) end
  function ctx:add_executed_command(c) self.executed_commands = self.executed_commands or {}; table.insert(self.executed_commands, c) end
  return ctx
end
local function make_deps(llm, reg)
  return {
    logger={info=function()end,warn=function()end,error=function()end},
    utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
      stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
    llm=llm, registry=reg,
  }
end
local config = { LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000} }
describe("MSV3 signals and partial visibility", function()
  it("propagates PIPELINE_NEXT_STAGE from delegate_plan through MS", function()
    local ctx = make_ctx()
    local ex = require("multi_stage_executor").new(ctx, "A", {})
    local n = 0
    local llm = { send_request=function()
      n = n + 1
      if n == 1 then return { choices={ { message={ content='{"plan":[{"file":"a.lua","instruction":"x"}],"memo":"m"}' } } } } end
      return { choices={ { message={ content="<REVIEW>\nVERDICT: APPROVE\n</REVIEW>" } } } }
    end }
    local reg = { execute=function() return { output="[SYSTEM]: Plan delegated successfully.", signal="PIPELINE_NEXT_STAGE" } end }
    local sig = ms.run_multi_stage_loop(ex,"A",{},"delegate","TEST",true,
      { tool_name="delegate_plan", payload_hint="h", success_criteria="s", profile={} },
      ctx, config, make_deps(llm, reg))
    assert.equals("PIPELINE_NEXT_STAGE", sig)
    local sum = ctx.history.A[#ctx.history.A].content
    assert.is_truthy(sum:find("STAGE ADVANCE REQUESTED", 1, true))
    assert.is_truthy(sum:find("DO NOT REPEAT THIS OPERATION", 1, true))
  end)
  it("error after a successful execution warns about partial state", function()
    local ctx = make_ctx()
    local ex = require("multi_stage_executor").new(ctx, "A", { max_iterations=1 })
    local n = 0
    local llm = { send_request=function()
      n = n + 1
      if n == 1 then return { choices={ { message={ content="echo hi" } } } } end
      return { choices={ { message={ content="<REVIEW>\nVERDICT: REVISE\nCORRECTION: nope\n</REVIEW>" } } } }
    end }
    local reg = { execute=function() return { output="hi" } end }
    local sig = ms.run_multi_stage_loop(ex,"A",{},"run","TEST",true,
      { tool_name="shell", payload_hint="h", success_criteria="s", profile={} },
      ctx, config, make_deps(llm, reg))
    assert.equals("ERROR", sig)
    local sum = ctx.history.A[#ctx.history.A].content
    assert.is_truthy(sum:find("[MULTI-STAGE ERROR]", 1, true))
    assert.is_truthy(sum:find("WARNING: 1 execution(s) already ran", 1, true))
  end)
end)