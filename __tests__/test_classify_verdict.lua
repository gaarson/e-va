-- Busted: classify verdict must not be swallowed by pcall (single-source classify_result).
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
describe("classify_result single-source", function()
    setup(function()
        -- Tool whose classify returns false WITHOUT any signal
        registry.register("v5_no_signal", "desc", "usage",
            function() return { output = "[DISK ERROR]: nope" } end, nil,
            { classify = function() return false, "disk error" end }, false)
        -- Tool whose classify throws
        registry.register("v5_throw", "desc", "usage",
            function() return { output = "x" } end, nil,
            { classify = function() error("boom") end }, false)
        -- Normal tool with classify returning true
        registry.register("v5_ok", "desc", "usage",
            function() return { output = "fine" } end, nil,
            { classify = function() return true end }, false)
    end)
    it("classify=false without signal is a failure", function()
        local ok, err = registry.classify_result("v5_no_signal", { output = "[DISK ERROR]: nope" })
        assert.is_false(ok)
        assert.is_truthy(err:find("disk error", 1, true))
    end)
    it("classify hook that throws is a failure, not a crash", function()
        local ok, err = registry.classify_result("v5_throw", { output = "x" })
        assert.is_false(ok)
        assert.is_truthy(err:find("boom", 1, true))
    end)
    it("classify=true is success", function()
        local ok = registry.classify_result("v5_ok", { output = "fine" })
        assert.is_true(ok)
    end)
    it("signal=FAILURE always wins regardless of classify", function()
        local ok, err = registry.classify_result("v5_ok", { output = "x", signal = "FAILURE" })
        assert.is_false(ok)
        assert.equals("signal=FAILURE", err)
    end)
    it("unregistered tool defaults to success (no hook)", function()
        local ok = registry.classify_result("nonexistent_tool_xyz", { output = "x" })
        assert.is_true(ok)
    end)
end)