local M = {}

--- Loads user-defined SLASH COMMANDS from .e-va-conf/custom_commands.lua
--- Structural analogue of agent/custom_tools.lua (same pcall discipline, same logging style),
--- but feeding command_registry.lua instead of tool_registry.lua.
---
--- The file is OPTIONAL: when it is absent nothing is logged and 0 is returned.
---
--- Supported shapes of the returned value:
---   (a) a FUNCTION -> called as fn(registry, utils, config, logger); it registers
---       commands itself via registry.register(name, description, usage, handler)
---   (b) a TABLE    -> declarative map of name -> definition, where a definition is
---       either a bare handler function or a table with
---       { desc|description = string, usage = string, handler|exec|fn = function }
---
--- @param config table: Configuration table containing PROJECT_ROOT
--- @param registry table: Command registry to register commands against
--- @param utils table: Utils module
--- @param logger table: Logger module
--- @return number: count of successfully registered commands (0 when the file is absent)
function M.load_custom_commands(config, registry, utils, logger)
    if type(config) ~= "table" or type(config.PROJECT_ROOT) ~= "string" then
        return 0
    end
    if type(registry) ~= "table" or type(registry.register) ~= "function" then
        if type(logger) == "table" and type(logger.error) == "function" then
            logger.error("Failed to load custom commands: command registry is unavailable")
        end
        return 0
    end

    local custom_commands_path = config.PROJECT_ROOT .. "/.e-va-conf/custom_commands.lua"
    local loaded_count = 0

    -- The file is optional: a missing chunk is the NORMAL case and must stay silent.
    local custom_commands_func = loadfile(custom_commands_path)
    if not custom_commands_func then
        return 0
    end

    --- Count one registration attempt. A registry that returns nothing is treated as success
    -- (fake registries in specs do not necessarily return a boolean).
    local function count_register(ok)
        if ok == false then return 0 end
        return 1
    end

    local ok, err = pcall(function()
        local setup_commands = custom_commands_func()

        if type(setup_commands) == "function" then
            -- Shape (a): imperative setup function.
            -- It is handed a COUNTING PROXY so the number of registrations it performs is
            -- observable: the raw registry gives no feedback, and a plain function has no
            -- field we could read a count from.
            local proxy = setmetatable({}, {
                __index = function(_, k) return registry[k] end,
            })
            function proxy.register(name, description, usage, handler)
                local reg_ok = registry.register(name, description, usage, handler)
                loaded_count = loaded_count + count_register(reg_ok)
                return reg_ok
            end
            local inner_ok, inner_err = pcall(setup_commands, proxy, utils, config, logger)
            if not inner_ok then
                error(inner_err)
            end
            return
        end

        if type(setup_commands) ~= "table" then
            return
        end

        -- Shape (b): declarative map. Sorted so registration order is deterministic.
        local names = {}
        for name in pairs(setup_commands) do
            table.insert(names, name)
        end
        table.sort(names, function(a, b) return tostring(a) < tostring(b) end)

        for _, name in ipairs(names) do
            local def = setup_commands[name]
            local handler = nil
            local description = nil
            local usage = nil

            if type(def) == "function" then
                handler = def
            elseif type(def) == "table" then
                handler = def.handler or def.exec or def.fn
                description = def.desc or def.description
                usage = def.usage
            end

            if type(handler) ~= "function" then
                -- One bad entry must never abort the whole loop.
                if type(logger) == "table" and type(logger.error) == "function" then
                    logger.error(string.format(
                        "[CUSTOM COMMANDS] skipped '%s': handler must be a function", tostring(name)))
                end
            else
                if description == nil then
                    description = "Custom command " .. tostring(name)
                end
                local reg_ok = registry.register(name, description, usage, handler)
                loaded_count = loaded_count + count_register(reg_ok)
            end
        end
    end)

    if not ok then
        if type(logger) == "table" and type(logger.error) == "function" then
            logger.error("Failed to load custom commands: " .. tostring(err))
        end
        return 0
    end

    if type(logger) == "table" and type(logger.info) == "function" then
        logger.info(string.format("[CUSTOM COMMANDS] loaded %d command(s) from .e-va-conf/custom_commands.lua", loaded_count))
    end

    return loaded_count
end

return M