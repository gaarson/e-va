-- Busted: router builds episode_tools for mixed (mutating, max_steps>1) episodes.
local registry = require("tool_registry")
local router = require("agent.ms_router")
describe("MS Router mixed siblings", function()
    setup(function()
        registry.register("mcp_mr_click", "click element", "usage",
            function() return { output = "" } end, nil,
            { ms = { target = "none", dedup = "none", read_only = false, policy = { max_steps = 3 } } },
            false, { mcp_parent = "mcp_mr" })
        registry.register("mcp_mr_see", "screenshot", "usage",
            function() return { output = "" } end, nil,
            { ms = { target = "none", dedup = "none", read_only = true, policy = { max_steps = 3 } } },
            false, { mcp_parent = "mcp_mr" })
    end)
    local ctx, cfg, config
    before_each(function()
        ctx = {
            history = { A = { { role = "user", content = "TASK: click button" } } },
            config = { AGENTS = { A = { allowed_tools = { "mcp_mr_*" } } } },
        }
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        cfg = { use_selective_multi_stage = true, multi_stage_tools = { "mcp_mr_*" }, allowed_tools = { "mcp_mr_*" } }
        config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
    end)
    it("includes mutating + read-only siblings when max_steps>1", function()
        local content = "I will click the button.\n||| COMMAND |||\nmcp_mr_click:{\"sel\":\"#b\"}\n||| END_COMMAND |||"
        local r = router.route(content, "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        assert.equals("run", r.action)
        local tools = r.intent_params.episode_tools
        assert.is_not_nil(tools)
        local has_click, has_see = false, false
        for _, t in ipairs(tools) do
            if t == "mcp_mr_click" then has_click = true end
            if t == "mcp_mr_see" then has_see = true end
        end
        assert.is_true(has_click and has_see)
    end)
    it("does NOT include siblings for single-step non-read-only tool", function()
        -- Register a tool with max_steps=1 and read_only=false
        registry.register("mcp_mr_single", "single step", "usage",
            function() return { output = "" } end, nil,
            { ms = { target = "none", dedup = "none", read_only = false, policy = { max_steps = 1 } } },
            false, { mcp_parent = "mcp_mr" })
        local content = "I will do single.\n||| COMMAND |||\nmcp_mr_single:{\"x\":1}\n||| END_COMMAND |||"
        local r = router.route(content, "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        assert.equals("run", r.action)
        -- episode_tools should be nil because max_steps=1 and not read_only
        assert.is_nil(r.intent_params.episode_tools)
    end)
end)