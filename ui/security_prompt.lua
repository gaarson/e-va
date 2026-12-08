local utils = require('utils.strings')
local colors = require('ui.colors')
local tty = require('ui.tty')
local M = {}
-- Live TTY state. nil => follow tty.is_tty dynamically (no stale load-time snapshot);
-- true/false => forced override. Stored outside the table so that M._is_tty stays both
-- readable and writable for existing tests (sp._is_tty = false / restore).
local _tty_override = nil
-- DEPRECATED ALIAS: `non_tty_mode` is a legacy name kept for existing callers and tests.
-- The policy is GLOBAL (TTY + non-TTY), so `security_mode` is the authoritative field.
-- Both metatable handlers below proxy `non_tty_mode` <-> `security_mode` bidirectionally,
-- so reading or writing either name always sees the same value.
setmetatable(M, {
    __index = function(t, k)
        if k == '_is_tty' then
            if _tty_override ~= nil then return _tty_override end
            return tty.is_tty
        end
        if k == 'non_tty_mode' then return rawget(t, 'security_mode') end
        return rawget(t, k)
    end,
    __newindex = function(t, k, v)
        -- TRAP: '_is_tty' is intercepted, so `sp._is_tty = nil` CLEARS the override
        -- (resume following tty.is_tty) rather than deleting a field. Use M.clear_is_tty().
        if k == '_is_tty' then _tty_override = v
        elseif k == 'non_tty_mode' then rawset(t, 'security_mode', v)
        else rawset(t, k, v) end
    end
})
-- ============================================================================
-- GLOBAL SECURITY POLICY
-- ----------------------------------------------------------------------------
-- This policy governs EVERY confirmation gate (shell tool, manifest HITL,
-- session restore) in BOTH interactive terminal runs AND non-TTY runs
-- (pipe / CI / docker). It is NOT merely a non-TTY fallback.
--   'auto_approve' = run without asking, anywhere (TTY or not)
--   'auto_deny'    = block everywhere, anywhere (TTY or not)
--   'prompt'       = ask the user when a TTY exists; FAIL CLOSED (deny) when
--                    no interactive input is available, so a pipe/CI run can
--                    never hang reading stdin.
-- Authoritative field is `security_mode`; the legacy name `non_tty_mode` remains a
-- bidirectional proxy (see metatable above) for existing callers and tests.
-- ============================================================================
M.security_mode = 'auto_deny'
local VALID_MODES = { auto_approve = true, prompt = true, auto_deny = true }
-- Pre-init safety default only: config.lua is the authoritative source at runtime and
-- re-applies the resolved policy via set_security_mode() in agent/init.lua step 5.5.
-- Preferred name is EVA_SECURITY_MODE; EVA_NON_TTY_MODE kept for backwards compatibility.
local env_mode = os.getenv('EVA_SECURITY_MODE') or os.getenv('EVA_NON_TTY_MODE')
if VALID_MODES[env_mode] then M.security_mode = env_mode end
--- Set the security policy. Applies to interactive TTY AND non-TTY runs.
-- @param mode string: 'auto_approve' | 'prompt' | 'auto_deny'
-- @return boolean true if the mode was accepted
function M.set_security_mode(mode)
    if mode == nil or not VALID_MODES[mode] then
        local ok, lg = pcall(require, 'logger')
        if ok and lg and lg.warn then
            lg.warn(string.format("[SECURITY] Invalid security mode '%s'; keeping '%s'.", tostring(mode), tostring(M.security_mode)))
        end
        return false
    end
    M.security_mode = mode
    return true
end
-- Backwards-compatible alias: existing callers and tests use set_non_tty_mode.
function M.set_non_tty_mode(mode) return M.set_security_mode(mode) end
--- Force the TTY state (test/sandbox helper). Passing nil clears the override.
-- @param v boolean|nil: true/false forces, nil follows ui.tty.is_tty again
function M.set_is_tty(v)
    -- Explicit branch: `and/or` idiom would collapse a legitimate `false` into nil.
    if v == true then _tty_override = true
    elseif v == false then _tty_override = false
    else _tty_override = nil end
end
--- Drop any forced TTY state so the module follows ui.tty.is_tty dynamically.
-- NOTE: assigning `sp._is_tty = nil` has exactly the same effect as calling this,
-- because the metatable intercepts that key (see M.clear_is_tty for the explicit form).
function M.reset_is_tty()
    _tty_override = nil
end
--- Explicit alias for reset_is_tty(): clear the forced TTY override.
-- Prefer this over `sp._is_tty = nil` — the assignment is intercepted by __newindex,
-- so it clears the override instead of unsetting a table field.
function M.clear_is_tty()
    _tty_override = nil
end
-- One-time warning: 'prompt' mode in a non-TTY run has no interactive input available.
local _warned_prompt = false
local function warn_prompt_once()
    if _warned_prompt then return end
    _warned_prompt = true
    local ok, lg = pcall(require, 'logger')
    if ok and lg and lg.warn then
        lg.warn("[SECURITY] non_tty_mode='prompt' has no interactive input available; requests are denied. Use 'auto_approve' or 'auto_deny' for non-TTY runs.")
    end
end
--- Generic confirmation wrapper
-- @param prompt string: The question to ask
-- @param default string: 'y' or 'n'
-- @return boolean allowed, string|nil reason
function M.confirm(prompt, default)
    default = default or 'n'
    -- Policy is resolved BEFORE the TTY check so auto_approve/auto_deny apply
    -- to interactive terminal runs too. Only 'prompt' depends on TTY state.
    local mode = M.security_mode
    if mode == 'auto_approve' then return true, nil end
    if mode == 'auto_deny' then return false, 'User declined' end
    -- mode == 'prompt': interactive when possible, fail closed otherwise.
    -- Always deny regardless of `default`: the module contract is FAIL CLOSED when no
    -- interactive input exists, matching confirm_execution / confirm_session_restore.
    if not M._is_tty then
        warn_prompt_once()
        return false, 'No interactive input available (denied)'
    end
    local input = require('ui.input')
    local result = input.confirm(prompt, default)
    if result then return true, nil
    else return false, 'User declined' end
end
--- Confirm execution of a shell command
-- Replaces inline logic in tools/shell.lua
-- @param agent_name string
-- @param cmd string
-- @return boolean allowed, string|nil reason
function M.confirm_execution(agent_name, cmd)
    -- Policy is resolved BEFORE the TTY check so auto_approve/auto_deny apply
    -- to interactive terminal runs too. Only 'prompt' depends on TTY state.
    local mode = M.security_mode
    if mode == 'auto_approve' then return true, nil end
    if mode == 'auto_deny' then return false, 'User declined' end
    -- mode == 'prompt': interactive when possible, fail closed otherwise
    if not M._is_tty then
        warn_prompt_once()
        return false, 'Non-TTY prompt mode: no interactive input available (denied)'
    end
    io.write(string.format("\n%s[SECURITY WARNING]%s Agent '%s' wants to execute: %s%s%s%s\n",
        colors.red, colors.reset,
        agent_name,
        colors.yellow, cmd, colors.reset,
        colors.reset))
    local input = require('ui.input')
    local result = input.confirm_with_reason(
        string.format("Agent '%s' wants to execute: %s", agent_name, cmd), 'n')
    return result.allowed, result.reason
end
--- Confirm session restoration
-- Replaces inline logic in agent/state.lua
-- @return boolean: true if user wants to restore, false otherwise
function M.confirm_session_restore()
    -- Policy is resolved BEFORE the TTY check so auto_approve/auto_deny apply
    -- to interactive terminal runs too. Only 'prompt' depends on TTY state.
    local mode = M.security_mode
    if mode == 'auto_approve' then return true, nil end
    if mode == 'auto_deny' then return false, 'User declined' end
    -- mode == 'prompt': interactive when possible, fail closed otherwise.
    -- Never fall through to ui.input without a TTY: it would block forever
    -- reading stdin in a pipe/CI/docker run.
    if not M._is_tty then
        warn_prompt_once()
        return false, 'User declined'
    end
    local input = require('ui.input')
    return input.confirm('\n[SYSTEM] Previous session found. Continue (y) or start new (n)?', 'n')
end
return M