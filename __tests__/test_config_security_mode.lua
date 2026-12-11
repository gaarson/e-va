local config = require('config')

-- LuaJIT/Lua has no os.setenv, so these specs inject a fake environment through the
-- lookup parameter of resolve_security_mode instead of mutating the real process env.
local function make_lookup(t)
    return function(k) return t[k] end
end

describe("config.resolve_security_mode", function()
    it("returns auto_deny when EVA_SECURITY_MODE is set", function()
        local mode = config.resolve_security_mode(make_lookup({ EVA_SECURITY_MODE = 'auto_deny' }))
        assert.equals('auto_deny', mode)
    end)

    it("falls back to the legacy EVA_NON_TTY_MODE variable", function()
        local mode = config.resolve_security_mode(make_lookup({ EVA_NON_TTY_MODE = 'prompt' }))
        assert.equals('prompt', mode)
    end)

    it("defaults to auto_approve when neither variable is set", function()
        assert.equals('auto_approve', config.resolve_security_mode(make_lookup({})))
    end)

    it("defaults to auto_approve when the value is an empty string", function()
        local mode = config.resolve_security_mode(make_lookup({ EVA_SECURITY_MODE = '' }))
        assert.equals('auto_approve', mode)
    end)

    it("falls back to auto_approve on an invalid value instead of failing", function()
        local mode = config.resolve_security_mode(make_lookup({ EVA_SECURITY_MODE = 'bogus' }))
        assert.equals('auto_approve', mode)
    end)

    it("trims surrounding whitespace", function()
        local mode = config.resolve_security_mode(make_lookup({ EVA_SECURITY_MODE = '  auto_deny  ' }))
        assert.equals('auto_deny', mode)
    end)

    it("prefers EVA_SECURITY_MODE over the legacy variable when both are set", function()
        local mode = config.resolve_security_mode(make_lookup({
            EVA_SECURITY_MODE = 'auto_deny',
            EVA_NON_TTY_MODE = 'prompt',
        }))
        assert.equals('auto_deny', mode)
    end)

    it("accepts every documented mode value", function()
        for _, valid in ipairs({ 'auto_approve', 'prompt', 'auto_deny' }) do
            local mode = config.resolve_security_mode(make_lookup({ EVA_SECURITY_MODE = valid }))
            assert.equals(valid, mode)
        end
    end)

    it("exposes a valid SHELL_SECURITY through the resolved config", function()
        -- Not asserting a specific value: the real environment may set EVA_SECURITY_MODE.
        local mode = config.get().PIPELINE_SETTINGS.SHELL_SECURITY
        assert.is_true(mode == 'auto_approve' or mode == 'prompt' or mode == 'auto_deny')
    end)
end)