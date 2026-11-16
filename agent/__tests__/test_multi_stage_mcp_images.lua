-- Busted: MCP images inside worker tail + bare read-only autopilot.
local ms = require("agent.multi_stage")
local router = require("agent.ms_router")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV3 visual MCP cycle", function()
  setup(function()
    registry.register("mcp_fake_shot", "shot", "usage", function() return {output=""} end, nil, {
      is_mutation=false,
      classify=function() return true end,
      ms={ target="none", dedup="none", read_only=true, policy={max_steps=2} },
    }, false, { mcp_parent="mcp_fake" })
  end)
  it("exec_result.images are appended to worker tail without observe hook", function()
    local ctx = { history={A={{role="user",content="TASK: see"}}}, file_tree="", knowledge_base={}, thoughts={},
      config={PROJECT_ROOT=".",AGENTS={A={allowed_tools={"mcp_fake_shot"}}},
        LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}} }
    function ctx:build_context() return {messages={{role="system",content="SYS"}}} end
    function ctx:add_message(a,r,c) table.insert(self.history[a],{role=r,content=c}) end
    function ctx:add_executed_command() end
    local saw_image = false
    local deps = {
      logger={info=function()end,warn=function()end,error=function()end},
      utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
        stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
      llm={send_request=function(_,msgs)
        for _,m in ipairs(msgs) do
          if type(m.content)=="table" then
            for _,p in ipairs(m.content) do if p.type=="image_url" then saw_image=true end end
          end
        end
        return {choices={{message={content="DONE"}}}}
      end},
      registry={execute=function() return {output="", images={{base64_data="aGVsbG8=",mime_type="image/png"}}} end},
    }
    local ex = require("multi_stage_executor").new(ctx,"A",{})
    local profile = registry.get_manifest("mcp_fake_shot").ms
    local sig = ms.run_multi_stage_loop(ex,"A",{},"see","TEST",true,
      {tool_name="mcp_fake_shot",payload_hint="h",success_criteria="s",profile=profile,initial_payload="{}"},
      ctx,{LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}},deps)
    assert.equals("AUTO_LOOP", sig)
    assert.is_true(saw_image, "worker must SEE the screenshot in its tail")
    local sum = ctx.history.A[#ctx.history.A].content
    assert.is_truthy(sum:find("visual_attachments",1,true))
  end)
  it("bare read-only command with colon routes to autopilot with empty initial_payload", function()
    local ctx = { history={A={{role="user",content="TASK: x"}}},
      config={AGENTS={A={allowed_tools={"mcp_fake_shot"}}}} }
    function ctx:is_duplicate_command() return false end
    function ctx:add_message() end
    local cfg={use_selective_multi_stage=true,multi_stage_tools={"mcp_fake_shot"}}
    local config={LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000,CHARS_PER_TOKEN=3.5}}
    local r = router.route("||| COMMAND |||\nmcp_fake_shot:\n||| END_COMMAND |||","A",cfg,ctx,config,{},1)
    assert.is_not_nil(r); assert.equals("run", r.action)
    assert.equals("", r.intent_params.initial_payload)
  end)
end)