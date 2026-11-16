local registry = require("tool_registry")
local router = require("agent.ms_router")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
local manager = require("context.manager")
local ctx = { history={A={{role="user",content="TASK: edit"}}}, config={AGENTS={A={allowed_tools={"patch"}}}}, executed_commands={}, ms_executed={} }
function ctx:is_duplicate_command(c) for _,e in ipairs(self.executed_commands) do if e==c then return true end end return false end
function ctx:is_ms_executed(k) return self.ms_executed[k]==true end
function ctx:add_message() end
local cfg={use_selective_multi_stage=true,multi_stage_tools={"patch"}}
local config={LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5}}
local D2="<<<<<<< SEARCH\np\n=======\nq\n>>>>>>> REPLACE"
local function full(d) return "||| COMMAND |||\npatch:a.lua\n"..d.."\n||| END_COMMAND |||" end
manager.add_ms_executed(ctx,"patch:a.lua")
local r1=router.route("||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||","A",cfg,ctx,config,{},1)
assert(r1 and r1.action=="duplicate","bare re-declaration blocked")
local r2=router.route(full(D2),"A",cfg,ctx,config,{},1)
assert(r2 and r2.action=="run","fresh payload must pass")
manager.clear_ms_executed(ctx)
local r3=router.route("||| COMMAND |||\npatch:a.lua\n||| END_COMMAND |||","A",cfg,ctx,config,{},1)
assert(r3 and r3.action=="run","after plan-step clear, bare allowed again")
print("PASSED: test_msv2_dedup")