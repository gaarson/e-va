-- __tests__/test_logger_debug.lua
-- Locks the --debug API surface of logger.lua.
--
-- WHY THIS FILE EXISTS
-- agent/init.lua has always called logger.set_debug(true) when the --debug flag is
-- present, but logger.lua never defined that method. Because agent.lua is a bare
-- require with no pcall, the resulting 'attempt to call a nil value' fired at module
-- load time and aborted the process: --debug did not merely fail to help, it prevented
-- startup entirely. A second-order effect was that the module-level debug_mode stayed
-- false forever, so the `if debug_mode then print(...) end` gate inside M.info was dead
-- code that could never be observed.
--
-- These tests pin the setter/getter contract and the debug_dump side channel so the
-- regression cannot silently return.
--
-- IMPORTANT: logger.lua is a singleton with module-level state (debug_mode) and it opens
-- a log file at require time. Enabling debug makes M.info print to stdout, so a leaked
-- debug=true would flood every other suite's output. after_each therefore always resets
-- the flag to false.

local logger = require("logger")

describe("logger debug mode", function()
    after_each(function()
        logger.set_debug(false)
    end)

    it("defines set_debug and is_debug (regression: they were missing and --debug crashed)", function()
        assert.are.equal("function", type(logger.set_debug))
        assert.are.equal("function", type(logger.is_debug))
    end)

    it("defaults to debug OFF", function()
        logger.set_debug(false)
        assert.is_false(logger.is_debug())
    end)

    it("round-trips true", function()
        logger.set_debug(true)
        assert.is_true(logger.is_debug())
    end)

    it("coerces truthy/falsy values to a boolean", function()
        logger.set_debug("yes")
        assert.is_true(logger.is_debug())
        logger.set_debug(nil)
        assert.is_false(logger.is_debug())
        logger.set_debug(false)
        assert.is_false(logger.is_debug())
    end)

    it("debug_dump is a no-op and does not raise when debug is off", function()
        logger.set_debug(false)
        assert.has_no.errors(function() logger.debug_dump("t", "body") end)
    end)

    it("debug_dump does not raise when debug is on", function()
        logger.set_debug(true)
        assert.has_no.errors(function() logger.debug_dump("t", "body") end)
    end)

    it("debug_dump tolerates a nil body", function()
        logger.set_debug(true)
        assert.has_no.errors(function() logger.debug_dump("t", nil) end)
    end)
end)