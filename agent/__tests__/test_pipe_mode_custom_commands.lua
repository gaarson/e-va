describe("Pipe Mode - Custom Command Dispatch", function()
    local command_registry = require("command_registry")
    local command_parser = require("ui.command_parser")

    -- ==========================================================================
    -- These specs drive the REAL command_registry singleton, because that is the
    -- exact object ui/command_parser.lua reaches through its lazy, pcall-guarded
    -- get_registry() accessor. State is wiped in before_each AND after_each so a
    -- leaked '/demo' can never change how a sibling spec classifies its input.
    -- ==========================================================================

    local recorded_dispatches
    local recorded_tasks
    local recorded_log
    local mock_ui
    local mock_logger
    local original_io_write

    local function make_ctx()
        return {
            history = {},
            reset = function(_) end,
            add_file = function(_, _, _) end,
            pin_file = function(_, _) end,
            add_message = function(_, _, _, _) end,
        }
    end

    local function make_config()
        return {
            PROJECT_ROOT = "/tmp/e-va-spec-root",
            PIPELINE = {
                { stage = "ARCHITECT", mode = "pipe", agents = { "ARCHITECT" } },
                { stage = "CODER", mode = "pipe", agents = { "CODER" } },
            },
            PIPELINE_SETTINGS = { MAX_TURNS = 50, ABORT_ON_FATAL = true },
            AGENTS = { ARCHITECT = {}, CODER = {} },
            HANDOFF = { enabled = false },
        }
    end

    local function make_utils()
        return {
            explore_directory = function(_, _, _) return nil end,
            read_file_range = function(_) return nil end,
            normalize_path = function(_, p) return p end,
            trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        }
    end

    --- Feeds a scripted sequence of stdin lines, then nil to terminate the loop.
    local function feed_input(lines)
        local idx = 0
        mock_ui.input.read_line = function(_)
            idx = idx + 1
            if idx <= #lines then return lines[idx] end
            return nil
        end
    end

    local function run_pipe(lines)
        feed_input(lines)
        local task_mod = require("agent.task")
        local execute_pipeline_fn = function(_, _, _, _, _)
            -- Signature mirrors agent.pipeline.execute_pipeline; the TASK text lives in
            -- ctx history, so we record the invocation itself for assertions.
            recorded_tasks[#recorded_tasks + 1] = { called = true }
        end
        local run_agent_turn_fn = function() return nil end
        task_mod.run_pipe_mode(make_ctx(), make_config(), make_utils(), mock_logger,
            execute_pipeline_fn, run_agent_turn_fn, "/tmp/test_pipe_custom_state.json")
    end

    --- Captures the task instruction actually handed to setup_and_run_task by spying on
    --- the module's own function. This is the precise surface the bug lived on.
    local function run_pipe_capturing_tasks(lines)
        feed_input(lines)
        local task_mod = require("agent.task")
        local captured = {}
        local original_setup = task_mod.setup_and_run_task
        task_mod.setup_and_run_task = function(task_file, task_instruction, ...)
            captured[#captured + 1] = task_instruction
            return original_setup(task_file, task_instruction, ...)
        end
        local ok, err = pcall(function()
            task_mod.run_pipe_mode(make_ctx(), make_config(), make_utils(), mock_logger,
                function() end, function() return nil end,
                "/tmp/test_pipe_custom_state.json")
        end)
        task_mod.setup_and_run_task = original_setup
        return ok, err, captured
    end

    before_each(function()
        command_registry.reset()

        recorded_dispatches = {}
        recorded_tasks = {}
        recorded_log = {}

        mock_ui = {
            printer = {
                pipe_marker = function(_) end,
                line = function(msg) recorded_log[#recorded_log + 1] = tostring(msg) end,
                banner = function(_, _) end,
                highlight = function(_, _) end,
            },
            input = {
                read_line = function(_) return nil end,
            },
            pipeline_ui = {
                start_hitl_session = function(_) end,
                get_user_input = function(_) return nil end,
                print_help = function() end,
            },
            colors = { blue = "", cyan = "" },
            print_stage_header = function(_, _, _) end,
            print_success = function(_) end,
            print_warning = function(_) end,
            print_error = function(msg) recorded_log[#recorded_log + 1] = tostring(msg) end,
            print_fatal_block = function(_) end,
        }

        mock_logger = {
            info = function(...) recorded_log[#recorded_log + 1] = "info:" .. tostring((...)) end,
            warn = function(...) recorded_log[#recorded_log + 1] = "warn:" .. tostring((...)) end,
            error = function(...) recorded_log[#recorded_log + 1] = "error:" .. tostring((...)) end,
            debug = function(...) recorded_log[#recorded_log + 1] = "debug:" .. tostring((...)) end,
            log_final_dump = function(...) recorded_log[#recorded_log + 1] = "dump" end,
        }

        package.loaded["ui"] = mock_ui
        package.loaded["logger"] = mock_logger
        -- The dispatcher stub records the call and then delegates to the REAL registry so
        -- handler-error absorption is exercised exactly as production does.
        package.loaded["agent.pipeline"] = {
            run_custom_command = function(cmd, ctx, config)
                recorded_dispatches[#recorded_dispatches + 1] = {
                    name = cmd.name,
                    args = cmd.args,
                }
                return command_registry.execute(cmd.name, cmd.args, ctx, config)
            end,
        }
        -- Force a fresh require so agent.task binds OUR stubs, never a sibling spec's.
        package.loaded["agent.task"] = nil
    end)

    after_each(function()
        command_registry.reset()
        package.loaded["agent.task"] = nil
        package.loaded["agent.pipeline"] = nil
        package.loaded["ui"] = nil
        package.loaded["logger"] = nil
    end)

    describe("a REGISTERED command is dispatched, never submitted as a task", function()
        before_each(function()
            command_registry.register('/demo', 'Demo command', 'demo <x>', function() return 'ok' end)
        end)

        it("routes '/demo prod' to the custom command dispatcher", function()
            run_pipe({ '/demo prod', 'exit' })
            assert.equals(1, #recorded_dispatches)
            assert.equals("/demo", recorded_dispatches[1].name)
            assert.equals("prod", recorded_dispatches[1].args)
        end)

        it("passes an empty arg string for a bare command", function()
            run_pipe({ '/demo', 'exit' })
            assert.equals(1, #recorded_dispatches)
            assert.equals("/demo", recorded_dispatches[1].name)
            assert.equals("", recorded_dispatches[1].args)
        end)

        it("REGRESSION GUARD: does NOT submit '/demo prod' as a task", function()
            local ok, err, captured = run_pipe_capturing_tasks({ '/demo prod', 'exit' })
            assert.is_true(ok, "run_pipe_mode should not raise: " .. tostring(err))
            assert.equals(0, #captured,
                "custom command must never reach setup_and_run_task (got " .. #captured .. ")")
            for _, task in ipairs(captured) do
                assert.is_nil(string.find(tostring(task), "/demo", 1, true))
            end
        end)

        it("REGRESSION GUARD: execute_pipeline is never invoked for a custom command", function()
            run_pipe({ '/demo prod', 'exit' })
            assert.equals(0, #recorded_tasks,
                "execute_pipeline must not run for a user-defined slash command")
        end)

        it("keeps looping after the command so further input is still read", function()
            run_pipe({ '/demo one', '/demo two', 'exit' })
            assert.equals(2, #recorded_dispatches)
            assert.equals("one", recorded_dispatches[1].args)
            assert.equals("two", recorded_dispatches[2].args)
        end)
    end)

    describe("an EMPTY registry preserves the old behaviour", function()
        it("treats '/demo prod' as a normal task", function()
            local ok, err, captured = run_pipe_capturing_tasks({ '/demo prod', 'exit' })
            assert.is_true(ok, "run_pipe_mode should not raise: " .. tostring(err))
            assert.equals(1, #captured)
            assert.equals("/demo prod", captured[1])
        end)

        it("never touches the custom command dispatcher", function()
            run_pipe({ '/demo prod', 'exit' })
            assert.equals(0, #recorded_dispatches)
        end)

        it("still submits plain text as a task", function()
            local ok, err, captured = run_pipe_capturing_tasks({ 'fix the bug', 'exit' })
            assert.is_true(ok, "run_pipe_mode should not raise: " .. tostring(err))
            assert.equals(1, #captured)
            assert.equals("fix the bug", captured[1])
        end)
    end)

    describe("builtin commands keep their pipe-mode behaviour", function()
        before_each(function()
            command_registry.register('/demo', 'Demo command', nil, function() return 'ok' end)
        end)

        it("/help prints help and does not invoke the dispatcher", function()
            local written = {}
            original_io_write = io.write
            io.write = function(chunk) written[#written + 1] = tostring(chunk) end
            local ok, err = pcall(run_pipe, { '/help', 'exit' })
            io.write = original_io_write
            assert.is_true(ok, "run_pipe_mode should not raise: " .. tostring(err))
            assert.equals(0, #recorded_dispatches)
            assert.equals(0, #recorded_tasks)
            local blob = table.concat(written)
            assert.is_not_nil(string.find(blob, "/go", 1, true))
            assert.is_not_nil(string.find(blob, "/demo", 1, true))
        end)

        it("/status prints the pipe-mode status line", function()
            run_pipe({ '/status', 'exit' })
            assert.equals(0, #recorded_dispatches)
            local found = false
            for _, msg in ipairs(recorded_log) do
                if string.find(msg, "Pipe mode ready", 1, true) then found = true end
            end
            assert.is_true(found, "/status should print the ready line in pipe mode")
        end)

        it("/exit terminates the loop without dispatching", function()
            run_pipe({ '/exit' })
            assert.equals(0, #recorded_dispatches)
            assert.equals(0, #recorded_tasks)
        end)

        it("/go warns that stage navigation is unavailable in pipe mode", function()
            run_pipe({ '/go', 'exit' })
            assert.equals(0, #recorded_dispatches)
            local found = false
            for _, msg in ipairs(recorded_log) do
                if string.find(msg, "Not available in pipe mode", 1, true) then found = true end
            end
            assert.is_true(found)
        end)
    end)

    describe("a raising handler terminates cleanly", function()
        before_each(function()
            command_registry.register('/boom', 'Explodes', nil, function() error("kaboom") end)
        end)

        it("run_pipe_mode returns without raising", function()
            local ok, err = pcall(run_pipe, { '/boom arg', 'exit' })
            assert.is_true(ok, "a broken handler must never escape run_pipe_mode: " .. tostring(err))
        end)

        it("dispatches the command and keeps the loop alive afterwards", function()
            run_pipe({ '/boom arg', '/demo-after', 'exit' })
            assert.equals(1, #recorded_dispatches)
            assert.equals("/boom", recorded_dispatches[1].name)
            assert.equals("arg", recorded_dispatches[1].args)
        end)

        it("never submits the failing command as a task", function()
            local ok, err, captured = run_pipe_capturing_tasks({ '/boom arg', 'exit' })
            assert.is_true(ok, "run_pipe_mode should not raise: " .. tostring(err))
            assert.equals(0, #captured)
        end)
    end)

    describe("degraded dispatcher", function()
        it("reports unavailability instead of crashing when the dispatcher is missing", function()
            package.loaded["agent.pipeline"] = {}
            package.loaded["agent.task"] = nil
            command_registry.register('/demo', 'Demo command', nil, function() return 'ok' end)
            local ok, err = pcall(run_pipe, { '/demo prod', 'exit' })
            assert.is_true(ok, "missing dispatcher must degrade gracefully: " .. tostring(err))
            local found = false
            for _, msg in ipairs(recorded_log) do
                if string.find(msg, "dispatcher is unavailable", 1, true) then found = true end
            end
            assert.is_true(found, "an explicit notice should be printed")
        end)

        it("reports unavailability when requiring the pipeline module raises", function()
            package.loaded["agent.pipeline"] = setmetatable({}, {
                __index = function() error("pipeline exploded") end,
            })
            package.loaded["agent.task"] = nil
            command_registry.register('/demo', 'Demo command', nil, function() return 'ok' end)
            local ok, err = pcall(run_pipe, { '/demo prod', 'exit' })
            assert.is_true(ok, "a raising require must not escape: " .. tostring(err))
        end)
    end)
end)