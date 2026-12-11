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
    -- [MSV5:reasoning-echo] regression: the echo block must be emitted AFTER pinned file content.
    -- build_context hard-caps the whole recency string from the end, so an early echo block would
    -- starve user-pinned files out of the budget. This pins the ordering in place.
    it("emits pinned file content before the reasoning echo", function()
        local ctx = mkctx()
        ctx._current_agent = "A"
        manager.add_thought(ctx, 4, "MY ANALYSIS: use approach X", "A")
        ctx.pinned_files["a.lua"] = true
        ctx.knowledge_base["a.lua"] = "PINNED_BODY_MARKER"
        local rec = builder.get_recency_block(ctx, {})
        local pinned_at = rec:find("PINNED_BODY_MARKER", 1, true)
        local echo_at = rec:find("your_previous_reasoning", 1, true)
        assert.is_truthy(pinned_at, "pinned content must be present in the recency block")
        assert.is_truthy(echo_at, "reasoning echo must be present in the recency block")
        assert.is_true(pinned_at < echo_at,
            "pinned file content must precede <your_previous_reasoning> so it survives recency truncation")
    end)
    it("honors reasoning_echo.enabled = false", function()
        local ctx = mkctx()
        ctx._current_agent = "A"
        manager.add_thought(ctx, 4, "MY ANALYSIS: use approach X", "A")
        ctx.flow_config.context_injection.reasoning_echo.enabled = false
        assert.is_falsy(builder.get_recency_block(ctx, {}):find("your_previous_reasoning",1,true))
    end)
    -- [MSV5:reasoning-echo] max_chars is now an OPT-IN cap: nil / false / non-positive means the
    -- thought is replayed verbatim. A positive number still truncates with the '...[truncated]' suffix.
    it("replays the full thought when max_chars is not a positive number", function()
        local long = string.rep("TAIL_MARKER_", 60) -- 720 chars, far beyond the 200-char cap in mkctx()
        for _, opt_out in ipairs({ false, 0, -1 }) do
            local ctx = mkctx()
            ctx._current_agent = "A"
            manager.add_thought(ctx, 4, long, "A")
            ctx.flow_config.context_injection.reasoning_echo.max_chars = opt_out
            local rec = builder.get_recency_block(ctx, {})
            assert.is_truthy(rec:find("your_previous_reasoning",1,true), "echo must still be emitted for max_chars=" .. tostring(opt_out))
            assert.is_truthy(rec:find(long, 1, true), "full thought must survive verbatim for max_chars=" .. tostring(opt_out))
            assert.is_falsy(rec:find("...[truncated]", 1, true), "no truncation marker expected for max_chars=" .. tostring(opt_out))
        end
    end)
    it("still truncates when max_chars is a positive number", function()
        local ctx = mkctx()
        ctx._current_agent = "A"
        manager.add_thought(ctx, 4, string.rep("HEAD_", 200), "A") -- 1000 chars > 200 cap
        local rec = builder.get_recency_block(ctx, {})
        assert.is_truthy(rec:find("...[truncated]", 1, true), "positive max_chars must still truncate")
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