-- Busted: wildcard multi_stage_tools routing + [MS] tag + cache key.
local registry = require("tool_registry")
local router = require("agent.ms_router")
describe("MSV4 ms wildcard", function()
    setup(function()
        registry.register("fake_ms_tool", "d", "u", function() return { output = "ok" } end)
        registry.register("mcp_fakew", "[MCP]", "", function() return { output = "" } end, nil, nil, false,
            { is_mcp = true, mcp_commands = { { name = "probe", desc = "p" } } })
        registry.register("mcp_fakew_probe", "p", "u", function() return { output = "" } end, nil,
            { ms = { target = "none", dedup = "none", read_only = true, policy = { max_steps = 2 } } }, false, { mcp_parent = "mcp_fakew" })
    end)
    it("routes MCP child via prefix pattern", function()
        local ctx = {
            history = { A = { { role = "user", content = "TASK: x" } } },
            config = { AGENTS = { A = { allowed_tools = { "mcp_fakew_*" } } } }
        }
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "mcp_fakew_*" } }
        local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
        local r = router.route('||| COMMAND |||\nmcp_fakew_probe:{"q":1}\n||| END_COMMAND |||', "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        assert.equals("run", r.action)
    end)
    it("[MS] tag honors wildcard and cache key differs per MS config", function()
        registry.clear_manifest_cache()
        local m1 = registry.generate_tool_manifest({ "fake_ms_tool" }, { multi_stage_tools = { "fake_*" } })
        assert.is_truthy(m1:find("`fake_ms_tool` %[MS%]"))
        registry.clear_manifest_cache()
        local m2 = registry.generate_tool_manifest({ "fake_ms_tool" }, { multi_stage_tools = {} })
        assert.is_falsy(m2:find("`fake_ms_tool` %[MS%]"))
    end)
    it("exact name still works", function()
        local ctx = {
            history = { A = { { role = "user", content = "TASK: x" } } },
            config = { AGENTS = { A = { allowed_tools = { "fake_ms_tool" } } } }
        }
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "fake_ms_tool" } }
        local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
        local r = router.route('||| COMMAND |||\nfake_ms_tool:args\n||| END_COMMAND |||', "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        assert.equals("run", r.action)
    end)
    it("non-MS tool is not routed", function()
        local ctx = {
            history = { A = { { role = "user", content = "TASK: x" } } },
            config = { AGENTS = { A = { allowed_tools = { "fake_ms_tool" } } } }
        }
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        local cfg = { use_selective_multi_stage = true, multi_stage_tools = { "other_tool" } }
        local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
        local r = router.route('||| COMMAND |||\nfake_ms_tool:args\n||| END_COMMAND |||', "A", cfg, ctx, config, {}, 1)
        assert.is_nil(r)
    end)
end)