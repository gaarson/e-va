describe("Command Parser - custom (user-defined) slash commands", function()
    local command_parser = require("ui.command_parser")
    local command_registry = require("command_registry")

    -- ==========================================================================
    -- These specs drive the REAL command_registry singleton, because that is the
    -- exact object ui/command_parser.lua reaches through its lazy, pcall-guarded
    -- get_registry() accessor. State is wiped in before_each AND after_each so a
    -- leaked '/demo' can never change how a sibling spec classifies its input.
    -- ==========================================================================
    before_each(function()
        command_registry.reset()
    end)

    after_each(function()
        command_registry.reset()
    end)

    describe("baseline is preserved with an EMPTY registry", function()
        it("returns HELP_TEXT byte-for-byte for /help", function()
            local result = command_parser.parse("/help", nil)
            assert.equals("HELP", result.action)
            assert.equals(command_parser.HELP_TEXT, result.message)
        end)

        it("still parses /go as NEXT_STAGE", function()
            assert.equals("NEXT_STAGE", command_parser.parse("/go", nil).action)
        end)

        it("still parses /back as PREV_STAGE", function()
            assert.equals("PREV_STAGE", command_parser.parse("/back", nil).action)
        end)

        it("still parses /exit as ABORT", function()
            assert.equals("ABORT", command_parser.parse("/exit", nil).action)
        end)

        it("still parses /status as STATUS", function()
            assert.equals("STATUS", command_parser.parse("/status", nil).action)
        end)

        it("still treats plain text as MESSAGE", function()
            local result = command_parser.parse("hello", nil)
            assert.equals("MESSAGE", result.action)
            assert.equals("hello", result.message)
        end)

        it("still treats an unknown slash command as MESSAGE", function()
            local result = command_parser.parse("/totally_unknown_cmd", nil)
            assert.equals("MESSAGE", result.action)
            assert.equals("/totally_unknown_cmd", result.message)
        end)

        it("still returns SKIP for empty input", function()
            assert.equals("SKIP", command_parser.parse("", nil).action)
        end)

        it("still returns ABORT for nil input", function()
            assert.equals("ABORT", command_parser.parse(nil, nil).action)
        end)

        it("get_help_text() equals HELP_TEXT when nothing is registered", function()
            assert.equals(command_parser.HELP_TEXT, command_parser.get_help_text())
        end)
    end)

    describe("parse() - dispatching a registered custom command", function()
        before_each(function()
            command_registry.register('/demo', 'Demo command', 'demo <x>', function() return 'ok' end)
        end)

        it("classifies a bare custom command as CUSTOM_COMMAND", function()
            local result = command_parser.parse("/demo", nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/demo", result.name)
            assert.equals("", result.args)
        end)

        it("carries the description in message", function()
            local result = command_parser.parse("/demo", nil)
            assert.equals("Demo command", result.message)
        end)

        it("captures arguments after the command token", function()
            local result = command_parser.parse("/demo foo bar", nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/demo", result.name)
            assert.equals("foo bar", result.args)
        end)

        it("trims surrounding and inner excess whitespace", function()
            local result = command_parser.parse("  /demo   spaced  ", nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/demo", result.name)
            assert.equals("spaced", result.args)
        end)

        it("matches command names case-insensitively and normalizes to lowercase", function()
            local result = command_parser.parse("/DEMO", nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/demo", result.name)
        end)

        it("normalizes mixed-case names with arguments too", function()
            local result = command_parser.parse("/DeMo SomeArg", nil)
            assert.equals("/demo", result.name)
            assert.equals("SomeArg", result.args)
        end)

        it("uses only the FIRST line for the command and its args", function()
            local result = command_parser.parse("/demo arg\nsecond line", nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/demo", result.name)
            assert.equals("arg", result.args)
        end)

        it("does not swallow the remaining lines into args", function()
            local result = command_parser.parse("/demo arg\nsecond line\nthird", nil)
            assert.equals("arg", result.args)
        end)

        it("keeps a multiline free-form message as MESSAGE", function()
            local result = command_parser.parse("first line\nsecond line", nil)
            assert.equals("MESSAGE", result.action)
        end)
    end)

    describe("parse() - builtin precedence", function()
        it("refuses to register a builtin, so /go stays NEXT_STAGE", function()
            local ok = command_registry.register('/go', 'Shadow attempt', nil, function() return 'nope' end)
            assert.is_false(ok)
            local result = command_parser.parse("/go", nil)
            assert.equals("NEXT_STAGE", result.action)
            assert.not_equals("CUSTOM_COMMAND", result.action)
        end)

        it("keeps /back as PREV_STAGE even when a same-named registration is attempted", function()
            command_registry.register('/back', 'Shadow attempt', nil, function() end)
            assert.equals("PREV_STAGE", command_parser.parse("/back", nil).action)
        end)

        it("keeps /exit as ABORT even when a same-named registration is attempted", function()
            command_registry.register('/exit', 'Shadow attempt', nil, function() end)
            assert.equals("ABORT", command_parser.parse("/exit", nil).action)
        end)

        it("keeps /status as STATUS even when a same-named registration is attempted", function()
            command_registry.register('/status', 'Shadow attempt', nil, function() end)
            assert.equals("STATUS", command_parser.parse("/status", nil).action)
        end)

        it("keeps /help as HELP even when a same-named registration is attempted", function()
            command_registry.register('/help', 'Shadow attempt', nil, function() end)
            assert.equals("HELP", command_parser.parse("/help", nil).action)
        end)

        it("keeps /mode resolving through the pipeline config", function()
            local config_with_pipeline = {
                PIPELINE = {
                    { stage = "ARCHITECT", mode = "interactive" },
                    { stage = "CODER", mode = "sequential" },
                }
            }
            command_registry.register('/mode', 'Shadow attempt', nil, function() end)
            local result = command_parser.parse("/mode CODER", config_with_pipeline)
            assert.equals("SWITCH_STAGE", result.action)
            assert.equals(2, result.target_idx)
        end)

        it("reports /mode as ERROR for an unknown stage", function()
            local config_with_pipeline = {
                PIPELINE = { { stage = "ARCHITECT", mode = "interactive" } }
            }
            local result = command_parser.parse("/mode NOPE", config_with_pipeline)
            assert.equals("ERROR", result.action)
        end)
    end)

    describe("get_help_text() - help integration", function()
        it("starts with the builtin HELP_TEXT", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            local help = command_parser.get_help_text()
            assert.is_true(help:sub(1, #command_parser.HELP_TEXT) == command_parser.HELP_TEXT)
        end)

        it("lists the registered command name", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            assert.is_not_nil(string.find(command_parser.get_help_text(), "/demo", 1, true))
        end)

        it("lists the registered command description", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            assert.is_not_nil(string.find(command_parser.get_help_text(), "Demo command", 1, true))
        end)

        it("adds a 'Custom commands:' section", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            assert.is_not_nil(string.find(command_parser.get_help_text(), "Custom commands:", 1, true))
        end)

        it("lists every registered command", function()
            command_registry.register('/alpha', 'Alpha command', nil, function() end)
            command_registry.register('/beta', 'Beta command', nil, function() end)
            local help = command_parser.get_help_text()
            assert.is_not_nil(string.find(help, "/alpha", 1, true))
            assert.is_not_nil(string.find(help, "/beta", 1, true))
        end)

        it("reflects the registry live (empty again after reset)", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            assert.is_not_nil(string.find(command_parser.get_help_text(), "/demo", 1, true))
            command_registry.reset()
            assert.equals(command_parser.HELP_TEXT, command_parser.get_help_text())
        end)

        it("/help message tracks get_help_text()", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            local result = command_parser.parse("/help", nil)
            assert.equals("HELP", result.action)
            assert.equals(command_parser.get_help_text(), result.message)
            assert.is_not_nil(string.find(result.message, "/demo", 1, true))
        end)
    end)

    describe("get_custom_help_section() / get_custom_command_names()", function()
        it("returns nil for the section when nothing is registered", function()
            assert.is_nil(command_parser.get_custom_help_section())
        end)

        it("returns nil for the names when nothing is registered", function()
            assert.is_nil(command_parser.get_custom_command_names())
        end)

        it("returns the section once a command is registered", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            local section = command_parser.get_custom_help_section()
            assert.is_string(section)
            assert.is_not_nil(string.find(section, "/demo", 1, true))
            assert.is_not_nil(string.find(section, "Demo command", 1, true))
        end)

        it("returns comma-separated names once commands are registered", function()
            command_registry.register('/zeta', 'Z', nil, function() end)
            command_registry.register('/alpha', 'A', nil, function() end)
            local names = command_parser.get_custom_command_names()
            assert.is_string(names)
            assert.is_not_nil(string.find(names, "/alpha", 1, true))
            assert.is_not_nil(string.find(names, "/zeta", 1, true))
        end)
    end)

    describe("parse() - execution errors are NOT the parser's concern", function()
        it("still yields CUSTOM_COMMAND when the handler would raise", function()
            command_registry.register('/boom', 'Explodes', nil, function() error("kaboom") end)
            local result = command_parser.parse("/boom", nil)
            assert.equals("CUSTOM_COMMAND", result.action)
            assert.equals("/boom", result.name)
        end)

        it("classification never raises for a broken handler", function()
            command_registry.register('/boom', 'Explodes', nil, function() error("kaboom") end)
            local ok = pcall(function() return command_parser.parse("/boom arg", nil) end)
            assert.is_true(ok)
        end)

        it("the registry itself absorbs the handler error", function()
            command_registry.register('/boom', 'Explodes', nil, function() error("kaboom") end)
            local result = command_registry.execute('/boom', '', nil, nil)
            assert.is_false(result.ok)
            assert.is_not_nil(string.find(result.output, "kaboom", 1, true))
        end)
    end)

    describe("parse() - degraded registry", function()
        local saved_is_registered = command_registry.is_registered

        after_each(function()
            command_registry.is_registered = saved_is_registered
        end)

        it("falls back to MESSAGE when the registry misbehaves", function()
            command_registry.is_registered = function() error("registry exploded") end
            local result = command_parser.parse("/demo", nil)
            assert.equals("MESSAGE", result.action)
            assert.equals("/demo", result.message)
        end)

        it("get_help_text() degrades to HELP_TEXT when the registry misbehaves", function()
            command_registry.list = function() error("registry exploded") end
            assert.equals(command_parser.HELP_TEXT, command_parser.get_help_text())
        end)
    end)
end)