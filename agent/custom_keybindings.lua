--[[
============================================================================
[CUSTOM KEYBINDINGS] Loader for user-defined keyboard bindings.

Deliberate structural twin of agent/custom_commands.lua (and of
agent/custom_tools.lua): the feature is OPTIONAL and INERT unless the user
supplies

    <PROJECT_ROOT>/.e-va-conf/custom_keybindings.lua

Nothing else changes when that file is absent — no registry entries, no log
noise beyond one debug line, byte-identical default behaviour.

Two accepted return shapes (both supported, exactly like custom commands):

  (a) IMPERATIVE — the file returns a function:

        return function(registry, utils, config, logger)
            registry.register('ctrl+l', 'Force full redraw', nil,
                function(ctx) return 'redraw' end)
        end

      The `registry` handed over is a counting PROXY around the real
      key_registry, so registrations are observable even if the user code
      keeps its own reference.

  (b) DECLARATIVE — the file returns a table map name -> binding:

        return {
            ['ctrl+w'] = { desc = 'Delete previous word',
                           handler = function(ctx) ... end },
            ['f12']    = function(ctx) ... end,          -- bare handler
        }

      Accepted per-entry keys: desc|description, usage, handler|exec|fn.

Hard guarantees enforced here:
  1. A missing file is SILENT (loadfile returns nil with no error message).
  2. A compile/runtime error in the user file NEVER aborts startup: the whole
     body runs under pcall and is reported through logger.error.
  3. One malformed entry does not abort the loop — bad entries are skipped
     with logger.error while the remaining ones still load.
  4. Entries are processed in SORTED name order so registration order (and
     therefore duplicate-overwrite outcome) is deterministic.
============================================================================
]]

local M = {}

--- Relative path (appended to config.PROJECT_ROOT) of the user file.
local USER_FILE = ".e-va-conf/custom_keybindings.lua"

--- Extract the handler function from a declarative entry.
-- Accepts a bare function or a table using any of the documented aliases.
-- @param entry function|table
-- @return function|nil
local function extract_handler(entry)
    if type(entry) == "function" then return entry end
    if type(entry) ~= "table" then return nil end
    if type(entry.handler) == "function" then return entry.handler end
    if type(entry.exec) == "function" then return entry.exec end
    if type(entry.fn) == "function" then return entry.fn end
    return nil
end

--- Extract the human description from a declarative entry.
-- @param entry function|table
-- @return string
local function extract_desc(entry)
    if type(entry) ~= "table" then return "user keybinding" end
    if type(entry.desc) == "string" then return entry.desc end
    if type(entry.description) == "string" then return entry.description end
    return "user keybinding"
end

--- Extract the usage hint from a declarative entry.
-- @param entry function|table
-- @return string|nil
local function extract_usage(entry)
    if type(entry) ~= "table" then return nil end
    if type(entry.usage) == "string" then return entry.usage end
    return nil
end

--- Load user keybindings into the given registry.
-- @param config table effective config (needs PROJECT_ROOT; optional
--   KEYBINDINGS.path override)
-- @param registry table key_registry module (must expose .register)
-- @param utils table|nil utility module forwarded to imperative handlers
-- @param logger table|nil logger (defaults to require("logger"))
-- @return number how many bindings were successfully registered
function M.load_custom_keybindings(config, registry, utils, logger)
    config = config or {}
    logger = logger or require("logger")

    if type(registry) ~= "table" or type(registry.register) ~= "function" then
        logger.error("[CUSTOM KEYBINDINGS] disabled: key_registry unavailable")
        return 0
    end

    local rel = config.KEYBINDINGS and config.KEYBINDINGS.path
    if type(rel) ~= "string" or rel == "" then rel = USER_FILE end
    local path = tostring(config.PROJECT_ROOT or ".") .. "/" .. rel

    -- Existence is checked explicitly BEFORE loadfile(): some builds report a
    -- missing file through the same error channel as a syntax error, which would
    -- turn the perfectly normal "feature disabled" case into a scary log line.
    local probe = io.open(path, "r")
    if not probe then
        -- Absent: the normal case. Stay quiet.
        if type(logger.debug) == "function" then
            logger.debug("[CUSTOM KEYBINDINGS] none found at " .. path)
        end
        return 0
    end
    probe:close()

    local chunk, err = loadfile(path)
    if not chunk then
        -- Present but broken: loud, but never fatal.
        logger.error("[CUSTOM KEYBINDINGS] failed to compile " .. path .. ": " .. tostring(err))
        return 0
    end

    -- Executing the chunk can itself raise (top-level code in the user file);
    -- that must never abort startup either.
    local ok_run, loaded = pcall(chunk)
    if not ok_run then
        logger.error("[CUSTOM KEYBINDINGS] error running " .. path .. ": " .. tostring(loaded))
        return 0
    end

    -- Shape (a): imperative registration function.
    if type(loaded) == "function" then
        local count = 0
        local proxy = setmetatable({}, {
            __index = function(_, k)
                local v = registry[k]
                return type(v) == "function" and v or v
            end,
        })
        function proxy.register(name, description, usage, handler)
            local ok = registry.register(name, description, usage, handler)
            if ok then count = count + 1 end
            return ok
        end
        local ok, call_err = pcall(loaded, proxy, utils, config, logger)
        if not ok then
            logger.error("[CUSTOM KEYBINDINGS] registration function raised: " .. tostring(call_err))
        end
        if count > 0 then
            logger.info(string.format("[CUSTOM KEYBINDINGS] loaded %d binding(s)", count))
        end
        return count
    end

    -- Shape (b): declarative table map.
    if type(loaded) ~= "table" then
        if loaded ~= nil then
            logger.error(string.format(
                "[CUSTOM KEYBINDINGS] %s must return a function or a table, got %s",
                path, type(loaded)))
        end
        return 0
    end

    local names = {}
    for name in pairs(loaded) do
        if type(name) == "string" then
            table.insert(names, name)
        else
            logger.error("[CUSTOM KEYBINDINGS] skipping entry with non-string key: " .. tostring(name))
        end
    end
    table.sort(names)

    local count = 0
    for _, name in ipairs(names) do
        local entry = loaded[name]
        local handler = extract_handler(entry)
        if type(handler) ~= "function" then
            logger.error(string.format(
                "[CUSTOM KEYBINDINGS] skipping '%s': no handler function found", tostring(name)))
        elseif registry.register(name, extract_desc(entry), extract_usage(entry), handler) then
            count = count + 1
        end
    end

    if count > 0 then
        logger.info(string.format("[CUSTOM KEYBINDINGS] loaded %d binding(s)", count))
    end
    return count
end

return M