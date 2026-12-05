-- Busted: manifest hooks that throw error() must NOT crash the process.
local registry = require("tool_registry")
local parsers = require("multi_stage_executor.parsers")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV5 hook hardening", function()
    it("validate_payload: crashing hook returns false, not a Lua error", function()
        registry.register("crash_validate", "Crash V", "crash_validate:x", function() return {output="ok"} end, nil, {
            validate_payload = function(payload)
                error("intentional crash in validate_payload")
            end
        })
        local ok, err = parsers.validate_payload("crash_validate", "some payload")
        assert.is_false(ok, "crashing validate_payload must return false")
        assert.is_truthy(err:find("crashed", 1, true), "error message should mention crash: " .. tostring(err))
    end)
    it("estimate_complexity: crashing hook returns 'complex', not a Lua error", function()
        registry.register("crash_complexity", "Crash C", "crash_complexity:x", function() return {output="ok"} end, nil, {
            estimate_complexity = function()
                error("intentional crash in estimate_complexity")
            end
        })
        local result = parsers.estimate_complexity("crash_complexity", "hint", "file.lua")
        assert.equals("complex", result, "crashing estimate_complexity must fall back to 'complex'")
    end)
    it("classify via registry.classify_result: crashing hook returns false, not a Lua error", function()
        registry.register("crash_classify", "Crash Cl", "crash_classify:x", function() return {output="ok"} end, nil, {
            classify = function(result)
                error("intentional crash in classify")
            end
        })
        local ok, err = registry.classify_result("crash_classify", { output = "some output" })
        assert.is_false(ok, "crashing classify must return false via classify_result")
        assert.is_truthy(err:find("crashed", 1, true), "error should mention crash: " .. tostring(err))
    end)
    it("generate_hint: crashing hook returns empty string in build_generate_system_context", function()
        registry.register("crash_hint", "Crash H", "crash_hint:x", function() return {output="ok"} end, nil, {
            generate_hint = function()
                error("intentional crash in generate_hint")
            end
        })
        -- Create a minimal executor to test build_generate_system_context
        local executor_mod = require("multi_stage_executor.executor")
        local ctx = {
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = {"crash_hint"} } }, LIMITS = {} },
            knowledge_base = {},
            thoughts = {},
        }
        local ex = executor_mod.new(ctx, "A", {})
        ex.intent = { TOOL = "crash_hint" }
        ex.intent_raw = "GOAL: test\nTOOL: crash_hint"
        ex.file_path = ""
        ex.iteration = 1
        -- Should NOT throw; should return a string (possibly with empty hint)
        local ok, result = pcall(function()
            return ex:build_generate_system_context()
        end)
        assert.is_true(ok, "build_generate_system_context must not crash when generate_hint throws")
    end)
    it("review_checks: crashing hook returns empty string in build_review_prompt", function()
        registry.register("crash_review", "Crash R", "crash_review:x", function() return {output="ok"} end, nil, {
            review_checks = function()
                error("intentional crash in review_checks")
            end
        })
        local executor_mod = require("multi_stage_executor.executor")
        local ctx = {
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = {"crash_review"} } }, LIMITS = {} },
            knowledge_base = {},
            thoughts = {},
        }
        local ex = executor_mod.new(ctx, "A", {})
        ex.intent = { TOOL = "crash_review" }
        ex.intent_raw = "GOAL: test\nTOOL: crash_review"
        ex.payload = "some payload"
        ex.last_result = "some result"
        -- Should NOT throw
        local ok, result = pcall(function()
            return ex:build_review_prompt()
        end)
        assert.is_true(ok, "build_review_prompt must not crash when review_checks throws")
    end)
end)