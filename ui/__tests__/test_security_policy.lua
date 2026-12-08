local tty = require('ui.tty')
local sp = require('ui.security_prompt')

-- The 'prompt' path reaches into ui.input, which would block forever reading
-- stdin under a test runner. Stub it via package.loaded so every gate is safe.
describe("security_prompt global policy (TTY + non-TTY)", function()
    local orig_tty, orig_mode, orig_input
    local input_called

    before_each(function()
        orig_tty = tty.is_tty
        orig_mode = sp.non_tty_mode
        orig_input = package.loaded['ui.input']
        input_called = false

        package.loaded['ui.input'] = {
            confirm = function(prompt, default)
                input_called = true
                return true
            end,
            confirm_with_reason = function(prompt, default)
                input_called = true
                return { allowed = true, reason = nil }
            end,
        }

        sp.reset_is_tty()
    end)

    after_each(function()
        -- Always restore global state so other suites are unaffected.
        sp.reset_is_tty()
        tty.is_tty = orig_tty
        sp.set_non_tty_mode(orig_mode)
        if orig_input ~= nil then
            package.loaded['ui.input'] = orig_input
        else
            package.loaded['ui.input'] = nil
        end
    end)

    it("auto_approve skips the prompt entirely even with a TTY", function()
        sp.set_is_tty(true)
        assert.is_true(sp._is_tty)
        sp.set_non_tty_mode('auto_approve')

        local allowed, reason = sp.confirm_execution('CODER', 'rm -rf build')
        assert.is_true(allowed)
        assert.is_nil(reason)
        -- The whole point of the fix: no interactive prompt in a real terminal.
        assert.is_false(input_called)
    end)

    it("auto_deny blocks even with a TTY and never touches ui.input", function()
        sp.set_is_tty(true)
        sp.set_non_tty_mode('auto_deny')

        local allowed, reason = sp.confirm_execution('CODER', 'ls')
        assert.is_false(allowed)
        assert.equals('User declined', reason)
        assert.is_false(input_called)
    end)

    it("prompt mode with a TTY asks the user and honors approval", function()
        sp.set_is_tty(true)
        sp.set_non_tty_mode('prompt')

        local allowed, reason = sp.confirm_execution('CODER', 'ls -la')
        assert.is_true(input_called)
        assert.is_true(allowed)
        assert.is_nil(reason)
    end)

    it("prompt mode with a TTY honors a user denial", function()
        sp.set_is_tty(true)
        sp.set_non_tty_mode('prompt')
        package.loaded['ui.input'].confirm_with_reason = function()
            input_called = true
            return { allowed = false, reason = 'User declined' }
        end

        local allowed, reason = sp.confirm_execution('CODER', 'ls -la')
        assert.is_true(input_called)
        assert.is_false(allowed)
        assert.equals('User declined', reason)
    end)

    it("confirm() follows the policy before checking TTY", function()
        sp.set_is_tty(true)

        sp.set_non_tty_mode('auto_approve')
        assert.is_true(sp.confirm('q', 'n'))
        assert.is_false(input_called)

        sp.set_non_tty_mode('auto_deny')
        local allowed, reason = sp.confirm('q', 'y')
        assert.is_false(allowed)
        assert.equals('User declined', reason)
        assert.is_false(input_called)
    end)

    it("confirm_session_restore auto-approves with a TTY under auto_approve", function()
        sp.set_is_tty(true)
        sp.set_non_tty_mode('auto_approve')

        local allowed = sp.confirm_session_restore()
        assert.is_true(allowed)
        assert.is_false(input_called)
    end)

    it("set_security_mode validates input and reports acceptance", function()
        sp.set_non_tty_mode('auto_deny')

        assert.is_false(sp.set_security_mode('bogus'))
        assert.equals('auto_deny', sp.non_tty_mode)

        assert.is_false(sp.set_security_mode(nil))
        assert.equals('auto_deny', sp.non_tty_mode)

        assert.is_true(sp.set_security_mode('prompt'))
        assert.equals('prompt', sp.non_tty_mode)

        assert.is_true(sp.set_security_mode('auto_approve'))
        assert.equals('auto_approve', sp.non_tty_mode)
    end)

    it("set_non_tty_mode stays a working alias for set_security_mode", function()
        sp.set_is_tty(true)
        assert.is_true(sp.set_non_tty_mode('auto_approve'))
        assert.equals('auto_approve', sp.non_tty_mode)
        assert.is_false(sp.set_non_tty_mode('nope'))
        assert.equals('auto_approve', sp.non_tty_mode)
    end)

    it("prompt mode fails closed without a TTY", function()
        sp.set_is_tty(false)
        sp.set_non_tty_mode('prompt')

        local allowed, reason = sp.confirm_execution('CODER', 'ls')
        assert.is_false(allowed)
        assert.is_not_nil(reason)
        assert.is_false(input_called)

        local restore_ok = sp.confirm_session_restore()
        assert.is_false(restore_ok)
        assert.is_false(input_called)
    end)
    it("confirm() fails closed in non-TTY prompt mode even with a 'y' default", function()
        sp.set_is_tty(false)
        sp.set_non_tty_mode('prompt')
        local allowed, reason = sp.confirm('q', 'y')
        assert.is_false(allowed)
        assert.is_not_nil(reason)
        -- Fail-closed means never reaching ui.input: no stdin read can block a pipe/CI run.
        assert.is_false(input_called)
    end)
    it("exposes security_mode as authoritative with non_tty_mode as a bidirectional proxy", function()
        sp.set_security_mode('auto_deny')
        assert.equals('auto_deny', sp.security_mode)
        assert.equals('auto_deny', sp.non_tty_mode)
        -- Writing the legacy name must be visible through the authoritative one.
        sp.non_tty_mode = 'prompt'
        assert.equals('prompt', sp.security_mode)
        assert.equals('prompt', sp.non_tty_mode)
        -- And writing the authoritative name must be visible through the legacy one.
        sp.security_mode = 'auto_approve'
        assert.equals('auto_approve', sp.non_tty_mode)
    end)
    it("clear_is_tty() restores following of tty.is_tty after a forced override", function()
        assert.is_function(sp.clear_is_tty)
        tty.is_tty = true
        sp.set_is_tty(false)
        assert.is_false(sp._is_tty)
        sp.clear_is_tty()
        -- No longer forced: the module tracks the live source of truth again.
        assert.is_true(sp._is_tty)
        tty.is_tty = false
        assert.is_false(sp._is_tty)
    end)
end)