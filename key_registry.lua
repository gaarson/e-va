--[[
============================================================================
[KEY REGISTRY] User-defined KEY BINDINGS registry.

Deliberate analogue of command_registry.lua / tool_registry.lua:
  * tool_registry.lua    -> machine-facing tools the LLM invokes
  * command_registry.lua -> human-facing /slash commands at the prompt
  * key_registry.lua     -> human-facing keyboard bindings, in TWO places:
                            (a) chat-mode editing keys handled by
                                ui/input/parser.lua (overridable subset only)
                            (b) the stream-time interrupt trigger, which is
                                declarative via config.KEYBINDINGS.stream.trigger
                                and consumed in C (patcher_core.c)

User bindings are supplied by the optional file
    <PROJECT_ROOT>/.e-va-conf/custom_keybindings.lua
and loaded at startup by agent/custom_keybindings.lua (wired from
agent/init.lua step 4.55), exactly parallel to .e-va-conf/custom_commands.lua
feeding command_registry.

Hard guarantees enforced here:
  1. PROTECTED bindings can NEVER be shadowed (see M.BUILTIN_NAMES /
     M.PROTECTED_BYTES). Remapping Ctrl+C / Ctrl+D / Enter / Backspace / ESC
     or the arrow keys could brick the interactive prompt permanently.
  2. A user handler can never crash the pipeline: every invocation goes
     through pcall and errors are converted into { ok = false, output = ... }.
  3. Registration is validated; anything malformed is rejected with a
     logger.error() and returns false WITHOUT touching the registry.

Entry shape:
    { name = 'ctrl+w', desc = 'Delete previous word', usage = 'ctrl+w',
      exec = function(ctx) ... end }

Handler contract:
    handler(ctx) -> string | nil | table
      string : treated as an input ACTION ('redraw' | 'submit' | 'cancel' |
               'start_paste' | 'end_paste'); unknown strings are ignored so a
               typo cannot desynchronise the editor loop
      nil    : no action (the byte falls through to the builtin behaviour)
      table  : { action = <string>, consumed = <boolean|nil> }
               consumed = true means "I handled this byte" even without an
               action, i.e. suppress the builtin fallback

Legal binding names are symbolic:
    single key   : 'ctrl+a', 'esc', 'f12', 'enter'
    chord/tap    : 'ctrl+d ctrl+d'   (double tap, used by the stream trigger)
============================================================================
]]

local logger = require("logger")

local M = {
    bindings = {},
}

--- Reserved builtin binding names. A user file may NOT register any of these:
--- the engine owns their semantics and remapping them can lock the user out of
--- the interactive prompt. Several specs depend on this too.
M.BUILTIN_NAMES = {
    ['ctrl+c'] = true,   -- cancel
    ['ctrl+d'] = true,   -- submit
    ['enter'] = true,    -- split line
    ['newline'] = true,  -- literal newline
    ['backspace'] = true,
    ['bs'] = true,
    ['esc'] = true,      -- escape / CSI state machine + default stream trigger
    ['up'] = true,
    ['down'] = true,
    ['left'] = true,
    ['right'] = true,
    ['home'] = true,
    ['end'] = true,
}

--- Raw control bytes owned by the engine. Defensive mirror of BUILTIN_NAMES:
--- parser.lua consults this BEFORE honouring any user binding, so even a
--- registry tampered with at runtime cannot steal these bytes.
M.PROTECTED_BYTES = {
    [3] = true,    -- Ctrl+C  cancel
    [4] = true,    -- Ctrl+D  submit
    [8] = true,    -- Backspace (BS)
    [10] = true,   -- LF      newline
    [13] = true,   -- CR      enter
    [27] = true,   -- ESC     escape sequence state machine
    [65] = true,   -- Up
    [66] = true,   -- Down
    [67] = true,   -- Right
    [68] = true,   -- Left
    [70] = true,   -- End
    [72] = true,   -- Home
    [127] = true,  -- Backspace (DEL)
}

--- Symbolic name -> raw byte, for the CHAT-MODE (overridable) subset only.
--- Everything else in BUILTIN_NAMES is intentionally absent.
M.NAME_TO_BYTE = {
    ['ctrl+a'] = 1,    -- beginning of line
    ['ctrl+e'] = 5,    -- end of line
    ['ctrl+k'] = 11,   -- kill to end of line
    ['ctrl+l'] = 12,   -- force full redraw
    ['ctrl+u'] = 21,   -- clear line
    ['ctrl+w'] = 23,   -- delete previous word
}

--- Reverse index built lazily (byte -> name) so lookups stay O(1).
local byte_to_name_cache = nil

local function byte_to_name()
    if byte_to_name_cache then return byte_to_name_cache end
    local t = {}
    for name, b in pairs(M.NAME_TO_BYTE) do
        if not M.PROTECTED_BYTES[b] then t[b] = name end
    end
    byte_to_name_cache = t
    return t
end

--- Legal binding name: one or more space-separated tokens of letters/digits/
--- '_'/'+'/'-' (e.g. 'ctrl+w', 'f12', 'ctrl+d ctrl+d'). No leading/trailing
--- spaces, no double spaces, no other punctuation.
-- Implemented as an explicit scan rather than a Lua pattern on purpose: the
-- validation must be identical regardless of locale/class-range quirks, and it
-- has to reject leading/trailing/double spaces unambiguously.
local function is_valid_name(name)
    if type(name) ~= "string" or name == "" then return false end
    local i, n = 1, #name
    local expect_token = true   -- a token must start here (rejects leading + double spaces)
    while i <= n do
        local c = name:sub(i, i)
        if c == " " then
            if expect_token then return false end
            expect_token = true
            i = i + 1
        elseif (c >= "a" and c <= "z") or (c >= "A" and c <= "Z")
            or (c >= "0" and c <= "9") or c == "_" or c == "+" or c == "-" then
            expect_token = false
            i = i + 1
        else
            return false
        end
    end
    -- A trailing space leaves expect_token set => reject
    return not expect_token
end

--- Actions the interactive input loop understands. Anything else returned by a
--- user handler is dropped (with a warning) instead of being acted upon.
local VALID_ACTIONS = {
    redraw = true,
    submit = true,
    cancel = true,
    start_paste = true,
    end_paste = true,
}

--- Register a user-defined key binding.
-- @param name string symbolic binding, e.g. 'ctrl+w' or 'ctrl+d ctrl+d'
-- @param description string one-line human description
-- @param usage string|nil usage hint (defaults to the name)
-- @param handler function invoked as handler(ctx)
-- @return boolean true when the binding was (re)registered, false otherwise
function M.register(name, description, usage, handler)
    if type(name) ~= "string" or name == "" then
        logger.error("[KEY REGISTRY] refused registration: binding name must be a non-empty string")
        return false
    end
    if not is_valid_name(name) then
        logger.error(string.format(
            "[KEY REGISTRY] refused invalid binding name '%s': expected symbolic tokens such as 'ctrl+w', 'f12' or 'ctrl+d ctrl+d'",
            tostring(name)))
        return false
    end
    if type(description) ~= "string" then
        logger.error(string.format(
            "[KEY REGISTRY] refused binding '%s': description must be a string", tostring(name)))
        return false
    end
    if type(handler) ~= "function" then
        logger.error(string.format(
            "[KEY REGISTRY] refused binding '%s': handler must be a function", tostring(name)))
        return false
    end
    if M.BUILTIN_NAMES[name] then
        logger.error(string.format(
            "[KEY REGISTRY] refused protected/builtin binding %s (engine-owned, cannot be remapped)",
            tostring(name)))
        return false
    end
    local byte = M.NAME_TO_BYTE[name]
    if byte and M.PROTECTED_BYTES[byte] then
        logger.error(string.format(
            "[KEY REGISTRY] refused binding %s: byte %d is reserved by the input engine",
            tostring(name), byte))
        return false
    end
    if M.bindings[name] then
        logger.warn(string.format("[KEY REGISTRY] duplicate binding %s overwritten", tostring(name)))
    end
    M.bindings[name] = {
        name = name,
        desc = description,
        usage = usage or name,
        exec = handler,
    }
    return true
end

--- Look up a registered binding entry (internal shape).
-- @param name string symbolic binding name
-- @return table|nil
function M.get(name)
    if type(name) ~= "string" then return nil end
    return M.bindings[name]
end

--- Is this exact binding name registered?
-- @param name string
-- @return boolean
function M.is_registered(name)
    if type(name) ~= "string" then return false end
    return M.bindings[name] ~= nil
end

--- Sorted array of public binding descriptors, for help rendering.
-- @return table array of { name = string, description = string, usage = string|nil }
function M.list()
    local out = {}
    for _, b in pairs(M.bindings) do
        table.insert(out, {
            name = b.name,
            description = b.desc,
            usage = b.usage,
        })
    end
    table.sort(out, function(a, c) return tostring(a.name) < tostring(c.name) end)
    return out
end

--- Normalize whatever a handler returned into { ok, action, consumed }.
local function normalize_result(res)
    if res == nil then
        return { ok = true, action = nil, consumed = false }
    end
    if type(res) == "string" then
        if VALID_ACTIONS[res] then
            return { ok = true, action = res, consumed = true }
        end
        logger.warn(string.format(
            "[KEY REGISTRY] handler returned unknown action '%s'; ignoring it", tostring(res)))
        return { ok = true, action = nil, consumed = false }
    end
    if type(res) == "table" then
        local action = res.action
        if action ~= nil and type(action) ~= "string" then
            action = tostring(action)
        end
        if action ~= nil and not VALID_ACTIONS[action] then
            logger.warn(string.format(
                "[KEY REGISTRY] handler returned unknown action '%s'; ignoring it", tostring(action)))
            action = nil
        end
        return { ok = true, action = action, consumed = (res.consumed == true) or (action ~= nil) }
    end
    logger.warn(string.format(
        "[KEY REGISTRY] handler returned unsupported value of type %s; ignoring it", type(res)))
    return { ok = true, action = nil, consumed = false }
end

--- Execute a registered binding. NEVER raises.
-- @param name string symbolic binding name
-- @param ctx table|nil context handed to the handler (input state, config, ...)
-- @return table { ok = boolean, action = string|nil, consumed = boolean }
function M.dispatch(name, ctx)
    if type(name) ~= "string" then
        return { ok = false, output = "Unknown binding", action = nil, consumed = false }
    end
    local b = M.bindings[name]
    if not b then
        return { ok = false, output = "Unknown binding", action = nil, consumed = false }
    end
    local ok, res = pcall(b.exec, ctx)
    if not ok then
        logger.error(string.format("[KEY REGISTRY] binding %s failed: %s", tostring(name), tostring(res)))
        return {
            ok = false,
            output = "[ERROR] custom keybinding " .. tostring(name) .. " failed: " .. tostring(res),
            action = nil,
            consumed = false,
        }
    end
    local norm = normalize_result(res)
    norm.output = (type(res) == "string" and VALID_ACTIONS[res]) and res or ""
    return norm
end

--- Byte-level lookup used by ui/input/parser.lua.
-- Returns the action string to honour plus whether the byte was consumed,
-- or nil/false when nothing is bound (so the builtin branch chain stays the
-- fallback and default behaviour is unchanged). A handler may consume a byte
-- without producing an action ({ consumed = true }), which the caller must
-- honour even when the action is nil.
-- NEVER raises: a broken user binding simply falls through to the builtin.
-- @param b number raw byte value
-- @param state table|nil current input state (passed to the handler as ctx.state)
-- @param utf8 table|nil utf8 helper module (available via ctx.utf8)
-- @param term_width number|nil terminal width
-- @return string|nil action ('redraw'|'submit'|'cancel'|'start_paste'|'end_paste'), boolean consumed
function M.dispatch_for_byte(b, state, utf8, term_width)
    if type(b) ~= "number" then return nil, false end
    if M.PROTECTED_BYTES[b] then return nil, false end
    local name = byte_to_name()[b]
    if not name then return nil, false end
    local entry = M.bindings[name]
    if not entry then return nil, false end
    local ctx = {
        byte = b,
        name = name,
        state = state,
        utf8 = utf8,
        term_width = term_width,
    }
    local ok, res = pcall(entry.exec, ctx)
    if not ok then
        logger.error(string.format("[KEY REGISTRY] binding %s failed: %s", tostring(name), tostring(res)))
        return nil, false
    end
    local norm = normalize_result(res)
    return norm.action, norm.consumed
end

--- Drop every registered binding. Intended for tests and hot reloads.
function M.clear()
    M.bindings = {}
end

-- Alias kept for symmetry with command_registry.reset().
M.reset = M.clear

return M