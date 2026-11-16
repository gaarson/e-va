local ms = require("agent.multi_stage")
local calls = 0
local deps = {
    logger={info=function()end,warn=function()end,error=function()end},
    utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
        stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
    llm={send_request=function()calls=calls+1;return {choices={{message={content="ok"}}}}end},
    context_optimizer={shrink_max_tokens=function()return 1024 end},
}
local ctx={history={A={}}}
local config={AGENT_DEFAULTS={min_max_tokens=1024},LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000},CONTEXT_FLOW={}}
local c1 = ms.recover_from_empty_response(ctx,"A",{params={}},config,{},nil,{},"THINKING_ONLY",deps)
assert(c1=="ok" and calls>=1, "THINKING_ONLY must retry")
local before = calls
local c2 = ms.recover_from_empty_response(ctx,"A",{params={}},config,{},nil,{},"USER_INTERRUPT",deps)
assert(c2==nil and calls==before, "USER_INTERRUPT must NOT retry")
print("PASSED: test_msv2_recovery")