describe("Pipe stage must not pause on stdin without a TTY", function()
    local entered_stages = {}
    local input_calls = 0
    local original_os_exit = os.exit

    package.loaded["status_server"] = {
        poll = function() end,
        update_status = function(_) end,
    }

    local mock_ui = {
        pipeline_ui = {
            start_hitl_session = function(_) end,
            get_user_input = function(_)
                input_calls = input_calls + 1
                return "/go"
            end,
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

    local logger = {
        info = function() end,
        warn = function() end,
        error = function() end,
        log_final_dump = function() end,
    }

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
            { stage = "S", agents = { "CODER" }, mode = "pipe" },
        },
        PIPELINE_SETTINGS = { MAX_TURNS = 50, ABORT_ON_FATAL = true },
        AGENTS = { ARCHITECT = {}, CODER = {} },
        HANDOFF = { enabled = false },
    }

    before_each(function()
        for k in pairs(entered_stages) do entered_stages[k] = nil end
        input_calls = 0
        package.loaded["agent.pipeline"] = nil
        os.exit = function(code) error("__PIPELINE_EXIT__:" .. tostring(code)) end
    end)

    after_each(function()
        os.exit = original_os_exit
        package.loaded["ui.tty"] = nil
        package.loaded["agent.pipeline"] = nil
    end)

    it("never blocks on user input when there is no TTY", function()
        package.loaded["ui.tty"] = { is_tty = false }
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, function() return nil end, "/tmp/test_no_stdin_pause.json")
        assert.is_truthy(ok, "Pipeline should complete without pausing: " .. tostring(err))
        assert.equals(0, input_calls, "get_user_input must never be called without a TTY")
        assert.equals(1, #entered_stages, "The single pipe stage should be entered exactly once")
        assert.equals("S", entered_stages[1].name)
    end)

    it("still pauses for user input when a TTY is present", function()
        package.loaded["ui.tty"] = { is_tty = true }
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, function() return nil end, "/tmp/test_tty_pause.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        assert.is_true(input_calls >= 1, "TTY runs must still enter the interactive pause (got " .. input_calls .. ")")
    end)
end)