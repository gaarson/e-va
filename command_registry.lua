--[[
============================================================================
[COMMAND REGISTRY] User-defined SLASH COMMANDS registry.

This is the deliberate, much simpler analogue of tool_registry.lua:
  * tool_registry.lua  -> machine-facing tools the LLM invokes
                          (||| COMMAND ||| tool:args ||| END_COMMAND |||)
  * command_registry.lua -> human-facing /slash commands typed at the
                          interactive prompt (e.g. /go, /deploy prod)

User commands are supplied by the optional file
    <PROJECT_ROOT>/.e-va-conf/custom_commands.lua
and are loaded at startup by agent/custom_commands.lua (loaded via
agent/init.lua, step 4.5), exactly parallel to how
.e-va-conf/custom_tools.lua feeds tool_registry.

Hard guarantees enforced here:
  1. Builtin commands can NEVER be shadowed (see M.BUILTIN_NAMES).
  2. A user handler can never crash the pipeline: every invocation goes
     through pcall and errors are converted into { ok = false, output = ... }.
  3. Registration is validated; anything malformed is rejected with a
     logger.error() and returns false WITHOUT touching the registry.

Entry shape:
    { name = '/deploy', desc = 'Deploy the build', usage = 'deploy <env>',
      exec = function(args, ctx, config) ... end }

Handler contract:
    handler(args, ctx, config) -> string | nil | table
      string : printed verbatim as the command output
      nil    : empty output
      table  : { output = <anything>, signal = <optional> }
               (non-string output is coerced with tostring; signal is
                propagated so callers can react to FAILURE/ERROR)
============================================================================
]]

local logger = require("logger")

local M = {
    commands = {},
}

--- Reserved builtin slash commands. A user file may NOT register any of
--- these: the engine owns their semantics and several specs depend on it.
M.BUILTIN_NAMES = {
    ['/go'] = true,
    ['/back'] = true,
    ['/exit'] = true,
    ['/quit'] = true,
    ['/status'] = true,
    ['/help'] = true,
    ['/messages'] = true,
    ['/discard'] = true,
    ['/mode'] = true,
}

--- Legal command name: leading '/', then letters/digits/_/- only.
--- No spaces, no nested slashes, no punctuation.
local NAME_PATTERN = '^/[A-Za-z0-9_%-]+$'

--- Register a user-defined slash command.
-- @param name string command token including the leading slash, e.g. '/deploy'
-- @param description string one-line human description (shown in /help)
-- @param usage string|nil usage hint, e.g. 'deploy <env>'
-- @param handler function invoked as handler(args, ctx, config)
-- @return boolean true when the command was (re)registered, false otherwise
function M.register(name, description, usage, handler)
    if type(name) ~= "string" or name == "" then
        logger.error("[COMMAND REGISTRY] refused registration: command name must be a non-empty string")
        return false
    end
    if not name:match(NAME_PATTERN) then
        logger.error(string.format(
            "[COMMAND REGISTRY] refused invalid command name '%s': must start with '/' and contain only letters, digits, '_' or '-'",
            tostring(name)))
        return false
    end
    if type(description) ~= "string" then
        logger.error(string.format(
            "[COMMAND REGISTRY] refused command '%s': description must be a string", tostring(name)))
        return false
    end
    if type(handler) ~= "function" then
        logger.error(string.format(
            "[COMMAND REGISTRY] refused command '%s': handler must be a function", tostring(name)))
        return false
    end
    if M.BUILTIN_NAMES[name] then
        logger.error(string.format("[COMMAND REGISTRY] refused builtin command %s", tostring(name)))
        return false
    end
    if M.commands[name] then
        logger.warn(string.format("[COMMAND REGISTRY] duplicate command %s overwritten", tostring(name)))
    end
    M.commands[name] = {
        name = name,
        desc = description,
        usage = usage,
        exec = handler,
    }
    return true
end

--- Look up a registered command entry (internal shape).
-- @param name string command token, e.g. '/deploy'
-- @return table|nil
function M.get(name)
    if type(name) ~= "string" then return nil end
    return M.commands[name]
end

--- Is this exact command token registered?
-- @param name string
-- @return boolean
function M.is_registered(name)
    if type(name) ~= "string" then return false end
    return M.commands[name] ~= nil
end

--- Sorted array of public command descriptors, for /help rendering.
-- @return table array of { name = string, description = string, usage = string|nil }
function M.list()
    local out = {}
    for _, cmd in pairs(M.commands) do
        table.insert(out, {
            name = cmd.name,
            description = cmd.desc,
            usage = cmd.usage,
        })
    end
    table.sort(out, function(a, b) return tostring(a.name) < tostring(b.name) end)
    return out
end

--- Normalize whatever a handler returned into { ok, output, signal }.
local function normalize_result(res)
    if res == nil then
        return { ok = true, output = "" }
    end
    if type(res) == "string" then
        return { ok = true, output = res }
    end
    if type(res) == "table" then
        local output = res.output
        if output == nil then
            output = ""
        elseif type(output) ~= "string" then
            output = tostring(output)
        end
        return { ok = true, output = output, signal = res.signal }
    end
    return { ok = true, output = tostring(res) }
end

--- Execute a registered command. NEVER raises.
-- @param name string command token, e.g. '/deploy'
-- @param args string raw argument string (may be '')
-- @param ctx table|nil ContextFlow instance
-- @param config table|nil effective config
-- @return table { ok = boolean, output = string, signal = string|nil }
function M.execute(name, args, ctx, config)
    if type(name) ~= "string" then
        return { ok = false, output = "Unknown command" }
    end
    local cmd = M.commands[name]
    if not cmd then
        return { ok = false, output = "Unknown command" }
    end
    local ok, res = pcall(cmd.exec, args or "", ctx, config)
    if not ok then
        logger.error(string.format("[COMMAND REGISTRY] command %s failed: %s", tostring(name), tostring(res)))
        return {
            ok = false,
            output = "[ERROR] custom command " .. tostring(name) .. " failed: " .. tostring(res),
        }
    end
    return normalize_result(res)
end

--- Drop every registered command. Intended for tests and hot reloads.
function M.reset()
    M.commands = {}
end

return M