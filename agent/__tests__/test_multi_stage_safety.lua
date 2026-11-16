-- Busted: MS lane safety parity (sanitizer + circuit breaker).
local ms = require("agent.multi_stage")
local router = require("agent.ms_router")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV3 safety parity", function()
  it("MS execute blocks dangerous shell via validate_command", function()
    local ctx = {
      history={ A={ {role="user",content="TASK: x"} } }, file_tree="", knowledge_base={}, thoughts={},
      config={ PROJECT_ROOT=".", AGENTS={ A={ allowed_tools={"shell"} } },
        LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5} },
    }
    function ctx:build_context() return { messages={ {role="system",content="SYS"} } } end
    function ctx:add_message(a,r,c) table.insert(self.history[a],{role=r,content=c}) end
    local executed = 0
    local deps = {
      logger={info=function()end,warn=function()end,error=function()end},
      utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
        stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
      llm={send_request=function() return {choices={{message={content="sudo ls"}}}} end},
      registry={execute=function() executed=executed+1; return {output="ok"} end},
    }
    local ex = require("multi_stage_executor").new(ctx,"A",{})
    local config={LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}}
    local sig = ms.run_multi_stage_loop(ex,"A",{},"t","TEST",true,
      {tool_name="shell",payload_hint="h",success_criteria="s",profile={}},ctx,config,deps)
    assert.equals("ERROR", sig)
    assert.equals(0, executed, "registry.execute must NOT run for blocked command")
    assert.is_truthy(ctx.history.A[#ctx.history.A].content:find("Command rejected",1,true))
  end)
  it("router respects CB cooldown and decays after it", function()
    local ctx = {
      history={A={{role="user",content="TASK: edit"}}},
      config={AGENTS={A={allowed_tools={"patch"}}}},
      circuit_breaker_state={ patch={failures=3,triggered_turn=1} },
      current_turn=2,
    }
    function ctx:is_duplicate_command() return false end
    function ctx:add_message() end
    local cfg={use_selective_multi_stage=true,multi_stage_tools={"patch"}}
    local config={CIRCUIT_BREAKER={enabled=true,cooldown_turns=5},
      LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5}}
    local cmd="||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||"
    local r1=router.route(cmd,"A",cfg,ctx,config,{},2)
    assert.is_not_nil(r1); assert.equals("circuit_breaker", r1.action)
    ctx.current_turn=6
    local r2=router.route(cmd,"A",cfg,ctx,config,{},6)
    assert.is_not_nil(r2); assert.equals("run", r2.action)
    assert.is_nil(ctx.circuit_breaker_state.patch.triggered_turn)
  end)
end)