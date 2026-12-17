describe("Pipe Mode Command Dispatch", function()
    local command_parser = require("ui.command_parser")
    it("should parse /messages as MESSAGES action", function()
        local result = command_parser.parse("/messages", nil)
        assert.equals("MESSAGES", result.action)
    end)
    it("should parse /status as STATUS action", function()
        local result = command_parser.parse("/status", nil)
        assert.equals("STATUS", result.action)
    end)
    it("should parse /help as HELP action", function()
        local result = command_parser.parse("/help", nil)
        assert.equals("HELP", result.action)
    end)
    it("should parse /exit as ABORT action", function()
        local result = command_parser.parse("/exit", nil)
        assert.equals("ABORT", result.action)
    end)
    it("should parse /quit as ABORT action", function()
        local result = command_parser.parse("/quit", nil)
        assert.equals("ABORT", result.action)
    end)
    it("should parse /go as NEXT_STAGE (not available in pipe)", function()
        local result = command_parser.parse("/go", nil)
        assert.equals("NEXT_STAGE", result.action)
    end)
    it("should parse /back as PREV_STAGE (not available in pipe)", function()
        local result = command_parser.parse("/back", nil)
        assert.equals("PREV_STAGE", result.action)
    end)
    it("should parse /discard as DISCARD action", function()
        local result = command_parser.parse("/discard", nil)
        assert.equals("DISCARD", result.action)
    end)
    it("should parse non-slash input as MESSAGE action", function()
        local result = command_parser.parse("fix the bug in main.lua", nil)
        assert.equals("MESSAGE", result.action)
        assert.equals("fix the bug in main.lua", result.message)
    end)
    it("should parse unknown /command as MESSAGE action", function()
        local result = command_parser.parse("/unknown_command", nil)
        assert.equals("MESSAGE", result.action)
    end)
    it("should handle whitespace-padded commands", function()
        local result = command_parser.parse("  /messages  ", nil)
        assert.equals("MESSAGES", result.action)
    end)
    it("should parse /mode with valid stage as SWITCH_STAGE", function()
        local config = { PIPELINE = { { stage = "CODER" }, { stage = "REVIEWER" } } }
        local result = command_parser.parse("/mode CODER", config)
        assert.equals("SWITCH_STAGE", result.action)
        assert.equals(1, result.target_idx)
    end)
    it("should parse /mode with invalid stage as ERROR", function()
        local config = { PIPELINE = { { stage = "CODER" } } }
        local result = command_parser.parse("/mode GHOST", config)
        assert.equals("ERROR", result.action)
    end)
end)
-- Test: pipe mode should complete stage when agent returns nil (conversation done)
describe("Pipeline Pipe Mode", function()
    local entered_stages = {}
    package.loaded["status_server"] = {
        poll = function() end,
        update_status = function(_) end,
    }
    local mock_ui = {
        pipeline_ui = {
            start_hitl_session = function(_) end,
            get_user_input = function(_) return nil end,
            print_help = function() end,
        },
        printer = {
            banner = function(_, _) end,
            line = function(_) end,
            highlight = function(_, _) end,
            auto_loop_message = function(_, _) end,
            pipe_marker = function(_) end,
        },
        colors = { blue = "", cyan = "" },
        print_stage_header = function(idx, total, name)
            table.insert(entered_stages, { idx = idx, name = name })
        end,
        print_success = function(_) end,
        print_warning = function(_) end,
        print_error = function(_) end,
        print_fatal_block = function(_) end,
    }
    package.loaded["ui"] = mock_ui
    package.loaded["utils.strings"] = {
        trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
    }
    local original_os_exit = os.exit
    local function make_ctx()
        return {
            history = {},
            knowledge_base = {},
            snapshot = function() return "{}" end,
            generate_handoff_memo = function(_, _) return "memo" end,
            set_handoff_memo = function(_, _) end,
            clear_history_for_stage = function(_, _) end,
            get_handoff_files = function(_) end,
            inject_handoff_files = function(_, _) end,
            add_message = function(self, agent, role, content)
                self.history[agent] = self.history[agent] or {}
                table.insert(self.history[agent], { role = role, content = content })
            end,
        }
    end
    local config = {
        PIPELINE = {
            { stage = "ARCHITECT", mode = "pipe", agents = {"ARCHITECT"} },
            { stage = "CODER",     mode = "pipe", agents = {"CODER"} },
        },
        PIPELINE_SETTINGS = { MAX_TURNS = 50, ABORT_ON_FATAL = true },
        AGENTS = { ARCHITECT = {}, CODER = {} },
        HANDOFF = { enabled = false },
    }
    -- [DEFECT 1 KNOCK-ON] These cases deliberately exercise the interactive pause path,
    -- so they must pin a TTY rather than inherit whatever TERM the harness happens to set.
    package.loaded["ui.tty"] = { is_tty = true }
    local logger = { info = function() end, warn = function() end, error = function() end }
    before_each(function()
        for k in pairs(entered_stages) do entered_stages[k] = nil end
        package.loaded["agent.pipeline"] = nil
        os.exit = function(code) error("__PIPELINE_EXIT__") end
    end)
    after_each(function()
        os.exit = original_os_exit
    end)
    it("pipe mode should complete stage when agent returns nil after AUTO_LOOPs", function()
        mock_ui.pipeline_ui.get_user_input = function(_) return "/go" end
        local call_count = 0
        local run_agent_turn_fn = function(agent_name, _, _, _, _, _)
            call_count = call_count + 1
            if call_count <= 2 then return "AUTO_LOOP" end
            return nil
        end
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_pipe_state.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        assert.equals(2, #entered_stages, "Both stages should be entered")
        assert.equals("ARCHITECT", entered_stages[1].name)
        assert.equals("CODER", entered_stages[2].name)
    end)
    it("pipe mode should complete stage on PIPELINE_NEXT_STAGE", function()
        mock_ui.pipeline_ui.get_user_input = function(_) return "/go" end
        local run_agent_turn_fn = function() return "PIPELINE_NEXT_STAGE" end
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_pipe_state2.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        assert.equals(2, #entered_stages)
    end)
    it("pipe mode should abort on ERROR when ABORT_ON_FATAL=true", function()
        local run_agent_turn_fn = function() return "ERROR" end
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_pipe_state3.json")
        assert.is_falsy(ok)
        assert.truthy(tostring(err):find("__PIPELINE_EXIT__"))
    end)
    -- Helper: creates a get_user_input function that returns queued values.
    -- Falls back to "/go" when exhausted (prevents accidental ABORT_DIRECT in tests).
    local function make_queued_input_queue(values)
        local idx = 0
        return function(_)
            idx = idx + 1
            if idx <= #values then return values[idx] end
            return "/go" -- safe fallback: advance stage
        end
    end
    it("pipe mode should NOT auto-advance when agent returns nil — waits for /go", function()
        local input_queue = make_queued_input_queue({"/go", "/go"})
        mock_ui.pipeline_ui.get_user_input = input_queue
        local call_count = 0
        local run_agent_turn_fn = function(agent_name, _, _, _, _, _)
            call_count = call_count + 1
            return nil -- agent finishes immediately
        end
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_pipe_state4.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        assert.equals(2, #entered_stages, "Both stages should be entered after /go")
        assert.equals("ARCHITECT", entered_stages[1].name)
        assert.equals("CODER", entered_stages[2].name)
    end)
    it("pipe mode should accept /status during pause without advancing", function()
        local input_queue = make_queued_input_queue({"/status", "/go", "/go"})
        mock_ui.pipeline_ui.get_user_input = input_queue
        local run_agent_turn_fn = function() return nil end
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_pipe_state5.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        assert.equals(2, #entered_stages, "Both stages should be entered after /go")
    end)
    it("pipe mode should accept a free-text message during pause, trigger agent turn, then return to pause", function()
        local input_queue = make_queued_input_queue({"do more work", "/go", "/go"})
        mock_ui.pipeline_ui.get_user_input = input_queue
        local call_count = 0
        local run_agent_turn_fn = function(agent_name, _, _, _, _, _)
            call_count = call_count + 1
            -- First call (Phase 1): return nil (agent done)
            -- Second call (after user message): return AUTO_LOOP once, then nil
            if call_count == 1 then return nil end
            if call_count == 2 then return "AUTO_LOOP" end
            return nil
        end
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_pipe_state6.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        -- Agent was called: 1 (phase1) + 2 (after message: AUTO_LOOP + nil) = 3 for stage 1
        -- Then stage 2: 1 call (phase1) = 1
        assert.is_true(call_count >= 3, "Agent should be called again after user message (got " .. call_count .. " calls)")
        assert.equals(2, #entered_stages)
    end)
    it("pipe mode should accept /back during pause to go to previous stage", function()
        -- Use a 2-stage pipeline; start at stage 2 by having stage 1 complete instantly
        local input_queue = make_queued_input_queue({"/go", "/back", "/go"})
        mock_ui.pipeline_ui.get_user_input = input_queue
        local run_agent_turn_fn = function() return nil end
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_pipe_state7.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        -- Stage 1 entered, /go advances to stage 2, /back goes back to stage 1
        -- So entered_stages should have: stage1, stage2, stage1 (again)
        assert.is_true(#entered_stages >= 3, "Should re-enter stage 1 after /back (got " .. #entered_stages .. " entries)")
        assert.equals("ARCHITECT", entered_stages[1].name)
        assert.equals("CODER", entered_stages[2].name)
        assert.equals("ARCHITECT", entered_stages[3].name)
    end)
end)