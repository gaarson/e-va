
-- Busted: mixed bare declarations enter episodes; generic ro-bare; episode_active naming.
local ms = require("agent.multi_stage")
local ms_router = require("agent.ms_router")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV5 episode entry", function()
    it("mixed bare declaration gets initial_payload from router (not nil)", function()
        local profile = { read_only = false, policy = { max_steps = 3 } }
        local result = ms_router.compute_initial_payload(profile, false, nil)
        assert.equals("", result, "mixed bare with max_steps>1 must get empty string, not nil")
    end)
    it("read-only bare declaration still gets initial_payload", function()
        local profile = { read_only = true }
        local result = ms_router.compute_initial_payload(profile, false, nil)
        assert.equals("", result, "read-only bare must get empty string")
    end)
    it("non-episode tool gets nil initial_payload", function()
        local profile = { read_only = false, policy = { max_steps = 1 } }
        local result = ms_router.compute_initial_payload(profile, false, nil)
        assert.is_nil(result, "single-step non-ro tool must get nil")
    end)
    it("payload present: returns payload_body directly", function()
        local profile = { read_only = false, policy = { max_steps = 1 } }
        local result = ms_router.compute_initial_payload(profile, true, '{"q":"test"}')
        assert.equals('{"q":"test"}', result, "has_payload=true must return payload_body")
    end)
    it("custom read-only tool with required args: generate first (not blind execute)", function()
        local parsers = require("multi_stage_executor.parsers")
        local registry = require("tool_registry")
        registry.register("mock_ro_tool", "Mock RO", "mock_ro_tool:{json}", function() return {output="ok"} end, nil, {
            validate_payload = function(payload)
                if payload:find('"q"%s*:', 1, true) then return true, nil end
                return false, "Missing required field 'q'"
            end
        })
        local ok, err = parsers.validate_payload("mock_ro_tool", "{}")
        assert.is_false(ok, "'{}' must fail validation when 'q' is required")
    end)
    it("MCP child bare: '{}' passes validation and enters readonly episode", function()
        local parsers = require("multi_stage_executor.parsers")
        local registry = require("tool_registry")
        registry.register("mock_mcp_child", "Mock MCP", "mock_mcp_child:{json}", function() return {output="ok"} end, nil, {
            validate_payload = function(payload)
                if payload == "{}" or payload:find("%{") then return true, nil end
                return false, "Invalid JSON"
            end
        })
        local ok = parsers.validate_payload("mock_mcp_child", "{}")
        assert.is_true(ok, "'{}' must pass validation for MCP child")
    end)
end)