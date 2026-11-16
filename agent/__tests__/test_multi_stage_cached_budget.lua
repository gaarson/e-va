-- Busted: cached-aware budget, honest readonly unfinished, dedup-on-success.
local ms = require("agent.multi_stage")
local mse = require("multi_stage_executor")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
local function ctx0()
  return { config={ PROJECT_ROOT=".", AGENTS={A={allowed_tools={"shell"}}},
    LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5} },
    knowledge_base={}, thoughts={} }
end
describe("MSV3 budget v2", function()
  it("subtracts cached tokens and disables heuristic after real usage", function()
    local ex = mse.new(ctx0(), "A", { budget_mode="fixed", max_tokens_per_task=1000 })
    ex.intent={TOOL="shell",raw="GOAL: t\nTOOL: shell"}; ex.intent_raw=ex.intent.raw
    ex.payload="echo"; ex.state=mse.STATES.REVIEWING; ex.iteration=1
    ex:account_usage(1000, 50, 900)
    assert.equals(150, ex.total_tokens_used)
    ex:account_usage(1000, 50, 950)
    assert.equals(250, ex.total_tokens_used)
    local step = ex:feed_response("<REVIEW>\nVERDICT: REVISE\nCORRECTION: x\n</REVIEW>")
    assert.equals("generate", step.stage, "250 < 1000 must not exhaust budget")
    assert.equals(250, ex.total_tokens_used, "heuristic must be disabled after real usage")
  end)
  it("readonly step cap without DONE is unfinished; explicit DONE is not", function()
    local ex = mse.new(ctx0(), "A", {})
    ex:start_readonly("g","shell","echo",{policy={max_steps=1}})
    local s = ex:feed_readonly_result({output="data"})
    assert.equals("done", s.stage); assert.is_true(s.unfinished)
    local ex2 = mse.new(ctx0(), "A", {})
    ex2:start_readonly("g","shell","echo",{policy={max_steps=3}})
    local s2 = ex2:feed_readonly_result({output="data"})
    assert.equals("next_action", s2.stage)
    local s3 = ex2:feed_next_action("DONE")
    assert.equals("done", s3.stage); assert.is_falsy(s3.unfinished)
  end)
  it("failed last execution does not record dedup; successful does", function()
    local function run(signal)
      local ctx = { history={A={{role="user",content="TASK: x"}}}, file_tree="", knowledge_base={}, thoughts={},
        config={PROJECT_ROOT=".",AGENTS={A={allowed_tools={"shell"}}},
          LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5}},
        executed_commands={} }
      function ctx:build_context() return {messages={{role="system",content="SYS"}}} end
      function ctx:add_message(a,r,c) table.insert(self.history[a],{role=r,content=c}) end
      function ctx:add_executed_command(c) table.insert(self.executed_commands,c) end
      local ex = { intent={TOOL="shell"}, file_path="" }
      function ex:start_task_with_intent() return {stage="generate",prompt="G"} end
      function ex:feed_response() return {stage="execute",tool="shell",payload="echo"} end
      function ex:feed_execution_result() return {stage="done",result="r",iterations=1} end
      function ex:save_state() end
      local deps = {
        logger={info=function()end,warn=function()end,error=function()end},
        utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
          stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
        llm={send_request=function() return {choices={{message={content="echo"}}}} end},
        registry={execute=function() return {output="out",signal=signal} end},
      }
      ms.run_multi_stage_loop(ex,"A",{},"t","TEST",true,
        {tool_name="shell",payload_hint="h",success_criteria="s",profile={dedup="exact"}},
        ctx,{LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}},deps)
      return #ctx.executed_commands
    end
    assert.equals(0, run("FAILURE"))
    assert.equals(1, run(nil))
  end)
end)