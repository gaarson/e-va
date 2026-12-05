-- Busted: agent sees its own previous reasoning; worker keeps thinking in tail; intent survives rollback.
local builder = require("context.builder")
local manager = require("context.manager")
local ms = require("agent.multi_stage")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
local function mkctx()
    local ctx = { history={A={{role="user",content="TASK: do it"}}}, knowledge_base={}, pinned_files={},
        turn_requested_files={}, promoted_files={}, file_states={}, thoughts={}, last_actions={}, execution_plan={},
        search_history={}, images={}, images_loaded=false, last_sent_image_hashes={}, current_turn=5,
        flow_config={ storage={include_pinned_in_recency=true}, token_estimation={chars_per_token=3.5},
            context_injection={ reasoning_echo={enabled=true,max_thoughts=1,max_chars=200} } },
        config={ PROJECT_ROOT=".", AGENTS={A={allowed_tools={"shell"},prompt_file=nil}} } }
    function ctx:estimate_tokens(t) return math.ceil(#tostring(t or "")/3.5) end
    function ctx:add_file(p,c) self.knowledge_base[p]=c end
    function ctx:add_message(a,r,c,k) table.insert(self.history[a],{role=r,content=c,kind=k}) end
    function ctx:build_context(a,c,t) return builder.build_context(self,a,c,t) end
    function ctx:get_file_context() return "" end
    return ctx
end
describe("MSV5 reasoning continuity", function()
    it("recency echoes only the agent's own fresh reasoning", function()
        local ctx = mkctx()
        ctx._current_agent = "A" -- [MSV5:reasoning-echo] normally set by build_context
        manager.add_thought(ctx, 4, "MY ANALYSIS: use approach X", "A")
        manager.add_thought(ctx, 4, "OTHER AGENT THOUGHT", "B")
        local rec = builder.get_recency_block(ctx, {})
        assert.is_truthy(rec:find("your_previous_reasoning",1,true))
        assert.is_truthy(rec:find("MY ANALYSIS",1,true))
        assert.is_falsy(rec:find("OTHER AGENT THOUGHT",1,true))
    end)
    it("stale reasoning is not echoed", function()
        local ctx = mkctx(); ctx.current_turn = 50
        manager.add_thought(ctx, 4, "ANCIENT", "A")
        assert.is_falsy(builder.get_recency_block(ctx, {}):find("ANCIENT",1,true))
    end)
    it("worker tail keeps <thinking> between stages", function()
        local ctx = { history={A={{role="user",content="TASK: x"}}}, file_tree="", knowledge_base={}, thoughts={},
            config={ PROJECT_ROOT=".", AGENTS={A={allowed_tools={"shell"}}},
                LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000} } }
        function ctx:build_context() return {messages={{role="system",content="SYS"}}} end
        function ctx:add_message(a,r,c,k) table.insert(self.history[a],{role=r,content=c,kind=k}) end
        function ctx:add_executed_command() end
        local saw_thinking = false
        local n = 0
        local deps = {
            logger={info=function()end,warn=function()end,error=function()end},
            utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
                stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
            llm={send_request=function(_,msgs)
                n=n+1
                if n>1 then for _,m in ipairs(msgs) do
                    if type(m.content)=="string" and m.content:find("<thinking>",1,true) then saw_thinking=true end end end
                if n==1 then return {choices={{message={content="echo hi"}}}, full_reason="I decided to echo"} end
                return {choices={{message={content="<REVIEW>\nVERDICT: APPROVE\n</REVIEW>"}}}}
            end},
            registry={execute=function() return {output="hi"} end},
        }
        local ex = require("multi_stage_executor").new(ctx,"A",{})
        ms.run_multi_stage_loop(ex,"A",{},"t","TEST",true,
            {tool_name="shell",payload_hint="h",success_criteria="s",profile={},reasoning_excerpt="need to verify output"},
            ctx,{LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}},deps)
        assert.is_true(saw_thinking, "second stage must see the first stage's thinking")
        assert.is_truthy(ctx.history.A[#ctx.history.A].content:find("Agent intent: need to verify output",1,true))
    end)
end)