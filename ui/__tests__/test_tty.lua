describe("ui.tty detection order", function()
    local original_getenv = os.getenv
    local original_execute = os.execute
    local original_stdout = io.stdout

    -- Env table consulted by the stubbed os.getenv.
    local env = {}

    local function set_env(t)
        env = t or {}
    end

    -- Simulates a successful 'test -t 1' probe (LuaJIT-style multi-return).
    local function probe_success_multi()
        return true, "exit", 0
    end

    -- Simulates a failed 'test -t 1' probe.
    local function probe_failure_multi()
        return false, "exit", 1
    end

    -- Simulates stock Lua 5.4, where os.execute returns a SINGLE status number.
    local function probe_success_single()
        return 0
    end

    local function probe_failure_single()
        return 1
    end

    -- Removes the optional io.stdout:isatty() fast path so the remaining
    -- strategies are actually exercised on every runtime.
    local function without_isatty()
        io.stdout = { flush = function() end }
    end

    local function reload_tty()
        package.loaded["ui.tty"] = nil
        return require("ui.tty")
    end

    before_each(function()
        set_env({})
        os.getenv = function(name) return env[name] end
        os.execute = probe_failure_multi
        without_isatty()
    end)

    after_each(function()
        os.getenv = original_getenv
        os.execute = original_execute
        io.stdout = original_stdout
        package.loaded["ui.tty"] = nil
    end)

    it("does NOT treat TERM alone as proof of a TTY when stdout is piped", function()
        -- Regression test: TERM=xterm with piped stdout must be non-interactive.
        set_env({ TERM = "xterm" })
        os.execute = probe_failure_multi
        assert.is_false(reload_tty().is_tty)
    end)

    it("does NOT treat TERM=dumb as a TTY either", function()
        set_env({ TERM = "dumb" })
        os.execute = probe_failure_multi
        assert.is_false(reload_tty().is_tty)
    end)

    it("reports a TTY when the OS probe succeeds, even without TERM", function()
        set_env({})
        os.execute = probe_success_multi
        assert.is_true(reload_tty().is_tty)
    end)

    it("reports a TTY when the OS probe succeeds under TERM=dumb", function()
        set_env({ TERM = "dumb" })
        os.execute = probe_success_multi
        assert.is_true(reload_tty().is_tty)
    end)

    it("accepts the single-number os.execute result used by stock Lua 5.4", function()
        set_env({})
        os.execute = probe_success_single
        assert.is_true(reload_tty().is_tty)
    end)

    it("rejects the single-number failure result from stock Lua 5.4", function()
        set_env({})
        os.execute = probe_failure_single
        assert.is_false(reload_tty().is_tty)
    end)

    it("falls back to TERM only when no OS probe is available at all", function()
        set_env({ TERM = "screen" })
        os.execute = function() error("no shell available") end
        assert.is_true(reload_tty().is_tty)
    end)

    it("returns false when nothing indicates a TTY", function()
        set_env({})
        os.execute = function() error("no shell available") end
        assert.is_false(reload_tty().is_tty)
    end)

    it("honours the TTY=1 override even when every probe says no", function()
        set_env({ TTY = "1" })
        os.execute = probe_failure_multi
        assert.is_true(reload_tty().is_tty)
    end)

    it("honours the TTY=true override", function()
        set_env({ TTY = "true" })
        os.execute = probe_failure_multi
        assert.is_true(reload_tty().is_tty)
    end)

    it("ignores an unrelated TTY value", function()
        set_env({ TTY = "yes" })
        os.execute = probe_failure_multi
        assert.is_false(reload_tty().is_tty)
    end)

    it("prefers io.stdout:isatty() over every other signal", function()
        io.stdout = { flush = function() end, isatty = function() return true end }
        set_env({})
        os.execute = probe_failure_multi
        assert.is_true(reload_tty().is_tty)
    end)

    it("always returns a boolean", function()
        set_env({ TERM = "xterm" })
        os.execute = probe_failure_multi
        local tty = reload_tty()
        assert.is_boolean(tty.is_tty)
        assert.is_boolean(tty.detect())
    end)
end)