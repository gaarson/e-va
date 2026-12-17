local M = {}

--- Detects whether stdout is connected to a TTY.
-- Authoritative OS probes are tried BEFORE any heuristic, so a container or CI job with
-- TERM set but piped stdout is correctly reported as non-interactive instead of entering
-- raw-mode TUI rendering and leaking ANSI escapes into machine-readable output.
-- Order: io.stdout:isatty() -> POSIX 'test -t 1' -> TERM heuristic (last resort).
-- @return boolean: true if running in a TTY, false otherwise
function M.detect()
    -- Primary: io.stdout:isatty() (available in LuaJIT and some Lua builds)
    if io.stdout and type(io.stdout.isatty) == 'function' then
        return io.stdout:isatty() and true or false
    end

    -- Secondary: authoritative shell probe. Accepts BOTH result shapes returned by
    -- os.execute: LuaJIT's (true, 'exit', 0) and stock Lua 5.4's single status number.
    local ok, r1, r2, r3 = pcall(function()
        return os.execute('test -t 1 >/dev/null 2>&1')
    end)
    if ok then
        if type(r1) == 'number' then
            -- Stock Lua 5.4: exit status only. An authoritative answer is TERMINAL --
            -- a non-zero status means "not a TTY" and must not fall through to TERM.
            return r1 == 0
        elseif r1 ~= nil then
            -- LuaJIT: success flag plus 'exit'/'signal' and the exit code. Also terminal.
            if r3 == nil or r3 == 0 then return true end
            return false
        end
    end

    -- Last resort heuristic: reached ONLY when no OS probe could answer at all (e.g. no
    -- shell available in the sandbox). TERM alone never overrides an answered probe.
    local term = os.getenv('TERM')
    if term and term ~= '' and term ~= 'dumb' then
        return true
    end

    return false
end

--- Cached TTY detection result.
-- Evaluated once at module load time. Can be overridden by TTY environment variable.
M.is_tty = M.detect()

--- Allow overriding TTY detection via environment variable.
-- Useful for CI/CD pipelines or forced TTY simulation.
if not M.is_tty then
    local tty_env = os.getenv('TTY')
    M.is_tty = (tty_env == '1' or tty_env == 'true')
end

return M