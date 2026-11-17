local ms = require("agent.multi_stage")
describe("multi_stage recovery deps", function()
  local calls, deps, ctx, config
  before_each(function()
    calls = 0
    deps = {
        logger={info=function()end,warn=function()end,error=function()end},
        utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
            stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
        llm={send_request=function()calls=calls+1;return {choices={{message={content="ok"}}}}end},
        context_optimizer={shrink_max_tokens=function()return 1024 end},
    }
    ctx = {history={A={}}}
    config = {AGENT_DEFAULTS={min_max_tokens=1024},LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000},CONTEXT_FLOW={}}
  end)
  it("THINKING_ONLY must retry", function()
    local c1 = ms.recover_from_empty_response(ctx,"A",{params={}},config,{},nil,{},"THINKING_ONLY",deps)
    assert.equals("ok", c1)
    assert.is_true(calls >= 1, "THINKING_ONLY must call LLM")
  end)
  it("USER_INTERRUPT must NOT retry", function()
    local before = calls
    local c2 = ms.recover_from_empty_response(ctx,"A",{params={}},config,{},nil,{},"USER_INTERRUPT",deps)
    assert.is_nil(c2)
    assert.equals(before, calls, "USER_INTERRUPT must NOT call LLM")
  end)
end)