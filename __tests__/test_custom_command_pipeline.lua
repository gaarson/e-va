describe("Pipeline - custom (user-defined) slash command dispatch", function()
    -- ==========================================================================
    -- agent/pipeline.lua captures `ui` and `status_server` at require time, so the
    -- stubs MUST be installed in package.loaded BEFORE the module is required.
    -- Everything is restored in after_each so sibling specs keep the real modules.
    -- ==========================================================================
    local saved_ui = package.loaded['ui']
    local saved_status_server = package.loaded['status_server']
    local saved_pipeline = package.loaded['agent.pipeline']
    local saved_os_exit = os.exit

    local command_registry = require('command_registry')
    local pipeline
    local ui_stub

    --- Build a recording stand-in for the ui module.
    -- @return table ui stub with a .recorded table collecting every printed message
    local function make_ui_stub()
        local recorded = {
            lines = {},
            errors = {},
            successes = {},
            warnings = {},
            banners = {},
            highlights = {},
            stage_headers = {},
            fatal_blocks = {},
            hitl_sessions = {},
            help_calls = 0,
        }
        local ui = {
            recorded = recorded,
            colors = setmetatable({}, { __index = function() return '' end }),
            printer = {
                line = function(msg) table.insert(recorded.lines, tostring(msg)) end,
                banner = function(title) table.insert(recorded.banners, tostring(title)) end,
                highlight = function(msg) table.insert(recorded.highlights, tostring(msg)) end,
                auto_loop_message = function() end,
                pipe_marker = function() end,
                retry_message = function() end,
            },
            pipeline_ui = {
                start_hitl_session = function(agent) table.insert(recorded.hitl_sessions, tostring(agent)) end,
                get_user_input = function() return nil end,
                print_help = function() recorded.help_calls = recorded.help_calls + 1 end,
            },
            print_error = function(msg) table.insert(recorded.errors, tostring(msg)) end,
            print_success = function(msg) table.insert(recorded.successes, tostring(msg)) end,
            print_warning = function(msg) table.insert(recorded.warnings, tostring(msg)) end,
            print_fatal_block = function(t) table.insert(recorded.fatal_blocks, t) end,
            print_stage_header = function(a, b, c)
                table.insert(recorded.stage_headers, tostring(a) .. '/' .. tostring(b) .. ':' .. tostring(c))
            end,
            print_turn_header = function() end,
            print_ai_prompt = function() end,
        }
        return ui
    end

    before_each(function()
        command_registry.reset()
        ui_stub = make_ui_stub()
        package.loaded['ui'] = ui_stub
        package.loaded['status_server'] = {
            poll = function() end,
            update_status = function() end,
            add_log = function() end,
            start = function() end,
            stop = function() end,
        }
        package.loaded['agent.pipeline'] = nil
        pipeline = require('agent.pipeline')
    end)

    after_each(function()
        command_registry.reset()
        package.loaded['ui'] = saved_ui
        package.loaded['status_server'] = saved_status_server
        package.loaded['agent.pipeline'] = saved_pipeline
        os.exit = saved_os_exit
    end)

    describe("classify_input() - routing a custom command", function()
        it("classifies a registered command as CUSTOM_COMMAND with its args", function()
            command_registry.register('/demo', 'Demo command', 'demo <x>', function() return 'ok' end)
            local result = pipeline.classify_input('/demo arg', nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/demo", result.name)
            assert.equals("arg", result.args)
        end)

        it("classifies a bare registered command with empty args", function()
            command_registry.register('/demo', 'Demo command', nil, function() return 'ok' end)
            local result = pipeline.classify_input('/demo', nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("", result.args)
        end)

        it("normalizes the command token to lowercase", function()
            command_registry.register('/demo', 'Demo command', nil, function() return 'ok' end)
            local result = pipeline.classify_input('/DEMO x', nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/demo", result.name)
        end)

        it("keeps builtins ahead of custom commands", function()
            command_registry.register('/go', 'Should be refused', nil, function() return 'ok' end)
            assert.equals("NEXT_STAGE", pipeline.classify_input('/go', nil).action)
        end)
    end)

    describe("classify_input() - regression guards", function()
        it("falls back to MESSAGE when the registry is empty", function()
            local result = pipeline.classify_input('/demo arg', nil)
            assert.equals("MESSAGE", result.action)
            assert.equals("/demo arg", result.message)
        end)

        it("still returns ABORT_DIRECT for /exit", function()
            assert.equals("ABORT_DIRECT", pipeline.classify_input('/exit', nil).action)
        end)

        it("still returns ABORT_DIRECT for empty input", function()
            assert.equals("ABORT_DIRECT", pipeline.classify_input('', nil).action)
        end)

        it("does NOT raise when a registered handler would blow up", function()
            command_registry.register('/boom', 'Explodes', nil, function() error("kaboom") end)
            local ok, result = pcall(pipeline.classify_input, '/boom', nil)
            assert.is_true(ok)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/boom", result.name)
        end)
    end)

    describe("run_custom_command() - output rendering", function()
        it("prints a string handler result through ui.printer.line", function()
            command_registry.register('/demo', 'Demo', nil, function() return "hello from demo" end)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/demo", args = "" }, nil, nil)
            assert.equals(1, #ui_stub.recorded.lines)
            assert.equals("hello from demo", ui_stub.recorded.lines[1])
            assert.equals(0, #ui_stub.recorded.errors)
        end)

        it("passes the argument string through to the handler", function()
            local seen_args = "<unset>"
            command_registry.register('/demo', 'Demo', nil, function(args) seen_args = args return "" end)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/demo", args = "prod east" }, nil, nil)
            assert.equals("prod east", seen_args)
        end)

        it("passes ctx and config through to the handler", function()
            local seen_ctx, seen_config = nil, nil
            local fake_ctx = { marker = "ctx" }
            local fake_config = { marker = "cfg" }
            command_registry.register('/demo', 'Demo', nil, function(args, ctx, config)
                seen_ctx, seen_config = ctx, config
                return ""
            end)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/demo", args = "" }, fake_ctx, fake_config)
            assert.equals(fake_ctx, seen_ctx)
            assert.equals(fake_config, seen_config)
        end)

        it("prints nothing when the handler returns no output", function()
            command_registry.register('/quiet', 'Quiet', nil, function() return nil end)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/quiet", args = "" }, nil, nil)
            assert.equals(0, #ui_stub.recorded.lines)
            assert.equals(0, #ui_stub.recorded.errors)
        end)

        it("renders a table result's output field", function()
            command_registry.register('/tbl', 'Table', nil, function() return { output = "from table" } end)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/tbl", args = "" }, nil, nil)
            assert.equals("from table", ui_stub.recorded.lines[1])
        end)
    end)

    describe("run_custom_command() - failure isolation", function()
        it("reports a raising handler via ui.print_error without propagating", function()
            command_registry.register('/boom', 'Explodes', nil, function() error("kaboom") end)
            local ok = pcall(pipeline.run_custom_command,
                { action = "CUSTOM_COMMAND", name = "/boom", args = "" }, nil, nil)
            assert.is_true(ok)
            assert.equals(1, #ui_stub.recorded.errors)
            assert.is_not_nil(ui_stub.recorded.errors[1]:find("kaboom", 1, true))
        end)

        it("reports an unknown command as an error", function()
            local ok = pcall(pipeline.run_custom_command,
                { action = "CUSTOM_COMMAND", name = "/nope", args = "" }, nil, nil)
            assert.is_true(ok)
            assert.equals(1, #ui_stub.recorded.errors)
        end)

        it("routes a FAILURE signal to ui.print_error", function()
            command_registry.register('/fail', 'Fails', nil, function()
                return { output = "signal failure", signal = "FAILURE" }
            end)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/fail", args = "" }, nil, nil)
            assert.equals(0, #ui_stub.recorded.lines)
            assert.equals(1, #ui_stub.recorded.errors)
            assert.equals("signal failure", ui_stub.recorded.errors[1])
        end)

        it("routes an ERROR signal to ui.print_error", function()
            command_registry.register('/err', 'Errors', nil, function()
                return { output = "signal error", signal = "ERROR" }
            end)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/err", args = "" }, nil, nil)
            assert.equals(1, #ui_stub.recorded.errors)
        end)

        it("NEVER calls os.exit from the dispatch path", function()
            -- The guarantee belongs to the DISPATCH code, not to arbitrary user code: a
            -- handler that calls os.exit() itself is the user's own action and cannot be
            -- intercepted. What we assert is that every dispatch outcome (success, handler
            -- error, failure signal, malformed cmd) leaves os.exit completely untouched.
            local exit_calls = {}
            os.exit = function(code) table.insert(exit_calls, code) end
            command_registry.register('/fine', 'Fine', nil, function() return 'done' end)
            command_registry.register('/raise', 'Raises', nil, function() error("boom") end)
            command_registry.register('/failsig', 'Fails', nil, function()
                return { output = "nope", signal = "FAILURE" }
            end)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/fine", args = "" }, nil, nil)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/raise", args = "" }, nil, nil)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND", name = "/failsig", args = "" }, nil, nil)
            pipeline.run_custom_command({ action = "CUSTOM_COMMAND" }, nil, nil)
            assert.equals(0, #exit_calls)
        end)

        it("survives a malformed cmd table", function()
            local ok = pcall(pipeline.run_custom_command, { action = "CUSTOM_COMMAND" }, nil, nil)
            assert.is_true(ok)
        end)

        it("survives a nil cmd table", function()
            local ok = pcall(pipeline.run_custom_command, nil, nil, nil)
            assert.is_true(ok)
        end)
    end)

    describe("module surface", function()
        it("exposes the dispatch helper", function()
            assert.is_function(pipeline.run_custom_command)
            assert.is_function(pipeline.classify_input)
        end)
    end)
end)