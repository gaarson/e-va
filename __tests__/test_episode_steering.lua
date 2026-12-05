-- Busted: mid-episode steering - ESC correction appended to tail instead of aborting.
local ms = require("agent.multi_stage")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV5 episode steering", function()
    it("interrupt with correction continues the episode (TTY mode)", function()
        -- Stub TTY and interrupt capture
        local tty = require("ui.tty")
        local orig_is_tty = tty.is_tty
        tty.is_tty = true
        local interrupt = require("ui.interrupt")
        local orig_capture = interrupt.handle_interruption_with_capture
        interrupt.handle_interruption_with_capture = function(agent_name)
            return "use approach X instead"
        end
        local ctx = { history={A={{role="user",content="TASK: x"}}}, file_tree="", knowledge_base={}, thoughts={},
            config={ PROJECT_ROOT=".", AGENTS={A={allowed_tools={"shell"}}},
                LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000} } }
        function ctx:build_context() return {messages={{role="system",content="SYS"}}} end
        function ctx:add_message(a,r,c,k) table.insert(self.history[a],{role=r,content=c,kind=k}) end
        function ctx:add_executed_command() end
        local n = 0
        local saw_correction = false
        local deps = {
            logger={info=function()end,warn=function()end,error=function()end},
            utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
                stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
            llm={send_request=function(_,msgs)
                n=n+1
                if n>1 then for _,m in ipairs(msgs) do
                    if type(m.content)=="string" and m.content:find("USER CORRECTION DURING EPISODE",1,true) then
                        saw_correction=true end end end
                if n==1 then return {interrupted=true} end
                -- second call: normal response
                return {choices={{message={content="<REVIEW>\nVERDICT: APPROVE\n</REVIEW>"}}}}
            end},
            registry={execute=function() return {output="ok"} end},
        }
        local ex = require("multi_stage_executor").new(ctx,"A",{})
        local result = ms.run_multi_stage_loop(ex,"A",{},"t","TEST",true,
            {tool_name="shell",payload_hint="h",success_criteria="s",profile={}},
            ctx,{LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}},deps)
        -- Restore
        tty.is_tty = orig_is_tty
        interrupt.handle_interruption_with_capture = orig_capture
        assert.equals("AUTO_LOOP", result)
        assert.is_true(saw_correction, "second LLM call must see the correction in messages")
    end)
    it("interrupt without TTY aborts as before (no stdin read)", function()
        local tty = require("ui.tty")
        local orig_is_tty = tty.is_tty
        tty.is_tty = false
        local ctx = { history={A={{role="user",content="TASK: x"}}}, file_tree="", knowledge_base={}, thoughts={},
            config={ PROJECT_ROOT=".", AGENTS={A={allowed_tools={"shell"}}},
                LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000} } }
        function ctx:build_context() return {messages={{role="system",content="SYS"}}} end
        function ctx:add_message(a,r,c,k) table.insert(self.history[a],{role=r,content=c,kind=k}) end
        function ctx:add_executed_command() end
        local deps = {
            logger={info=function()end,warn=function()end,error=function()end},
            utils={trim=function(s)return (tostring(s):gsub("^%s*(.-)%s*$","%1"))end,
                stream_token_printer=function()return function()end end,flush_stream_buffer=function()end},
            llm={send_request=function(_,msgs)
                return {interrupted=true}
            end},
            registry={execute=function() return {output="ok"} end},
        }
        local ex = require("multi_stage_executor").new(ctx,"A",{})
        local result = ms.run_multi_stage_loop(ex,"A",{},"t","TEST",true,
            {tool_name="shell",payload_hint="h",success_criteria="s",profile={}},
            ctx,{LIMITS={MAX_CONTEXT=10000,RESERVED_OUTPUT=1000,SYSTEM_PROMPT_ESTIMATE=1000}},deps)
        tty.is_tty = orig_is_tty
        assert.equals("ERROR", result)
    end)
end)