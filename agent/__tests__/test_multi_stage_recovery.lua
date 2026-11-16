-- Busted test: recovery dispatcher must actually retry on UNKNOWN.
local ms = require("agent.multi_stage")
require("ui").configure("silent")

describe("Multi-stage recovery from empty response", function()
    it("retries at least once for UNKNOWN status", function()
        local calls = 0
        local deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = {
                trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end,
                flush_stream_buffer = function() end,
            },
            llm = {
                send_request = function()
                    calls = calls + 1
                    return { choices = { { message = { content = "recovered" } } } }
                end,
            },
            context_optimizer = { shrink_max_tokens = function() return 1024 end },
            optimizer = { generate_continuation_prompt = function() return nil end },
        }
        local ctx = { history = { A = {} } }
        local config = {
            AGENT_DEFAULTS = { min_max_tokens = 1024 },
            LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 },
            CONTEXT_FLOW = {},
        }
        local content = ms.recover_from_empty_response(
            ctx, "A", { params = {} }, config, {}, nil, {}, "UNKNOWN", deps)
        assert.is_true(calls >= 1, "no retry attempt was made for UNKNOWN (budget burned by no-ops)")
        assert.equals("recovered", content)
    end)
end)