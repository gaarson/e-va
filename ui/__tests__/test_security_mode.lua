local tty = require('ui.tty')
local sp = require('ui.security_prompt')

describe("security_prompt TTY mode handling", function()
    local orig_tty, orig_mode

    before_each(function()
        orig_tty = tty.is_tty
        orig_mode = sp.non_tty_mode
        sp.reset_is_tty()
    end)

    after_each(function()
        -- Always restore global state so other suites are unaffected.
        sp.reset_is_tty()
        tty.is_tty = orig_tty
        sp.set_non_tty_mode(orig_mode)
    end)

    it("propagates live tty.is_tty changes (no stale snapshot)", function()
        tty.is_tty = false
        sp.set_non_tty_mode('auto_approve')
        assert.is_true(sp.confirm_execution('A', 'ls'))

        -- Flipping the source of truth must be visible immediately.
        tty.is_tty = true
        assert.is_true(sp._is_tty)
    end)

    it("supports explicit override and reset", function()
        tty.is_tty = true
        sp.set_is_tty(false)
        assert.is_false(sp._is_tty)

        sp.reset_is_tty()
        assert.is_true(sp._is_tty)
    end)

    it("ignores invalid non_tty_mode values", function()
        tty.is_tty = false
        sp.set_non_tty_mode('auto_deny')
        sp.set_non_tty_mode('bogus')
        assert.equals('auto_deny', sp.non_tty_mode)

        local allowed, reason = sp.confirm_execution('A', 'ls')
        assert.is_false(allowed)
        assert.equals('User declined', reason)
    end)

    it("does not hang on confirm_session_restore in non-TTY prompt mode", function()
        tty.is_tty = false
        sp.set_non_tty_mode('prompt')
        local allowed, reason = sp.confirm_session_restore()
        assert.is_false(allowed)
        assert.is_not_nil(reason)
    end)

    it("fails closed in non-TTY prompt mode regardless of default", function()
        tty.is_tty = false
        sp.set_non_tty_mode('prompt')
        local ok_n, reason_n = sp.confirm('q', 'n')
        assert.is_false(ok_n)
        assert.is_not_nil(reason_n)
        local ok_exec, reason_exec = sp.confirm_execution('A', 'ls')
        assert.is_false(ok_exec)
        assert.is_not_nil(reason_exec)
        -- Fail-closed contract: a 'y' default must NOT auto-approve without a TTY.
        local ok_y, reason_y = sp.confirm('q', 'y')
        assert.is_false(ok_y)
        assert.is_not_nil(reason_y)
    end)
end)