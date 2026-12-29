describe("ui.tty detection order", function()
    local original_getenv = os.getenv
    local original_execute = os.execute
    local original_stdout = io.stdout
    local original_posix_unistd = package.loaded["posix.unistd"]
    local original_require = require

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

    -- The real-world failure shape measured inside e-va-base (Debian lua5.4):
    -- os.execute returns THREE values and, for ANY non-zero exit, ENOSYS from
    -- system(): nil, "Function not implemented", 38. Because r1 is nil, a naive
    -- 'elseif r1 ~= nil' branch never fires and detection falls through to TERM.
    local function probe_enosys()
        return nil, "Function not implemented", 38
    end

    -- luaposix control helpers. Installed as package.loaded['posix.unistd'] so
    -- require('posix.unistd') resolves without touching the filesystem.
    -- Restores the pristine global require captured at describe-load time. Needed because
    -- posix_unavailable() swaps _G.require out; leaving it in place would make
    -- pcall(require,'posix.unistd') raise even when package.loaded is populated.
    local function restore_require()
        _G.require = original_require
    end

    local function posix_available(isatty_fn)
        restore_require()
        package.loaded["posix.unistd"] = { isatty = isatty_fn }
    end

    -- Simulates luaposix being absent: require raises, exactly like the sandbox.
    local function posix_unavailable()
        restore_require()
        package.loaded["posix.unistd"] = nil
        _G.require = function(name, ...)
            if name == "posix.unistd" then error("module 'posix.unistd' not found", 2) end
            return original_require(name, ...)
        end
    end

    -- Piped stdout: isatty(1) returns nil (plus an errno string), NOT false.
    local function posix_piped()
        return nil, "Inappropriate ioctl for device", 25
    end

    -- Real pty: isatty(1) returns 1.
    local function posix_tty()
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
        -- Default: no luaposix, so the cases below keep exercising the probes they
        -- were written for instead of short-circuiting on the new authoritative one.
        posix_unavailable()
    end)

    after_each(function()
        os.getenv = original_getenv
        os.execute = original_execute
        io.stdout = original_stdout
        _G.require = original_require
        package.loaded["posix.unistd"] = original_posix_unistd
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

    -- ==========================================================================
    -- luaposix probes: the signal that actually works inside e-va-base, where
    -- os.execute answers nil,'Function not implemented',38 for piped stdout.
    -- ==========================================================================

    it("REGRESSION: posix.isatty(1)==nil with TERM=xterm is NOT a TTY", function()
        -- This is the case that fails today: the ENOSYS fall-through resurrects TERM.
        set_env({ TERM = "xterm" })
        os.execute = probe_enosys
        posix_available(posix_piped)
        assert.is_false(reload_tty().is_tty)
    end)

    it("reports a TTY when posix.isatty(1)==1 even under TERM=dumb", function()
        set_env({ TERM = "dumb" })
        os.execute = probe_enosys
        posix_available(posix_tty)
        assert.is_true(reload_tty().is_tty)
    end)

    it("reports a TTY when posix.isatty(1)==1 with TERM unset", function()
        set_env({})
        os.execute = probe_enosys
        posix_available(posix_tty)
        assert.is_true(reload_tty().is_tty)
    end)

    it("does NOT let the ENOSYS os.execute shape resurrect TERM when luaposix is absent", function()
        set_env({ TERM = "xterm" })
        os.execute = probe_enosys
        posix_unavailable()
        assert.is_false(reload_tty().is_tty)
    end)

    it("prefers io.stdout:isatty() over the posix probe", function()
        io.stdout = { flush = function() end, isatty = function() return true end }
        set_env({})
        os.execute = probe_enosys
        posix_available(posix_piped)
        assert.is_true(reload_tty().is_tty)
    end)

    it("lets a negative io.stdout:isatty() win over a positive posix probe", function()
        io.stdout = { flush = function() end, isatty = function() return false end }
        set_env({ TERM = "xterm" })
        os.execute = probe_success_multi
        posix_available(posix_tty)
        assert.is_false(reload_tty().is_tty)
    end)

    it("treats a raising posix.isatty as unavailable rather than answering", function()
        set_env({ TERM = "screen" })
        os.execute = function() error("no shell available") end
        posix_available(function() error("bad file descriptor") end)
        assert.is_true(reload_tty().is_tty)
    end)

    it("still honours the TTY=1 override against a negative posix probe", function()
        set_env({ TTY = "1" })
        os.execute = probe_enosys
        posix_available(posix_piped)
        assert.is_true(reload_tty().is_tty)
    end)
end)