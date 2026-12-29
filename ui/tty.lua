local M = {}

--- Detects whether stdout is connected to a TTY.
-- Authoritative OS probes are tried BEFORE any heuristic, so a container or CI job with
-- TERM set but piped stdout is correctly reported as non-interactive instead of entering
-- raw-mode TUI rendering and leaking ANSI escapes into machine-readable output.
-- Order: io.stdout:isatty() -> luaposix isatty(1) -> 'test -t 1' shell probe -> TERM heuristic.
-- The TERM heuristic is a LAST RESORT reached only when no probe could run at all; it never
-- overrides a probe that answered.
-- @return boolean: true if running in a TTY, false otherwise
function M.detect()
    -- Primary: io.stdout:isatty() (available in LuaJIT and some Lua builds)
    if io.stdout and type(io.stdout.isatty) == 'function' then
        return io.stdout:isatty() and true or false
    end

    -- Normalizes the three result shapes os.execute can produce into either a definitive
    -- boolean or nil meaning "this probe could not answer".
    --   numeric status (stock Lua 5.4)      -> status == 0
    --   (true, 'exit'|'signal', code)       -> code is nil or 0
    --   (false, ...)                        -> false
    --   (nil, errmsg, errno) e.g. ENOSYS 38 -> nil (uninterpretable, NOT an answer)
    local function normalize_execute_result(a, c)
        if type(a) == 'number' then return a == 0 end
        if a == true then return (c == nil or c == 0) end
        if a == false then return false end
        return nil
    end

    -- Authoritative probe #1: luaposix. This is the signal that actually works inside the
    -- e-va-base image, where os.execute answers nil,'Function not implemented',38 for ANY
    -- non-zero exit (ENOSYS from system()), which would otherwise fall through to TERM and
    -- misreport piped stdout as a terminal. isatty returns 1 on a pty and nil (+ errno) when
    -- piped, and raises on bad descriptors, hence the pcall. A nil/false answer is DEFINITIVE:
    -- it returns false and must never fall through to the heuristic.
    local has_posix, posix = pcall(require, 'posix.unistd')
    if has_posix and type(posix) == 'table' and type(posix.isatty) == 'function' then
        local got, res = pcall(posix.isatty, 1)
        if got then
            return (res == 1 or res == true) and true or false
        end
        -- Raising probe: treat as unavailable and let the remaining strategies decide.
    end

    -- Authoritative probe #2: POSIX shell probe. If os.execute itself could not be called at
    -- all (pcall failed), nothing answered and we may fall back to the heuristic below.
    local ok, r1, r2, r3 = pcall(function()
        return os.execute('test -t 1 >/dev/null 2>&1')
    end)
    if ok then
        local verdict = normalize_execute_result(r1, r3)
        if verdict ~= nil then
            -- The probe ran and produced an interpretable answer. Honour it even when that
            -- answer is "no": an uninterpretable/failed shell result must not resurrect TERM.
            return verdict and true or false
        end
        -- os.execute was callable but returned an unrecognizable shape (the ENOSYS case).
        -- That is still a probe that ran, so report non-interactive rather than guessing.
        return false
    end

    -- Last resort heuristic: reached ONLY when no OS probe could run at all (e.g. no shell
    -- available in the sandbox). TERM alone never overrides an answered probe.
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