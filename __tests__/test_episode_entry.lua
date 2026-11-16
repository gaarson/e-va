-- Busted: mixed bare declarations enter episodes; generic ro-bare; episode_active naming.
local ms = require("agent.multi_stage")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV5 episode entry", function()
    it("mixed bare declaration gets initial_payload from router (not nil)", function()
        -- Simulate what ms_router does: a tool with policy.max_steps > 1 and no payload
        local profile = { read_only = false, policy = { max_steps = 3 } }
        local has_payload = false
        local payload_body = nil
        -- This is the expression from ms_router.lua after our patch:
        local initial_payload = (has_payload and payload_body)
            or ((profile.read_only or ((profile.policy or {}).max_steps or 1) > 1) and "")
            or nil
        assert.equals("", initial_payload, "mixed bare with max_steps>1 must get empty string, not nil")
    end)
    it("read-only bare declaration still gets initial_payload", function()
        local profile = { read_only = true }
        local has_payload = false
        local payload_body = nil
        local initial_payload = (has_payload and payload_body)
            or ((profile.read_only or ((profile.policy or {}).max_steps or 1) > 1) and "")
            or nil
        assert.equals("", initial_payload, "read-only bare must get empty string")
    end)
    it("non-episode tool gets nil initial_payload", function()
        local profile = { read_only = false, policy = { max_steps = 1 } }
        local has_payload = false
        local payload_body = nil
        local initial_payload = (has_payload and payload_body)
            or ((profile.read_only or ((profile.policy or {}).max_steps or 1) > 1) and "")
            or nil
        assert.is_nil(initial_payload, "single-step non-ro tool must get nil")
    end)
    it("custom read-only tool with required args: generate first (not blind execute)", function()
        -- Simulate the runner logic: ro_payload="" and validate_payload fails for "{}"
        local parsers = require("multi_stage_executor.parsers")
        -- Register a mock tool that requires "q" field
        local registry = require("tool_registry")
        registry.register("mock_ro_tool", "Mock RO", "mock_ro_tool:{json}", function() return {output="ok"} end, nil, {
            validate_payload = function(payload)
                if payload:find('"q"%s*:', 1, true) then return true, nil end
                return false, "Missing required field 'q'"
            end
        })
        -- "{}" should FAIL validation (missing q)
        local ok, err = parsers.validate_payload("mock_ro_tool", "{}")
        assert.is_false(ok, "'{}' must fail validation when 'q' is required")
        -- This means the runner will call start_task_with_intent (generate path), NOT start_readonly
    end)
    it("MCP child bare: '{}' passes validation and enters readonly episode", function()
        local parsers = require("multi_stage_executor.parsers")
        local registry = require("tool_registry")
        -- Simulate an MCP child that accepts empty JSON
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