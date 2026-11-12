-- Busted test: generic multi-stage routing.
local registry = require("tool_registry")
local router = require("agent.ms_router")

describe("MS Router", function()
    setup(function()
        registry.register("create_file", "create", "usage", function() return { output = "ok" } end)
        registry.register("read_file", "read", "usage", function() return { output = "ok" } end)
    end)

    local ctx, cfg, config
    before_each(function()
        ctx = {
            history = { A = {
                { role = "user", content = "TASK: create the config file" },
                { role = "user", content = "[SHELL] ls output noise" },
            } },
            config = { AGENTS = { A = { allowed_tools = { "create_file", "read_file" } } } },
        }
        function ctx:is_duplicate_command() return false end
        function ctx:add_message() end
        function ctx:add_executed_command() end
        cfg = { use_selective_multi_stage = true, multi_stage_tools = { "create_file" } }
        config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000, CHARS_PER_TOKEN = 3.5 } }
    end)

    it("routes create_file with payload to MS", function()
        local content = "I will create the config now.\n||| COMMAND |||\ncreate_file:a.txt\nhello world\n||| END_COMMAND |||"
        local r = router.route(content, "A", cfg, ctx, config, {}, 1)
        assert.is_not_nil(r)
        assert.equals("run", r.action)
    end)

    it("extracts file_path from first line", function()
        local content = "I will create the config now.\n||| COMMAND |||\ncreate_file:a.txt\nhello world\n||| END_COMMAND |||"
        local r = router.route(content, "A", cfg, ctx, config, {}, 1)
        assert.equals("a.txt", r.intent_params.file_path)
    end)

    it("preserves agent reasoning in task_desc", function()
        local content = "I will create the config now.\n||| COMMAND |||\ncreate_file:a.txt\nhello world\n||| END_COMMAND |||"
        local r = router.route(content, "A", cfg, ctx, config, {}, 1)
        assert.truthy(r.task_desc:find("I will create the config now.", 1, true))
    end)

    it("uses real task anchor not tool output noise", function()
        local content = "I will create the config now.\n||| COMMAND |||\ncreate_file:a.txt\nhello world\n||| END_COMMAND |||"
        local r = router.route(content, "A", cfg, ctx, config, {}, 1)
        assert.truthy(r.task_desc:find("TASK: create the config file", 1, true))
    end)

    it("does not route bare tool name (doc request)", function()
        local bare = "||| COMMAND |||\ncreate_file\n||| END_COMMAND |||"
        assert.is_nil(router.route(bare, "A", cfg, ctx, config, {}, 1))
    end)

    it("does not route non-MS tool", function()
        local other = "||| COMMAND |||\nread_file:a.txt\n||| END_COMMAND |||"
        assert.is_nil(router.route(other, "A", cfg, ctx, config, {}, 1))
    end)
end)