
-- Test: /back and /mode should NOT trigger the +1 stage increment or handoff.
-- Bug: PREV_STAGE/SWITCH_STAGE set current_stage_idx correctly, but the shared
-- `if stage_complete then` block unconditionally does +1 and runs handoff.

describe("Pipeline Stage Transition (back/mode)", function()

    -- Track which stages were entered via print_stage_header
    local entered_stages = {}
    local function reset_stages()
        for k in pairs(entered_stages) do entered_stages[k] = nil end
    end

    -- Mock status_server
    package.loaded["status_server"] = {
        poll = function() end,
        update_status = function(_) end,
    }

    -- Mock ui
    local mock_ui = {
        pipeline_ui = {
            start_hitl_session = function(_) end,
            get_user_input = function(_) return nil end,
            parse_command = function(input, config)
                input = (input or ""):gsub("^%s*(.-)%s*$", "%1")
                if input == "/back" then
                    return { action = "PREV_STAGE", message = "Going back." }
                elseif input == "/go" then
                    return { action = "NEXT_STAGE", message = "Next stage." }
                elseif input:sub(1, 6) == "/mode " then
                    local target = input:sub(7)
                    for i, s in ipairs(config.PIPELINE or {}) do
                        if tostring(s.stage) == target then
                            return { action = "SWITCH_STAGE", message = "Switched.", target_idx = i }
                        end
                    end
                    return { action = "ERROR", message = "Unknown stage: " .. target }
                elseif input == "/exit" then
                    return { action = "ABORT", message = "Aborted." }
                else
                    return { action = "MESSAGE", message = input }
                end
            end,
            print_help = function() end,
        },
        printer = {
            banner = function(_, _) end,
            line = function(_) end,
            highlight = function(_, _) end,
            auto_loop_message = function(_, _) end,
        },
        colors = { blue = "blue", cyan = "cyan" },
        print_stage_header = function(idx, total, name)
            table.insert(entered_stages, { idx = idx, name = name })
        end,
        print_success = function(_) end,
        print_warning = function(_) end,
        print_error = function(_) end,
        print_fatal_block = function(_) end,
    }
    package.loaded["ui"] = mock_ui

    -- Mock utils.strings
    package.loaded["utils.strings"] = {
        trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
    }

    -- Mock os.exit to raise a catchable error
    local original_os_exit = os.exit
    os.exit = function(code)
        error("__PIPELINE_EXIT__")
    end

    -- Minimal ctx mock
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
        }
    end

    local config = {
        PIPELINE = {
            { stage = "ARCHITECT", mode = "interactive", agents = {"ARCHITECT"} },
            { stage = "CODER",     mode = "interactive", agents = {"CODER"} },
            { stage = "REVIEWER",  mode = "interactive", agents = {"REVIEWER"} },
        },
        PIPELINE_SETTINGS = { MAX_TURNS = 50 },
        AGENTS = {
            ARCHITECT = {}, CODER = {}, REVIEWER = {},
        },
        HANDOFF = { enabled = true, clear_history = "full" },
    }

    local logger = { info = function() end, warn = function() end, error = function() end }
    local run_agent_turn_fn = function() return nil end

    before_each(function()
        reset_stages()
        -- Clear cached pipeline module so mocks take effect on re-require
        package.loaded["agent.pipeline"] = nil
        -- Re-mock os.exit (after_each may have restored it)
        os.exit = function(code)
            error("__PIPELINE_EXIT__")
        end
    end)
    after_each(function()
        os.exit = original_os_exit
    end)

    it("/back from stage 2 should land on stage 1, not stay at stage 2", function()
        -- Sequence: start at stage 1, /go to stage 2, /back to stage 1, /exit
        local input_queue = { "/go", "/back", "/exit" }
        local input_idx = 0
        mock_ui.pipeline_ui.get_user_input = function(_)
            input_idx = input_idx + 1
            return input_queue[input_idx] or "/exit"
        end
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_state.json")
        assert.is_falsy(ok)
        assert.truthy(tostring(err):find("__PIPELINE_EXIT__"))

        -- Expected: stage 1 (initial), stage 2 (after /go), stage 1 (after /back)
        -- BUG: with +1, after /back we get stage 2 again instead of stage 1
        assert.is_truthy(#entered_stages >= 3,
            "Expected at least 3 stage entries, got " .. #entered_stages)

        assert.equals(1, entered_stages[1].idx, "First entry should be stage 1")
        assert.equals(2, entered_stages[2].idx, "After /go should be stage 2")
        assert.equals(1, entered_stages[3].idx,
            string.format("After /back from stage 2 should land on stage 1 (got %d)",
                entered_stages[3].idx))
    end)

    it("/mode CODER from stage 1 should land on stage 2, not stage 3", function()
        -- Sequence: start at stage 1, /mode CODER (target=stage 2), /exit
        local input_queue = { "/mode CODER", "/exit" }
        local input_idx = 0
        mock_ui.pipeline_ui.get_user_input = function(_)
            input_idx = input_idx + 1
            return input_queue[input_idx] or "/exit"
        end

        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_state.json")

        assert.is_falsy(ok)
        assert.truthy(tostring(err):find("__PIPELINE_EXIT__"))

        -- Expected: stage 1 (initial), stage 2 (after /mode CODER)
        -- BUG: with +1, after /mode CODER we get stage 3 instead of stage 2
        assert.is_truthy(#entered_stages >= 2,
            "Expected at least 2 stage entries, got " .. #entered_stages)

        assert.equals(1, entered_stages[1].idx, "First entry should be stage 1")
        assert.equals(2, entered_stages[2].idx,
            string.format("After /mode CODER should land on stage 2 (got %d)",
                entered_stages[2].idx))
    end)

end)