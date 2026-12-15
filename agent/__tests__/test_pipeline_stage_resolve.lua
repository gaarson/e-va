-- [MSV11:resolve-agent] Table-driven lock on stage -> agent resolution (AUDIT.md A2).
--
-- WHY THIS FILE EXISTS: interactive (HITL) and pipe modes each carried their own
-- copy of the resolution chain. Editing one branch without the other made routing
-- differ between interactive and CI/pipe runs -- the worst class of defect, because
-- it looks correct in the terminal and silently misroutes in the pipeline. The two
-- branches now share M.resolve_target_agent, and this test pins every stage shape
-- so the precedence can never drift again.
--
-- NOTE ON EXPECTATIONS: every value below was derived from the ACTUAL chain in
-- agent/pipeline.lua, not from the audit's suggested table. One suggested case was
-- wrong and is corrected inline (see NON-STRING FIRST ELEMENT).

describe("Pipeline stage -> target agent resolution", function()

    -- Minimal mocks: resolve_target_agent is pure and touches neither, but
    -- requiring agent.pipeline pulls both modules in at load time.
    package.loaded["status_server"] = {
        poll = function() end,
        update_status = function(_) end,
    }
    package.loaded["ui"] = {
        colors = setmetatable({}, { __index = function() return "" end }),
        printer = setmetatable({}, { __index = function() return function() end end }),
        pipeline_ui = setmetatable({}, { __index = function() return function() end end }),
    }

    local pipeline
    setup(function()
        package.loaded["agent.pipeline"] = nil
        pipeline = require("agent.pipeline")
    end)

    it("exposes resolve_target_agent as a callable", function()
        assert.are_equal("function", type(pipeline.resolve_target_agent))
    end)

    describe("RESOLUTION TABLE", function()
        local cases = {
            { stage = { agent = "CODER" },                  want = "CODER",     desc = "stage.agent string" },
            { stage = { agents = { "CODER" } },             want = "CODER",     desc = "stage.agents table, string first" },
            { stage = { agents = "CODER" },                 want = "CODER",     desc = "stage.agents string" },
            { stage = {},                                   want = "ARCHITECT", desc = "empty stage -> default" },
            { stage = { agent = nil, agents = false },      want = "ARCHITECT", desc = "non-string agent and agents" },
            { stage = { agent = "X", agents = "Y" },        want = "X",         desc = "agent wins over agents (precedence)" },
            { stage = { agent = "X", agents = { "Y" } },    want = "X",         desc = "agent wins over agents table" },
            { stage = { agents = {} },                      want = "ARCHITECT", desc = "empty agents table -> default" },
            { stage = { agent = 123, agents = { "CODER" } }, want = "CODER",    desc = "numeric agent ignored, falls through" },
        }
        for _, c in ipairs(cases) do
            it(c.desc, function()
                assert.equals(c.want, pipeline.resolve_target_agent(c.stage))
            end)
        end
    end)

    describe("NON-STRING FIRST ELEMENT (corrects the audit's suggested case)", function()
        -- AUDIT.md proposed {agents={1,2}} -> '1'. That is WRONG. The chain requires
        -- type(stage.agents[1]) == "string"; a numeric first element fails it, and the
        -- following branch tests type(stage.agents) == "string", which a table also
        -- fails. The result is the default, NOT the coerced first element. Asserting
        -- '1' here would encode a behaviour the code never had.
        it("falls back to the default when the first element is a number", function()
            assert.equals("ARCHITECT", pipeline.resolve_target_agent({ agents = { 1, 2 } }))
        end)
        it("falls back to the default when the first element is boolean", function()
            assert.equals("ARCHITECT", pipeline.resolve_target_agent({ agents = { false, "CODER" } }))
        end)
        it("falls back to the default when the first element is a nested table", function()
            assert.equals("ARCHITECT", pipeline.resolve_target_agent({ agents = { { "CODER" } } }))
        end)
    end)

    describe("KNOWN QUIRK: empty-string agent name", function()
        -- SNAPSHOT OF CURRENT BEHAVIOUR, NOT A SPEC.
        -- type("") == "string", so an empty stage.agent wins the precedence chain and
        -- becomes the target agent. Downstream that indexes config.AGENTS[""] and gets
        -- nil. Unlikely in practice (configs name their agents), but it is a live trap
        -- for a typo'd or programmatically-built stage table. Locking it so a future
        -- hardening pass sees the anchor instead of rediscovering it.
        it("accepts an empty string as a valid agent name", function()
            assert.equals("", pipeline.resolve_target_agent({ agent = "", agents = "CODER" }))
        end)
    end)

    describe("PURE FUNCTION CONTRACT", function()
        it("does not mutate the stage table", function()
            local stage = { agent = "CODER", agents = { "OTHER" } }
            local before_agent, before_agents = stage.agent, stage.agents
            pipeline.resolve_target_agent(stage)
            assert.equals(before_agent, stage.agent)
            assert.equals(before_agents, stage.agents)
        end)
        it("is deterministic across repeated calls", function()
            local stage = { agents = { "CODER" } }
            assert.equals(pipeline.resolve_target_agent(stage), pipeline.resolve_target_agent(stage))
        end)
    end)
end)
