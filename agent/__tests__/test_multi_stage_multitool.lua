-- Busted: read-only multi-tool episode (tool switch inside next_action).
local ms = require("agent.multi_stage")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV3 multi-tool read-only episode", function()
  setup(function()
    for _, n in ipairs({"mcp_fake_go","mcp_fake_see"}) do
      registry.register(n, n, "usage", function(a) return {output=n..":"..tostring(a)} end, nil, {
        is_mutation=false, classify=function() return true end,
        ms={target="none",dedup="none",read_only=true,policy={max_steps=4}},
      }, false, { mcp_parent="mcp_fake" })
    end
  end)
  it("next_action can switch to an allowed read-only sibling", function()
    local ctx = { history={A={{role="user",content="TASK: browse"}}}, file_tree="", knowledge_base={}, thoughts={},
      config={PROJECT_ROOT=".",AGENTS={A={allowed_tools={"mcp_fake_go","mcp_fake_see"}}},
        LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}} }
    function ctx:build_context() return {messages={{role="system",content="SYS"}}} end
    function ctx:add_message(a,r,c) table.insert(self.history[a],{role=r,content=c}) end
    function ctx:add_executed_command() end
    local executed = {}
    local n = 0
    local deps = {
      logger={info=function()end,warn=function()end,error=function()end},
      utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
        stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
      llm={send_request=function(_,msgs)
        n=n+1
        if n==1 then
          return {choices={{message={content='mcp_fake_see:{"full":true}'}}}}
        end
        return {choices={{message={content="DONE"}}}}
      end},
      registry={execute=function(cmd) executed[#executed+1]=cmd; return {output="ok"} end},
    }
    local ex = require("multi_stage_executor").new(ctx,"A",{})
    local profile = registry.get_manifest("mcp_fake_go").ms
    local sig = ms.run_multi_stage_loop(ex,"A",{},"browse","TEST",true,
      {tool_name="mcp_fake_go",payload_hint="h",success_criteria="s",profile=profile,
       initial_payload='{"url":"x"}', episode_tools={"mcp_fake_go","mcp_fake_see"}},
      ctx,{LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}},deps)
    assert.equals("AUTO_LOOP", sig)
    assert.equals(2, #executed)
    assert.is_truthy(executed[1]:find("mcp_fake_go:",1,true))
    assert.is_truthy(executed[2]:find("mcp_fake_see:",1,true))
  end)
end)