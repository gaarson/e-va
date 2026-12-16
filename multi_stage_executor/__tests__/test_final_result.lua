local multi_stage = require("multi_stage_executor")
local registry = require("tool_registry")
require("tools").init(nil)

-- ============================================================================
-- [MSV11:final-result] Separation between the LATEST execution result and the
-- ACCUMULATED blob of every iteration.
--
-- get_accumulated_result() joins every attempt with '--- ITERATION BOUNDARY ---'.
-- That full history is intentional on the ERROR/WARNING path in agent/finalize.lua
-- ("WARNING: N execution(s) already ran before the failure"), but on the SUCCESS
-- path it leaked broken intermediate diffs into the main agent's context even when
-- the final file was valid. get_final_result() returns only the latest attempt.
-- ============================================================================

-- Helper: create a mock context (mirrors test_multi_stage_executor.lua)
local function make_mock_ctx()
    local ctx = {
        config = {
            PROJECT_ROOT = "/tmp/test_project",
            AGENTS = {
                test_agent = {
                    allowed_tools = {"patch", "create_file", "shell", "read_file", "delegate_plan"}
                }
            },
            CREATE_BACKUPS = false
        },
        knowledge_base = {},
        file_states = {},
        squash_last_mutation = function(self, name) end,
        add_file = function(self, path, content)
            self.knowledge_base[path] = content
        end
    }
    return ctx
end

-- Helper: build an executor parked in COMMAND_READY so feed_execution_result()
-- accepts an execution result.
local function make_ready_executor()
    local ctx = make_mock_ctx()
    local executor = multi_stage.new(ctx, "test_agent")
    executor.intent = {
        GOAL             = "test",
        TOOL             = "patch",
        FILE_PATH        = "",
        PAYLOAD_HINT     = "",
        SUCCESS_CRITERIA = "",
        raw              = "GOAL: test\nTOOL: patch"
    }
    executor.intent_raw = executor.intent.raw
    executor.payload    = "<<<<<<< SEARCH\na\n=======\nb\n>>>>>>> REPLACE"
    executor.iteration  = 1
    executor.max_iterations = 3
    executor.state      = multi_stage.STATES.COMMAND_READY
    return executor
end

local BROKEN_MARKER = "FIRST_ATTEMPT_BROKEN_DIFF_MARKER"
local GOOD_MARKER   = "SECOND_ATTEMPT_GOOD_DIFF_MARKER"

describe("multi_stage_executor final vs accumulated result", function()

    it("get_final_result returns ONLY the latest execution result", function()
        local executor = make_ready_executor()

        -- Attempt 1: a failure-ish output (distinctive broken-diff text).
        executor:feed_execution_result({
            output = "\n[PATCH FAILED]: " .. BROKEN_MARKER .. "\n   --- END DEBUG ---",
            signal = "FAILURE"
        })

        -- feed_execution_result moved the state machine out of COMMAND_READY on the
        -- retry path; park it again so the second attempt can be ingested.
        executor.state = multi_stage.STATES.COMMAND_READY

        -- Attempt 2: the successful one.
        executor:feed_execution_result({
            output = "\n[SUCCESS]: Applied 1 patch block(s) to demo.lua.\n\n--- UNIFIED DIFF ---\n" .. GOOD_MARKER,
            signal = "MUTATION_SUCCESS"
        })

        local final = executor:get_final_result()

        assert.is_truthy(final)
        assert.is_true(type(final) == "string")
        assert.is_true(final:find(GOOD_MARKER, 1, true) ~= nil,
            "final result must contain the latest attempt's output")
        assert.is_true(final:find(BROKEN_MARKER, 1, true) == nil,
            "final result must NOT contain the earlier failed attempt's output")
        assert.is_true(final:find("--- ITERATION BOUNDARY ---", 1, true) == nil,
            "final result must NOT contain the iteration-boundary separator")
    end)

    it("get_accumulated_result STILL contains every attempt and the boundary", function()
        local executor = make_ready_executor()

        executor:feed_execution_result({
            output = "\n[PATCH FAILED]: " .. BROKEN_MARKER,
            signal = "FAILURE"
        })
        executor.state = multi_stage.STATES.COMMAND_READY
        executor:feed_execution_result({
            output = "\n[SUCCESS]: Applied 1 patch block(s) to demo.lua.\n" .. GOOD_MARKER,
            signal = "MUTATION_SUCCESS"
        })

        local acc = executor:get_accumulated_result()

        assert.is_truthy(acc)
        assert.is_true(acc:find(BROKEN_MARKER, 1, true) ~= nil,
            "accumulated result must keep the first attempt (error path needs full history)")
        assert.is_true(acc:find(GOOD_MARKER, 1, true) ~= nil,
            "accumulated result must keep the latest attempt")
        assert.is_true(acc:find("--- ITERATION BOUNDARY ---", 1, true) ~= nil,
            "accumulated result must keep the iteration-boundary separator")
    end)

    it("get_final_result on a fresh executor returns an empty string without erroring", function()
        local ctx = make_mock_ctx()
        local executor = multi_stage.new(ctx, "test_agent")

        local final = executor:get_final_result()

        assert.is_truthy(final)
        assert.are_equal("", final)
    end)

    it("get_final_result tracks the newest result as more attempts arrive", function()
        local executor = make_ready_executor()

        executor:feed_execution_result({ output = "ATTEMPT_ONE_TEXT", signal = "MUTATION_SUCCESS" })
        executor.state = multi_stage.STATES.COMMAND_READY
        executor:feed_execution_result({ output = "ATTEMPT_TWO_TEXT", signal = "MUTATION_SUCCESS" })
        executor.state = multi_stage.STATES.COMMAND_READY
        executor:feed_execution_result({ output = "ATTEMPT_THREE_TEXT", signal = "MUTATION_SUCCESS" })

        local final = executor:get_final_result()
        assert.is_true(final:find("ATTEMPT_THREE_TEXT", 1, true) ~= nil)
        assert.is_true(final:find("ATTEMPT_ONE_TEXT", 1, true) == nil)
        assert.is_true(final:find("ATTEMPT_TWO_TEXT", 1, true) == nil)

        local acc = executor:get_accumulated_result()
        assert.is_true(acc:find("ATTEMPT_ONE_TEXT", 1, true) ~= nil)
        assert.is_true(acc:find("ATTEMPT_THREE_TEXT", 1, true) ~= nil)
    end)

    it("registry exposes the patch manifest without an enrich_result hook", function()
        -- Guard: injecting full post-patch file content into the multi-stage result was a
        -- deliberate prior design decision and must not come back under any name.
        local tool = registry.tools["patch"]
        assert.is_truthy(tool)
        assert.is_nil(tool.manifest.enrich_result)
    end)
end)