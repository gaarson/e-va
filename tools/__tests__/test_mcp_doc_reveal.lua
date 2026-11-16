local registry = require("tool_registry")
local router = require("agent.ms_router")
registry.register("mcp_browser", "[MCP]", "", function() return {output=""} end, nil, nil, false,
    { is_mcp=true, mcp_commands={ {name="navigate",desc="go"} } })
registry.register("mcp_browser_navigate", "go", "usage", function() return {output=""} end, nil, nil, false,
    { mcp_parent="mcp_browser" })
local ctx = { history={A={{role="user",content="TASK: x"}}}, config={AGENTS={A={allowed_tools={"mcp_browser*"}}}} }
function ctx:is_duplicate_command() return false end
function ctx:add_message() end
local cfg = { use_selective_multi_stage=true, multi_stage_tools={"mcp_browser","mcp_browser_navigate"} }
local config = { LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5} }
local doc = "||| COMMAND |||\nmcp_browser:navigate\n||| END_COMMAND |||"
assert(router.route(doc,"A",cfg,ctx,config,{},1) == nil, "doc-reveal must NOT route to MS")
local exec = '||| COMMAND |||\nmcp_browser_navigate:{"url":"https://x"}\n||| END_COMMAND |||'
local r = router.route(exec,"A",cfg,ctx,config,{},1)
assert(r and r.action=="run", "real MCP call must route")
print("PASSED: test_msv2_doc_reveal")