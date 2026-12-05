-- Busted: thinking stripped; invocation guard only for registered tools; literal ext match.
local parsers = require("multi_stage_executor.parsers")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
describe("MSV6 sanitize hardening", function()
    describe("thinking block stripping", function()
        it("strips balanced <thinking> blocks", function()
            assert.equals("local x = 1", parsers.sanitize_payload("<thinking>\nreason\n</thinking>\nlocal x = 1"))
        end)

        it("strips multiple blocks and think variant", function()
            local raw = "thinka" .. "payload<thinking>b</thinking>"
            -- Use actual tags
            local raw2 = "<think>a</think>payload<thinking>b</thinking>"
            assert.equals("payload", parsers.sanitize_payload(raw2))
        end)

        it("does NOT strip unbalanced tag (keeps content safe)", function()
            local raw = "<thinking>no close\nlocal x = 1"
            assert.is_truthy(parsers.sanitize_payload(raw):find("local x = 1", 1, true))
        end)
    end)

    describe("invocation guard - registered tools only", function()
        it("tiny key:value with unregistered prefix is NOT rejected", function()
            local ok = parsers.validate_payload("create_file", "host:8080")
            assert.is_true(ok)
        end)

        it("registered-tool invocation string IS rejected", function()
            local ok = parsers.validate_payload("create_file", "create_file:a.txt")
            assert.is_false(ok)
        end)
    end)

    describe("literal extension match", function()
        it("matches .md literally (not as pattern)", function()
            assert.equals("simple", parsers.estimate_complexity("create_file", "", "foo.md"))
        end)

        it("does NOT match 'xmd' as .md pattern", function()
            -- "fooxmd" ends with "xmd" not ".md" so should be complex
            assert.equals("complex", parsers.estimate_complexity("create_file", "", "fooxmd"))
        end)
    end)
end)