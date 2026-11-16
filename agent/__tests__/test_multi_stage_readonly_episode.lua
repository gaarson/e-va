-- Busted test: read-only autopilot episode with observe + crystallize.
local ms = require("agent.multi_stage")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
describe("MSV2 Read-Only Episode", function()
    setup(function()
        registry.register("mcp_fake_probe", "probe", "usage", function(args)
            return { output = "DATA:" .. tostring(args) }
        end, nil, {
            is_mutation = false,
            classify = function(r) return true end,
            ms = {
                target = "none", dedup = "none", read_only = true,
                policy = { max_steps = 3 },
                observe = function(ctx, result) return "OBS:" .. tostring(result.output) end,
            },
        }, false)
    end)
    it("runs read-only autopilot with observe and crystallize", function()
        local ctx = {
            history = { A = { { role = "user", content = "TASK: gather" } } },
            file_tree = "",
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "mcp_fake_probe" } } },
                       LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } },
            knowledge_base = {}, thoughts = {},
        }
        function ctx:build_context()
            return { messages = { { role = "system", content = "SYS" }, { role = "user", content = "TASK: gather" } } }
        end
        function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
        function ctx:add_executed_command() end
        local ex = require("multi_stage_executor").new(ctx, "A", {})
        local calls = 0
        local deps = {
            logger = { info = function() end, warn = function() end, error = function() end },
            utils = {
                trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
                stream_token_printer = function() return function() end end,
                flush_stream_buffer = function() end,
            },
            llm = { send_request = function(_, msgs)
                calls = calls + 1
                local last = msgs[#msgs]
                local text = type(last.content) == "string" and last.content or ""
                if calls == 1 then
                    assert(text:find("NEXT ACTION", 1, true), "next_action prompt expected")
                    return { choices = { { message = { content = '{"q":"more"}' } } } }
                end
                return { choices = { { message = { content = "DONE" } } } }
            end },
            registry = registry,
        }
        local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }
        local profile = registry.get_manifest("mcp_fake_probe").ms
        profile.policy = { max_steps = 3 }
        local sig = ms.run_multi_stage_loop(ex, "A", {}, "gather", "TEST", true,
            { tool_name = "mcp_fake_probe", payload_hint = "h", success_criteria = "s", file_path = nil,
              profile = profile, initial_payload = '{"q":"first"}' },
            ctx, config, deps)
        assert.equals("AUTO_LOOP", sig, "episode must complete")
        local summary = ctx.history.A[#ctx.history.A].content
        assert.is_truthy(summary:find("[MULTI-STAGE RESULT]", 1, true))
        assert.is_truthy(summary:find("DO NOT REPEAT THIS OPERATION", 1, true))
        assert.is_truthy(summary:find("key_observation", 1, true), "crystallized observation expected")
        assert.is_falsy(summary:find("APPLIED TO DISK", 1, true), "read-only must not claim disk mutation")
        assert.is_true(#ex.observations >= 1, "observe hook must run")
    end)
end)