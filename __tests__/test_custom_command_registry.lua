describe("Command Registry (user-defined slash commands)", function()
    -- ==========================================================================
    -- command_registry.lua captures `logger` as an UPVALUE at require time, so
    -- assigning package.loaded['logger'] after the module is already cached would
    -- leave the registry bound to the REAL logger. Every test therefore installs
    -- the fake logger FIRST and then forces a FRESH require of the registry
    -- (package.loaded['command_registry'] = nil). Both entries are restored in
    -- after_each so no state leaks into other specs sharing this process.
    -- ==========================================================================
    local saved_logger_module = package.loaded['logger']
    local saved_registry_module = package.loaded['command_registry']

    local fake_logger
    local command_registry

    --- Install a recording logger and re-require the registry against it.
    local function install_fake_logger_and_reload()
        fake_logger = {
            errors = {},
            warns = {},
            infos = {},
            debugs = {},
        }
        function fake_logger.error(msg) table.insert(fake_logger.errors, tostring(msg)) end
        function fake_logger.warn(msg) table.insert(fake_logger.warns, tostring(msg)) end
        function fake_logger.info(msg) table.insert(fake_logger.infos, tostring(msg)) end
        function fake_logger.debug(msg) table.insert(fake_logger.debugs, tostring(msg)) end

        package.loaded['logger'] = fake_logger
        package.loaded['command_registry'] = nil
        command_registry = require('command_registry')
    end

    local function joined_errors()
        return table.concat(fake_logger.errors, "\n")
    end

    before_each(function()
        install_fake_logger_and_reload()
        command_registry.reset()
    end)

    after_each(function()
        -- Restore the real modules so sibling specs are unaffected.
        package.loaded['logger'] = saved_logger_module
        package.loaded['command_registry'] = saved_registry_module
    end)

    describe("module surface", function()
        it("exposes the documented API", function()
            assert.is_table(command_registry.commands)
            assert.is_function(command_registry.register)
            assert.is_function(command_registry.get)
            assert.is_function(command_registry.list)
            assert.is_function(command_registry.execute)
            assert.is_function(command_registry.is_registered)
            assert.is_function(command_registry.reset)
            assert.is_table(command_registry.BUILTIN_NAMES)
        end)

        it("starts empty", function()
            assert.equals(0, #command_registry.list())
        end)
    end)

    describe("register() - happy path", function()
        it("registers a valid command", function()
            local ok = command_registry.register('/demo', 'Demo command', 'demo <x>', function() return 'hi' end)
            assert.is_true(ok)
            assert.is_true(command_registry.is_registered('/demo'))
        end)

        it("stores description and usage retrievable via get()", function()
            command_registry.register('/demo', 'Demo command', 'demo <x>', function() end)
            local entry = command_registry.get('/demo')
            assert.is_table(entry)
            assert.equals('/demo', entry.name)
            assert.equals('Demo command', entry.desc)
            assert.equals('demo <x>', entry.usage)
            assert.is_function(entry.exec)
        end)

        it("accepts names with digits, underscore and dash", function()
            assert.is_true(command_registry.register('/go2', 'd', nil, function() end))
            assert.is_true(command_registry.register('/my_cmd', 'd', nil, function() end))
            assert.is_true(command_registry.register('/my-cmd', 'd', nil, function() end))
        end)

        it("tolerates a nil usage hint", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            assert.is_nil(command_registry.get('/demo').usage)
        end)

        it("logs nothing on a clean registration", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            assert.equals(0, #fake_logger.errors)
            assert.equals(0, #fake_logger.warns)
        end)
    end)

    describe("list() - ordering and shape", function()
        it("returns entries sorted alphabetically by name", function()
            command_registry.register('/zeta', 'Z', nil, function() end)
            command_registry.register('/alpha', 'A', nil, function() end)
            command_registry.register('/mid', 'M', nil, function() end)
            local list = command_registry.list()
            assert.equals(3, #list)
            assert.equals('/alpha', list[1].name)
            assert.equals('/mid', list[2].name)
            assert.equals('/zeta', list[3].name)
        end)

        it("exposes name, description and usage fields", function()
            command_registry.register('/demo', 'Demo command', 'demo <x>', function() end)
            local list = command_registry.list()
            assert.equals(1, #list)
            assert.equals('/demo', list[1].name)
            assert.equals('Demo command', list[1].description)
            assert.equals('demo <x>', list[1].usage)
        end)

        it("does not leak the handler into the public descriptor", function()
            command_registry.register('/demo', 'Demo command', nil, function() end)
            assert.is_nil(command_registry.list()[1].exec)
        end)
    end)

    describe("register() - rejection cases", function()
        it("refuses a name without a leading slash", function()
            assert.is_false(command_registry.register('demo', 'd', nil, function() end))
            assert.is_false(command_registry.is_registered('demo'))
            assert.equals(0, #command_registry.list())
        end)

        it("refuses a name containing a space", function()
            assert.is_false(command_registry.register('/my cmd', 'd', nil, function() end))
            assert.equals(0, #command_registry.list())
        end)

        it("refuses a nested slash", function()
            assert.is_false(command_registry.register('/a/b', 'd', nil, function() end))
            assert.equals(0, #command_registry.list())
        end)

        it("refuses illegal characters", function()
            assert.is_false(command_registry.register('/do!', 'd', nil, function() end))
            assert.equals(0, #command_registry.list())
        end)

        it("refuses an empty string name", function()
            assert.is_false(command_registry.register('', 'd', nil, function() end))
            assert.equals(0, #command_registry.list())
        end)

        it("refuses a nil name", function()
            assert.is_false(command_registry.register(nil, 'd', nil, function() end))
            assert.equals(0, #command_registry.list())
        end)

        it("refuses a non-function handler", function()
            assert.is_false(command_registry.register('/demo', 'd', nil, 'not a function'))
            assert.is_false(command_registry.is_registered('/demo'))
        end)

        it("refuses a nil handler", function()
            assert.is_false(command_registry.register('/demo', 'd', nil, nil))
            assert.is_false(command_registry.is_registered('/demo'))
        end)

        it("refuses a non-string description", function()
            assert.is_false(command_registry.register('/demo', 42, nil, function() end))
            assert.is_false(command_registry.is_registered('/demo'))
        end)

        it("refuses a nil description", function()
            assert.is_false(command_registry.register('/demo', nil, nil, function() end))
            assert.is_false(command_registry.is_registered('/demo'))
        end)

        it("logs an error for every refusal", function()
            command_registry.register('demo', 'd', nil, function() end)
            command_registry.register('/my cmd', 'd', nil, function() end)
            command_registry.register('/demo', 'd', nil, 'nope')
            assert.is_true(#fake_logger.errors >= 3)
            assert.matches("COMMAND REGISTRY", joined_errors())
        end)

        it("leaves previously registered commands untouched after a refusal", function()
            command_registry.register('/good', 'Good', nil, function() end)
            assert.is_false(command_registry.register('/bad name', 'Bad', nil, function() end))
            assert.is_true(command_registry.is_registered('/good'))
            assert.equals(1, #command_registry.list())
        end)
    end)

    describe("register() - builtin shadowing is impossible", function()
        local builtins = { '/go', '/back', '/exit', '/quit', '/status', '/help', '/messages', '/discard', '/mode' }

        it("declares every builtin as reserved", function()
            for _, name in ipairs(builtins) do
                assert.is_true(command_registry.BUILTIN_NAMES[name], "missing builtin reservation: " .. name)
            end
        end)

        it("refuses to register any builtin name", function()
            for _, name in ipairs(builtins) do
                assert.is_false(command_registry.register(name, 'shadow', nil, function() return 'pwned' end),
                    "should have refused " .. name)
            end
        end)

        it("keeps builtins out of list()", function()
            for _, name in ipairs(builtins) do
                command_registry.register(name, 'shadow', nil, function() end)
            end
            local list = command_registry.list()
            assert.equals(0, #list)
            for _, entry in ipairs(list) do
                assert.is_nil(command_registry.BUILTIN_NAMES[entry.name])
            end
        end)

        it("logs the builtin refusal", function()
            command_registry.register('/go', 'shadow', nil, function() end)
            assert.matches("refused builtin command", joined_errors())
        end)
    end)

    describe("register() - duplicates", function()
        it("overwrites the handler of an existing custom command", function()
            command_registry.register('/demo', 'First', nil, function() return 'first' end)
            command_registry.register('/demo', 'Second', nil, function() return 'second' end)
            local result = command_registry.execute('/demo', '', nil, nil)
            assert.equals('second', result.output)
        end)

        it("does not create a second entry", function()
            command_registry.register('/demo', 'First', nil, function() end)
            command_registry.register('/demo', 'Second', nil, function() end)
            assert.equals(1, #command_registry.list())
        end)

        it("warns about the overwrite", function()
            command_registry.register('/demo', 'First', nil, function() end)
            command_registry.register('/demo', 'Second', nil, function() end)
            assert.matches("duplicate command", table.concat(fake_logger.warns, "\n"))
        end)

        it("updates the description too", function()
            command_registry.register('/demo', 'First', nil, function() end)
            command_registry.register('/demo', 'Second', nil, function() end)
            assert.equals('Second', command_registry.get('/demo').desc)
        end)
    end)

    describe("execute() - result normalization", function()
        it("reports an unknown command as a failure", function()
            local result = command_registry.execute('/nope', '', nil, nil)
            assert.is_false(result.ok)
            assert.equals('Unknown command', result.output)
        end)

        it("reports a nil name as a failure", function()
            local result = command_registry.execute(nil, '', nil, nil)
            assert.is_false(result.ok)
        end)

        it("passes args, ctx and config through to the handler", function()
            local seen = {}
            command_registry.register('/demo', 'd', nil, function(args, ctx, config)
                seen.args, seen.ctx, seen.config = args, ctx, config
                return 'ok'
            end)
            local fake_ctx = { marker = 'ctx' }
            local fake_config = { marker = 'cfg' }
            command_registry.execute('/demo', 'some args', fake_ctx, fake_config)
            assert.equals('some args', seen.args)
            assert.equals(fake_ctx, seen.ctx)
            assert.equals(fake_config, seen.config)
        end)

        it("normalizes a nil argument to an empty string", function()
            local seen_args = 'unset'
            command_registry.register('/demo', 'd', nil, function(args)
                seen_args = args
                return 'ok'
            end)
            command_registry.execute('/demo', nil, nil, nil)
            assert.equals('', seen_args)
        end)

        it("returns a string result verbatim", function()
            command_registry.register('/demo', 'd', nil, function() return 'hello output' end)
            local result = command_registry.execute('/demo', '', nil, nil)
            assert.is_true(result.ok)
            assert.equals('hello output', result.output)
        end)

        it("returns an empty output for a nil return value", function()
            command_registry.register('/demo', 'd', nil, function() return nil end)
            local result = command_registry.execute('/demo', '', nil, nil)
            assert.is_true(result.ok)
            assert.equals('', result.output)
        end)

        it("prefers t.output for a table return and propagates the signal", function()
            command_registry.register('/demo', 'd', nil, function()
                return { output = 'x', signal = 'FOO' }
            end)
            local result = command_registry.execute('/demo', '', nil, nil)
            assert.is_true(result.ok)
            assert.equals('x', result.output)
            assert.equals('FOO', result.signal)
        end)

        it("coerces a non-string table output with tostring", function()
            command_registry.register('/demo', 'd', nil, function()
                return { output = 123 }
            end)
            local result = command_registry.execute('/demo', '', nil, nil)
            assert.equals('123', result.output)
        end)

        it("defaults a table output to an empty string", function()
            command_registry.register('/demo', 'd', nil, function()
                return { signal = 'BAR' }
            end)
            local result = command_registry.execute('/demo', '', nil, nil)
            assert.equals('', result.output)
            assert.equals('BAR', result.signal)
        end)

        it("stringifies a numeric return value", function()
            command_registry.register('/demo', 'd', nil, function() return 7 end)
            local result = command_registry.execute('/demo', '', nil, nil)
            assert.is_true(result.ok)
            assert.equals('7', result.output)
        end)
    end)

    describe("execute() - error isolation", function()
        it("catches a raising handler and does not propagate", function()
            command_registry.register('/boom', 'd', nil, function()
                error("kaboom")
            end)
            local ok, result = pcall(command_registry.execute, '/boom', '', nil, nil)
            assert.is_true(ok, "execute() must never raise")
            assert.is_false(result.ok)
            assert.matches("kaboom", result.output)
        end)

        it("names the failing command in the error output", function()
            command_registry.register('/boom', 'd', nil, function()
                error("kaboom")
            end)
            local result = command_registry.execute('/boom', '', nil, nil)
            assert.matches("/boom", result.output)
            assert.matches("%[ERROR%]", result.output)
        end)

        it("logs the failure", function()
            command_registry.register('/boom', 'd', nil, function()
                error("kaboom")
            end)
            command_registry.execute('/boom', '', nil, nil)
            assert.matches("kaboom", joined_errors())
        end)

        it("lets subsequent commands still run after a failure", function()
            command_registry.register('/boom', 'd', nil, function() error("kaboom") end)
            command_registry.register('/fine', 'd', nil, function() return 'still alive' end)
            command_registry.execute('/boom', '', nil, nil)
            local result = command_registry.execute('/fine', '', nil, nil)
            assert.is_true(result.ok)
            assert.equals('still alive', result.output)
        end)
    end)

    describe("reset()", function()
        it("empties the registry", function()
            command_registry.register('/demo', 'd', nil, function() end)
            assert.equals(1, #command_registry.list())
            command_registry.reset()
            assert.equals(0, #command_registry.list())
            assert.is_false(command_registry.is_registered('/demo'))
        end)

        it("makes execute() report an unknown command afterwards", function()
            command_registry.register('/demo', 'd', nil, function() return 'x' end)
            command_registry.reset()
            local result = command_registry.execute('/demo', '', nil, nil)
            assert.is_false(result.ok)
        end)

        it("keeps the builtin reservations intact", function()
            command_registry.reset()
            assert.is_true(command_registry.BUILTIN_NAMES['/go'])
        end)
    end)

    describe("get() / is_registered() - defensive inputs", function()
        it("returns nil for a nil name", function()
            assert.is_nil(command_registry.get(nil))
        end)

        it("returns nil for a non-string name", function()
            assert.is_nil(command_registry.get(42))
        end)

        it("returns false for a nil name", function()
            assert.is_false(command_registry.is_registered(nil))
        end)

        it("returns false for an unregistered name", function()
            assert.is_false(command_registry.is_registered('/ghost'))
        end)
    end)
end)