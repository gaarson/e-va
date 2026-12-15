describe("Custom commands loader (agent/custom_commands.lua)", function()
    local custom_commands_loader = require("agent.custom_commands")

    -- ==========================================================================
    -- Each spec gets its OWN throwaway project root under /tmp so the loader's
    -- loadfile(<root>/.e-va-conf/custom_commands.lua) sees exactly the file the
    -- spec wrote. Nothing here touches the real command_registry singleton: a
    -- fake recording registry is injected instead.
    -- ==========================================================================
    local tmp_counter = 0
    local active_root = nil

    --- Create an isolated project root and remember it for cleanup.
    -- @return string absolute path of the new root
    local function make_root()
        tmp_counter = tmp_counter + 1
        local root = string.format("/tmp/eva_custom_commands_spec_%d_%d", os.time(), tmp_counter)
        os.execute(string.format("mkdir -p '%s/.e-va-conf'", root))
        active_root = root
        return root
    end

    --- Write a file inside the given root, creating parents as needed.
    -- @param root string project root
    -- @param rel_path string path relative to root
    -- @param content string file body
    local function write_file(root, rel_path, content)
        local full = root .. "/" .. rel_path
        local dir = full:match("^(.*)/[^/]+$")
        if dir then
            os.execute(string.format("mkdir -p '%s'", dir))
        end
        local f = assert(io.open(full, "w"))
        f:write(content)
        f:close()
        return full
    end

    --- Fake registry that records every register() call.
    -- @param refuse table|nil set of names register() should refuse (returns false)
    -- @return table fake registry
    local function make_registry(refuse)
        local reg = { calls = {} }
        function reg.register(name, description, usage, handler)
            table.insert(reg.calls, {
                name = name,
                description = description,
                usage = usage,
                handler = handler,
            })
            if refuse and refuse[name] then
                return false
            end
            return true
        end
        function reg.names()
            local out = {}
            for _, c in ipairs(reg.calls) do table.insert(out, c.name) end
            return out
        end
        function reg.count()
            return #reg.calls
        end
        return reg
    end

    --- Fake logger capturing error/info/warn/debug calls.
    -- @return table fake logger
    local function make_logger()
        local log = { errors = {}, infos = {}, warns = {}, debugs = {} }
        function log.error(msg) table.insert(log.errors, tostring(msg)) end
        function log.info(msg) table.insert(log.infos, tostring(msg)) end
        function log.warn(msg) table.insert(log.warns, tostring(msg)) end
        function log.debug(msg) table.insert(log.debugs, tostring(msg)) end
        function log.joined_errors() return table.concat(log.errors, "\n") end
        function log.joined_infos() return table.concat(log.infos, "\n") end
        return log
    end

    --- Minimal stand-in for the utils module (the loader only forwards it).
    local function make_utils()
        return { marker = "utils_stub" }
    end

    before_each(function()
        active_root = nil
    end)

    after_each(function()
        if active_root then
            os.execute(string.format("rm -rf '%s'", active_root))
            active_root = nil
        end
    end)

    describe("missing file (the normal case)", function()
        it("returns 0 when .e-va-conf/custom_commands.lua does not exist", function()
            local root = make_root()
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(0, count)
            assert.equals(0, registry.count())
        end)

        it("logs nothing at error level", function()
            local root = make_root()
            local registry = make_registry()
            local logger = make_logger()

            custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(0, #logger.errors)
        end)

        it("does not raise", function()
            local root = make_root()
            local registry = make_registry()
            local logger = make_logger()

            assert.has_no.errors(function()
                custom_commands_loader.load_custom_commands(
                    { PROJECT_ROOT = root }, registry, make_utils(), logger)
            end)
        end)
    end)

    describe("shape (a): the chunk returns a FUNCTION", function()
        it("invokes the function and registers what it declares", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return function(registry, utils, config, logger)
    registry.register('/deploy', 'Deploy the build', 'deploy <env>', function(args)
        return 'deploying to ' .. (args ~= '' and args or 'staging')
    end)
    registry.register('/ping', 'Ping', nil, function() return 'pong' end)
end
]])
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(2, count)
            assert.equals(2, registry.count())
            local names = registry.names()
            assert.equals('/deploy', names[1])
            assert.equals('/ping', names[2])
        end)

        it("passes registry, utils, config and logger to the function", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return function(registry, utils, config, logger)
    local seen = {
        registry_is_table = type(registry) == 'table',
        can_register = type(registry.register) == 'function',
        utils_marker = utils and utils.marker,
        project_root = config and config.PROJECT_ROOT,
        logger_has_error = type(logger) == 'table' and type(logger.error) == 'function',
    }
    registry.register('/seen', 'Seen', nil, function() return seen end)
end
]])
            local registry = make_registry()
            local logger = make_logger()
            local config = { PROJECT_ROOT = root }

            custom_commands_loader.load_custom_commands(config, registry, make_utils(), logger)

            assert.equals(1, registry.count())
            local seen = registry.calls[1].handler('', nil, nil)
            assert.is_true(seen.registry_is_table)
            assert.is_true(seen.can_register)
            assert.equals('utils_stub', seen.utils_marker)
            assert.equals(root, seen.project_root)
            assert.is_true(seen.logger_has_error)
        end)

        it("reports the loaded count in an info log line", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return function(registry)
    registry.register('/one', 'One', nil, function() end)
end
]])
            local registry = make_registry()
            local logger = make_logger()

            custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.is_not_nil(logger.joined_infos():find("1 command", 1, true))
        end)

        it("counts a refused registration as not loaded", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return function(registry)
    registry.register('/go', 'Shadow attempt', nil, function() end)
    registry.register('/ok', 'Fine', nil, function() end)
end
]])
            local registry = make_registry({ ['/go'] = true })
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            -- Both attempts reached the registry, but only one succeeded.
            assert.equals(2, registry.count())
            assert.equals(1, count)
        end)
    end)

    describe("shape (b): the chunk returns a TABLE", function()
        it("registers both table and bare-function definitions", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return {
    ['/a'] = { desc = 'A', handler = function() return 'a' end },
    ['/b'] = function() return 'b' end,
}
]])
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(2, count)
            local names = registry.names()
            assert.equals('/a', names[1])
            assert.equals('/b', names[2])
            assert.equals('A', registry.calls[1].description)
            assert.is_function(registry.calls[1].handler)
            assert.is_function(registry.calls[2].handler)
        end)

        it("accepts description/exec aliases and a usage hint", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return {
    ['/alias'] = { description = 'Aliased', usage = 'alias <x>', exec = function() end },
    ['/fnfield'] = { desc = 'Fn field', fn = function() end },
}
]])
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(2, count)
            local names = registry.names()
            assert.equals('/alias', names[1])
            assert.equals('Aliased', registry.calls[1].description)
            assert.equals('alias <x>', registry.calls[1].usage)
            assert.equals('/fnfield', names[2])
            assert.equals('Fn field', registry.calls[2].description)
        end)

        it("synthesizes a description when the entry omits one", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return {
    ['/node'] = { handler = function() end },
}
]])
            local registry = make_registry()
            local logger = make_logger()

            custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(1, registry.count())
            assert.is_not_nil(registry.calls[1].description)
            assert.is_not_nil(registry.calls[1].description:find("/node", 1, true))
        end)
    end)

    describe("partial failure inside a table", function()
        it("logs an error for the bad entry only and keeps the valid ones", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return {
    ['/good1'] = { desc = 'Good one', handler = function() end },
    ['/bad'] = { desc = 'No handler here' },
    ['/good2'] = function() end,
}
]])
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(2, count)
            local names = registry.names()
            assert.equals('/good1', names[1])
            assert.equals('/good2', names[2])
            assert.is_not_nil(logger.joined_errors():find("/bad", 1, true))
        end)

        it("skips an entry whose handler is not callable", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return {
    ['/weird'] = { desc = 'Weird', handler = 'not a function' },
}
]])
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(0, count)
            assert.equals(0, registry.count())
            assert.is_not_nil(logger.joined_errors():find("/weird", 1, true))
        end)
    end)

    describe("raised errors", function()
        it("catches a top-level raise and reports it via logger.error", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
error('boom from custom commands')
]])
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(0, count)
            assert.is_not_nil(logger.joined_errors():find("custom commands", 1, true))
        end)

        it("does not propagate an error raised inside the setup function", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return function()
    error('kaboom inside setup')
end
]])
            local registry = make_registry()
            local logger = make_logger()

            assert.has_no.errors(function()
                custom_commands_loader.load_custom_commands(
                    { PROJECT_ROOT = root }, registry, make_utils(), logger)
            end)
            -- The loader re-raises the inner error, so the OUTER pcall catches it and
            -- reports it exactly once via logger.error('Failed to load custom commands: ...').
            assert.equals(1, #logger.errors)
            assert.is_not_nil(logger.joined_errors():find("custom commands", 1, true))
            assert.is_not_nil(logger.joined_errors():find("kaboom inside setup", 1, true))
        end)
    end)

    describe("syntax errors", function()
        it("handles invalid Lua gracefully without raising", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return function( this is not valid lua ]])
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, registry, make_utils(), logger)

            assert.equals(0, count)
            assert.equals(0, registry.count())
            -- loadfile() returns nil, so the loader stays silent by design.
            assert.equals(0, #logger.errors)
        end)
    end)

    describe("defensive inputs", function()
        it("returns 0 for a nil config", function()
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                nil, registry, make_utils(), logger)

            assert.equals(0, count)
        end)

        it("returns 0 when PROJECT_ROOT is missing", function()
            local registry = make_registry()
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                {}, registry, make_utils(), logger)

            assert.equals(0, count)
        end)

        it("reports an unusable registry instead of raising", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return function(registry) registry.register('/x', 'X', nil, function() end) end
]])
            local logger = make_logger()

            local count = custom_commands_loader.load_custom_commands(
                { PROJECT_ROOT = root }, nil, make_utils(), logger)

            assert.equals(0, count)
            assert.is_not_nil(logger.joined_errors():find("custom commands", 1, true))
        end)

        it("survives a nil logger", function()
            local root = make_root()
            write_file(root, ".e-va-conf/custom_commands.lua", [[
return function(registry) registry.register('/x', 'X', nil, function() end) end
]])
            local registry = make_registry()

            assert.has_no.errors(function()
                local count = custom_commands_loader.load_custom_commands(
                    { PROJECT_ROOT = root }, registry, make_utils(), nil)
                assert.equals(1, count)
            end)
        end)
    end)
end)