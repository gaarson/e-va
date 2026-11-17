-- Busted: MCP doc reveal via router.
local registry = require("tool_registry")

describe("mcp doc reveal via router", function()
  local ctx, cfg, config, router

  setup(function()
    registry.register("mcp_browser", "[MCP]", "", function() return {output=""} end, nil, nil, false,
        { is_mcp=true, mcp_commands={ {name="navigate",desc="go"} } })
    registry.register("mcp_browser_navigate", "go", "usage", function() return {output=""} end, nil, nil, false,
        { mcp_parent="mcp_browser" })
  end)

  before_each(function()
    -- Nuclear guard: clear preload (takes priority over loaded) + loaded, then reload.
    package.preload["utils"] = nil
    package.loaded["utils"] = nil
    package.loaded["agent.ms_router"] = nil
    router = require("agent.ms_router")
    ctx = { history={A={{role="user",content="TASK: x"}}}, config={AGENTS={A={allowed_tools={"mcp_browser*"}}}} }
    function ctx:is_duplicate_command() return false end
    function ctx:add_message() end
    cfg = { use_selective_multi_stage=true, multi_stage_tools={"mcp_browser","mcp_browser_navigate"} }
    config = { LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5} }
  end)

  it("doc-reveal must NOT route to MS", function()
    local doc = "||| COMMAND |||\nmcp_browser:navigate\n||| END_COMMAND |||"
    assert.is_nil(router.route(doc,"A",cfg,ctx,config,{},1))
  end)

  it("real MCP call must route", function()
    local exec = '||| COMMAND |||\nmcp_browser_navigate:{"url":"https://x"}\n||| END_COMMAND |||'
    local r = router.route(exec,"A",cfg,ctx,config,{},1)
    assert.is_not_nil(r)
    assert.equals("run", r.action)
  end)
end)