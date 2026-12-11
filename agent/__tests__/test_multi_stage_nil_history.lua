-- agent/__tests__/test_multi_stage_nil_history.lua
--
-- Covers the detached-history bug that agent/multi_stage.lua used to carry:
--
--     local history = ctx.history[agent_name] or {}
--     local checkpoint = #history
--
-- When ctx.history[agent_name] was nil, `history` became a THROWAWAY table that
-- was never written back into ctx.history. Two consequences:
--   * `checkpoint` was frozen at 0, so the "truncate to checkpoint" contract
--     documented in agent/stage_call.lua operated on an orphan;
--   * anything appended to the agent's real history mid-episode survived the
--     rollback in agent/finalize.lua instead of being discarded.
--
-- WHY THIS FILE EXISTS SEPARATELY: the sibling spec
-- (test_multi_stage_history_integrity.lua) pre-populates ctx.history.test_agent,
-- so `or {}` never fires there and it CANNOT catch a regression of this bug.
-- These specs start from a NIL history and inject a mid-loop append, which is
-- the only arrangement where the fixed and buggy versions differ observably.

local multi_stage = require("agent.multi_stage")

local function make_mock_llm(responses)
    local M = { calls = {}, call_count = 0 }
    local idx = 1
    function M.send_request(_, messages, _)
        M.call_count = M.call_count + 1
        table.insert(M.calls, { n_msgs = #messages })
        local r = responses[idx] or "DEFAULT"
        idx = idx + 1
        return { choices = { [1] = { message = { content = r } } } }, nil
    end
    return M
end

-- ctx whose history for the agent is deliberately ABSENT until something
-- materialises it. add_message mirrors context_flow's lazy-create semantics.
local function make_bare_ctx()
    local ctx = {
        history = {},
        file_tree = "tree",
        config = {
            PROJECT_ROOT = "/tmp/test_nil_history",
            AGENTS = { test_agent = {} },
            LIMITS = { MAX_CONTEXT = 128000, RESERVED_OUTPUT = 4096, SYSTEM_PROMPT_ESTIMATE = 2048, CHARS_PER_TOKEN = 3.5 },
        },
    }
    function ctx:build_context(agent_name, _, _)
        local h = self.history[agent_name] or {}
        local msgs = { { role = "system", content = "[SYS]" } }
        for i, m in ipairs(h) do table.insert(msgs, { role = m.role, content = m.content }) end
        return { messages = msgs }
    end
    function ctx:add_message(agent_name, role, content)
        self.history[agent_name] = self.history[agent_name] or {}
        table.insert(self.history[agent_name], { role = role, content = content })
    end
    return ctx
end

local function make_deps(mock_llm)
    return {
        logger = { info = function() end, warn = function() end, error = function() end },
        utils = {
            trim = function(s) if not s then return "" end return s:gsub("^%s*(.-)%s*$", "%1") end,
            sanitize_for_json = function(s) return s or "" end,
            stream_token_printer = function() return {} end,
            flush_stream_buffer = function() end,
        },
        llm = mock_llm,
        registry = { execute = function(cmd) return { output = "[OK] " .. cmd, signal = "SUCCESS" } end },
        context_optimizer = { shrink_max_tokens = function() return 1024 end },
        optimizer = { generate_continuation_prompt = function() return nil end },
    }
end

-- Executor that appends to the agent's REAL history mid-episode. This is the
-- probe: with the fix, ep.history aliases ctx.history[agent_name], so the
-- rollback discards the noise. Without it, ep.history is an orphan and the
-- noise survives alongside the summary.
local function make_noisy_executor(ctx, agent_name)
    local M = { intent = { TOOL = "patch", GOAL = "g" }, save_state_calls = 0 }
    function M:start_task(task, _)
        return { stage = "intent", prompt = "[INTENT] " .. task }
    end
    function M:feed_response(content)
        if content:find("INTENT") then
            return { stage = "generate", prompt = "[GEN] make patch" }
        elseif content:find("GEN") then
            return { stage = "execute", tool = "patch", payload = "f.lua\nS/R block" }
        elseif content:find("REVIEW_OK") then
            return { stage = "done", result = "[PATCH OK] applied", iterations = 1 }
        end
        return { stage = "error", message = "unexpected" }
    end
    function M:feed_execution_result(_)
        ctx:add_message(agent_name, "user", "MIDLOOP_NOISE")
        return { stage = "review", prompt = "[REVIEW] check result" }
    end
    function M:save_state() self.save_state_calls = self.save_state_calls + 1 end
    return M
end

local config = {
    PROJECT_ROOT = "/tmp/test_nil_history",
    AGENTS = { test_agent = {} },
    LIMITS = { MAX_CONTEXT = 128000, RESERVED_OUTPUT = 4096, SYSTEM_PROMPT_ESTIMATE = 2048, CHARS_PER_TOKEN = 3.5 },
    AGENT_DEFAULTS = { min_max_tokens = 1024 },
}

describe("Multi-stage with a nil starting history", function()
    it("materialises ctx.history[agent_name] instead of aliasing a throwaway table", function()
        local ctx = make_bare_ctx()
        assert.is_nil(ctx.history.test_agent, "precondition: history must start absent")

        local deps = make_deps(make_mock_llm({ "INTENT_RESP", "GEN_RESP", "REVIEW_OK" }))
        local executor = make_noisy_executor(ctx, "test_agent")

        local result = multi_stage.run_multi_stage_loop(
            executor, "test_agent", {}, "do the task", "TEST",
            false, nil, ctx, config, deps
        )

        assert.are.equal("AUTO_LOOP", result)
        assert.is_truthy(ctx.history.test_agent,
            "the loop must write history back into ctx.history, not into an orphan")
    end)

    it("rolls a mid-loop append back to the checkpoint (discriminates the bug)", function()
        local ctx = make_bare_ctx()
        local deps = make_deps(make_mock_llm({ "INTENT_RESP", "GEN_RESP", "REVIEW_OK" }))
        local executor = make_noisy_executor(ctx, "test_agent")

        multi_stage.run_multi_stage_loop(
            executor, "test_agent", {}, "do the task", "TEST",
            false, nil, ctx, config, deps
        )

        local h = ctx.history.test_agent or {}
        -- Exactly ONE message may survive: the episode summary. The mid-loop
        -- noise must have been truncated away by the checkpoint rollback.
        assert.are.equal(1, #h,
            string.format("expected only the summary to survive rollback, got %d message(s)", #h))
        assert.are.equal("system", h[1].role)
        assert.is_truthy(h[1].content:find("[MULTI-STAGE RESULT]", 1, true),
            "the surviving message must be the episode summary")
        for _, m in ipairs(h) do
            assert.is_nil(tostring(m.content):find("MIDLOOP_NOISE", 1, true),
                "mid-loop noise escaped the checkpoint rollback")
        end
    end)

    it("clean run from nil history leaves exactly the summary", function()
        local ctx = make_bare_ctx()
        local deps = make_deps(make_mock_llm({ "INTENT_RESP", "GEN_RESP", "REVIEW_OK" }))
        local executor = { intent = { TOOL = "patch", GOAL = "g" }, save_state_calls = 0 }
        function executor:start_task(task, _)
            return { stage = "intent", prompt = "[INTENT] " .. task }
        end
        function executor:feed_response(content)
            if content:find("INTENT") then
                return { stage = "generate", prompt = "[GEN] make patch" }
            elseif content:find("GEN") then
                return { stage = "execute", tool = "patch", payload = "f.lua\nS/R block" }
            elseif content:find("REVIEW_OK") then
                return { stage = "done", result = "[PATCH OK] applied", iterations = 1 }
            end
            return { stage = "error", message = "unexpected" }
        end
        function executor:feed_execution_result(_)
            return { stage = "review", prompt = "[REVIEW] check result" }
        end
        function executor:save_state() self.save_state_calls = self.save_state_calls + 1 end

        local result = multi_stage.run_multi_stage_loop(
            executor, "test_agent", {}, "do the task", "TEST",
            false, nil, ctx, config, deps
        )

        assert.are.equal("AUTO_LOOP", result)
        local h = ctx.history.test_agent or {}
        assert.are.equal(1, #h, "a clean episode must leave exactly one summary message")
        assert.is_truthy(h[1].content:find("[MULTI-STAGE RESULT]", 1, true))
    end)
end)