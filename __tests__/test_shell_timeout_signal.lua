-- test_shell_timeout_signal.lua
-- TDD tests for tools/shell.lua non-interactive mode.
-- Uses real OS calls with mocked os.time to keep tests fast (<5s).

local utils = require("utils")

-- Mock ui.security_prompt to avoid blocking on user input
local orig_ui = require("ui")
if not orig_ui.security_prompt then
    orig_ui.security_prompt = {}
end
orig_ui.security_prompt.confirm_execution = function() return true, nil end

-- Capture the shell handler
local function get_shell_handler()
    local captured = nil
    local mock_registry = {
        register = function(name, desc, example, handler, _, manifest)
            if name == "shell" then captured = handler end
        end
    }
    package.loaded["tools.shell"] = nil
    local shell_mod = require("tools.shell")
    shell_mod.register(mock_registry)
    return captured
end

local function make_ctx(shell_timeout)
    return {
        config = { LIMITS = { SHELL_TIMEOUT = shell_timeout or 2 } },
        test_failures = 0,
    }
end

-- Mock os.time: each sleep call advances virtual time by `step` seconds.
-- Triggers POLL_TIMEOUT (90s) in ~18 iterations with step=5.
local function mock_time(step)
    step = step or 5
    local orig_time = os.time
    local orig_execute = os.execute
    local t = 1000

    os.time = function() return t end
    os.execute = function(cmd)
        if cmd:match("^sleep") then
            t = t + step
        end
        return orig_execute(cmd)
    end

    local restore = function()
        os.time = orig_time
        os.execute = orig_execute
    end
    return { restore = restore }
end

describe("shell non-interactive: timeout and signal", function()
    local handler

    setup(function()
        handler = get_shell_handler()
    end)

    it("polling timeout returns TIMEOUT signal, not false success", function()
        -- sleep 30 will be killed by `timeout 2` (exit 124), but mocked time
        -- fast-forwards past POLL_TIMEOUT before the real process finishes.
        local m = mock_time(5)
        local ctx = make_ctx(2)

        local result = handler("sleep 30", ctx, "CODER")
        m.restore()

        assert.equals("TIMEOUT", result.signal,
            "Timeout must produce signal='TIMEOUT', got: " .. tostring(result.signal))
    end)

    it("non-zero exit code returns FAILURE signal", function()
        -- `exit 1` finishes instantly; timeout records exit_code=1.
        local ctx = make_ctx(2)

        local result = handler("exit 1", ctx, "CODER")

        assert.equals("FAILURE", result.signal,
            "exit_code=1 must produce signal='FAILURE', got: " .. tostring(result.signal))
    end)

    it("zero exit code returns no failure signal", function()
        local ctx = make_ctx(2)

        local result = handler("true", ctx, "CODER")

        assert.is_nil(result.signal,
            "exit_code=0 must not produce a failure signal, got: " .. tostring(result.signal))
    end)

    it("CB does not track non-test commands that contain 'test' as substring", function()
        -- "cat /nonexistent_latest_file" contains "test" (in "latest") and exits 1.
        -- Current code: cmd:match("test") → true, exit_code≠0 → test_failures++.
        -- Expected: this is NOT a test/build command, test_failures must stay 0.
        local ctx = make_ctx(2)

        handler("cat /nonexistent_latest_file", ctx, "CODER")

        assert.equals(0, ctx.test_failures,
            "'cat /nonexistent_latest_file' must not increment test_failures (substring 'test' in 'latest')")
    end)

    it("CB does not count output containing 'error' substring as failure when exit_code=0", function()
        -- Command contains "build" (triggers CB block), exits 0, but output has "errors".
        -- Current code: res:match("[Ee]rror") → true → test_failures++.
        -- Expected: exit_code=0 means success, test_failures must stay 0.
        local ctx = make_ctx(2)

        handler("sh -c 'echo build; echo \"0 errors found\"; exit 0'", ctx, "CODER")

        assert.equals(0, ctx.test_failures,
            "'0 errors found' with exit_code=0 must not increment test_failures")
    end)

    it("POLL_TIMEOUT is derived from SHELL_TIMEOUT, not hardcoded", function()
        local f = io.open("tools/shell.lua", "r")
        assert.is_not_nil(f, "Cannot read tools/shell.lua")
        local content = f:read("*a")
        f:close()

        local hardcoded = content:match("local POLL_TIMEOUT%s*=%s*(%d+)")
        assert.is_nil(hardcoded,
            "POLL_TIMEOUT must not be a hardcoded constant (found: " .. tostring(hardcoded) .. ")")
    end)

    it("background process is killed on polling timeout", function()
        local f = io.open("tools/shell.lua", "r")
        assert.is_not_nil(f)
        local content = f:read("*a")
        f:close()

        local has_kill = content:match("kill") ~= nil
        assert.is_true(has_kill,
            "Must kill background process on polling timeout to prevent orphaned writers")
    end)
end)