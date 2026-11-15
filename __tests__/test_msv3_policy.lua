-- Busted: retry_on_fail policy, noise filtering, length-recovery restore.
local ms = require("agent.multi_stage")
local mse = require("multi_stage_executor")
local router = require("agent.ms_router")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV3 policy wiring", function()
  it("retry_on_fail=false turns execution failure into error without retry", function()
    local ctx = { config={PROJECT_ROOT=".",AGENTS={A={allowed_tools={"shell"}}},
      LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5}},
      knowledge_base={}, thoughts={} }
    local ex = mse.new(ctx,"A",{max_iterations=3})
    ex:start_task_with_intent("t","c","shell","h","s")
    ex.episode_policy = { retry_on_fail=false }
    local s1 = ex:feed_response("echo hi")
    assert.equals("execute", s1.stage)
    local s2 = ex:feed_execution_result({output="[ERROR] boom", signal="FAILURE"})
    assert.equals("error", s2.stage)
    assert.is_truthy(s2.message:find("retry_on_fail=false",1,true))
  end)
  it("tool output noise is not picked as task context", function()
    local ctx = { history={A={
        {role="user",content="TASK: real goal"},
        {role="user",content="\n[SUCCESS]: Created file a.txt (10 bytes)."},
      }}, config={AGENTS={A={allowed_tools={"create_file"}}}} }
    function ctx:is_duplicate_command() return false end
    function ctx:add_message() end
    local cfg={use_selective_multi_stage=true,multi_stage_tools={"create_file"}}
    local config={LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5}}
    local r = router.route("||| COMMAND |||\ncreate_file:a.txt\nhello\n||| END_COMMAND |||","A",cfg,ctx,config,{},1)
    assert.is_not_nil(r)
    assert.is_truthy(r.task_desc:find("TASK: real goal",1,true))
    assert.is_falsy(r.task_desc:find("[SUCCESS]",1,true))
  end)
  it("length-recovery bumps max_tokens then restores it", function()
    local ctx = { history={A={{role="user",content="TASK: x"}}}, file_tree="", knowledge_base={}, thoughts={},
      config={PROJECT_ROOT=".",AGENTS={A={allowed_tools={"shell"}}},
        LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5}} }
    function ctx:build_context() return {messages={{role="system",content="SYS"}}} end
    function ctx:add_message(a,r,c) table.insert(self.history[a],{role=r,content=c}) end
    function ctx:add_executed_command() end
    local agent_cfg = { params={ max_tokens=1024 } }
    local seen = {}
    local n = 0
    local deps = {
      logger={info=function()end,warn=function()end,error=function()end},
      utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
        stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
      llm={send_request=function(cfg)
        n=n+1; seen[n]=cfg.params.max_tokens
        if n==1 then return {choices={{message={content="echo hi"}}}} end
        if n==2 then return {choices={{message={content="par"}}}, finish_reason="length"} end
        if n==3 then return {choices={{message={content="echo hi"}}}} end
        return {choices={{message={content="<REVIEW>\nVERDICT: APPROVE\n</REVIEW>"}}}}
      end},
      registry={execute=function() return {output="hi"} end},
    }
    local ex = mse.new(ctx,"A",{})
    ms.run_multi_stage_loop(ex,"A",agent_cfg,"t","TEST",true,
      {tool_name="shell",payload_hint="h",success_criteria="s",profile={}},
      ctx,{LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}},deps)
    assert.equals(1024, agent_cfg.params.max_tokens, "must restore after episode")
    assert.is_true((seen[3] or 0) > 1024, "retry after length must use bumped max_tokens")
  end)
end)