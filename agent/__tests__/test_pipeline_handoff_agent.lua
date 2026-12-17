describe("Pipeline handoff memo must be built for the resolved stage agent", function()
    local entered_stages = {}
    local memo_agents = {}
    local original_os_exit = os.exit

    package.loaded["status_server"] = {
        poll = function() end,
        update_status = function(_) end,
    }

    local mock_ui = {
        pipeline_ui = {
            start_hitl_session = function(_) end,
            get_user_input = function(_) return "/go" end,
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
    -- The pause path is exercised deliberately, so pin a TTY instead of inheriting TERM.
    package.loaded["ui.tty"] = { is_tty = true }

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
            generate_handoff_memo = function(self, agent, agent_cfg)
                table.insert(memo_agents, agent)
                return "memo-for:" .. tostring(agent)
            end,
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
            { stage = "PLAN",  agents = { "CODER" },     mode = "pipe" },
            { stage = "BUILD", agents = { "REVIEWER" }, mode = "pipe" },
        },
        PIPELINE_SETTINGS = { MAX_TURNS = 50, ABORT_ON_FATAL = true },
        AGENTS = { ARCHITECT = {}, CODER = {}, REVIEWER = {} },
        HANDOFF = { enabled = true, clear_history = false },
    }

    before_each(function()
        for k in pairs(entered_stages) do entered_stages[k] = nil end
        for k in pairs(memo_agents) do memo_agents[k] = nil end
        package.loaded["agent.pipeline"] = nil
        os.exit = function(code) error("__PIPELINE_EXIT__:" .. tostring(code)) end
    end)

    after_each(function()
        os.exit = original_os_exit
        package.loaded["ui.tty"] = nil
        package.loaded["agent.pipeline"] = nil
    end)

    it("generates the handoff memo for the stage's resolved agent, not ARCHITECT", function()
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, function() return nil end, "/tmp/test_handoff_agent.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        assert.equals(2, #entered_stages, "Both stages should be entered")
        assert.is_true(#memo_agents >= 1, "A handoff memo should have been generated")
        assert.equals("CODER", memo_agents[1],
            "First memo must be built for the resolved stage agent (got " .. tostring(memo_agents[1]) .. ")")
        assert.equals("REVIEWER", memo_agents[2],
            "Second memo must be built for the resolved stage agent (got " .. tostring(memo_agents[2]) .. ")")
    end)

    it("honours stage.agent when both stage.agent and stage.agents are present", function()
        local cfg = {
            PIPELINE = {
                { stage = "PLAN", agent = "REVIEWER", agents = { "CODER" }, mode = "pipe" },
                { stage = "BUILD", agents = { "CODER" }, mode = "pipe" },
            },
            PIPELINE_SETTINGS = { MAX_TURNS = 50, ABORT_ON_FATAL = true },
            AGENTS = { ARCHITECT = {}, CODER = {}, REVIEWER = {} },
            HANDOFF = { enabled = true, clear_history = false },
        }
        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, cfg, logger, function() return nil end, "/tmp/test_handoff_agent2.json")
        assert.is_truthy(ok, "Pipeline should complete: " .. tostring(err))
        assert.equals("REVIEWER", memo_agents[1],
            "stage.agent must win over stage.agents (got " .. tostring(memo_agents[1]) .. ")")
    end)
end)