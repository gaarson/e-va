local multi_stage = require("multi_stage_executor")
require("tools").init(nil)

local function make_mock_ctx()
    local ctx = {
        config = {
            PROJECT_ROOT = "/tmp/test_project",
            AGENTS = {
                test_agent = {
                    allowed_tools = {"patch", "create_file", "shell", "read_file"}
                }
            },
            CREATE_BACKUPS = false,
            LIMITS = { MAX_CONTEXT = 128000, RESERVED_OUTPUT = 4096, SYSTEM_PROMPT_ESTIMATE = 8000, CHARS_PER_TOKEN = 3.5 }
        },
        knowledge_base = {},
        file_states = {},
    }
    return ctx
end

describe("multi_stage_executor - False success after failed execution", function()
    it("APPROVE after failed exec at max_iterations must carry unfinished flag", function()
        local ctx = make_mock_ctx()
        local executor = multi_stage.new(ctx, "test_agent", { max_iterations = 1 })
        executor.intent = { TOOL = "patch", raw = "GOAL: test\nTOOL: patch" }
        executor.intent_raw = executor.intent.raw
        executor.payload = "src/main.c\n<<<<<<< SEARCH\nold\n=======\nnew\n>>>>>>> REPLACE"
        executor.file_path = "src/main.c"
        executor.state = multi_stage.STATES.COMMAND_READY
        executor.iteration = 1

        -- Step 1: failed execution at max_iterations → goes to review
        local step = executor:feed_execution_result({ output = "[PATCH FAILED]: No match found", signal = "FAILURE" })
        assert.equals(step.stage, "review", "failed exec at max iterations should go to review")

        -- Step 2: reviewer says APPROVE
        local review_response = [[
<REVIEW>
VERDICT: APPROVE
The patch looks correct despite the execution error.
</REVIEW>]]
        step = executor:feed_response(review_response)

        -- BUG: currently returns stage="done" WITHOUT unfinished flag
        -- This causes multi_stage.lua to emit "APPLIED TO DISK SUCCESSFULLY"
        assert.equals(step.stage, "done", "should be done after APPROVE")
        assert.is_true(step.unfinished == true,
            "MUST carry unfinished=true when last execution failed but reviewer approved anyway")
    end)

    it("APPROVE after successful exec must NOT carry unfinished flag", function()
        local ctx = make_mock_ctx()
        local executor = multi_stage.new(ctx, "test_agent", { max_iterations = 3 })
        executor.intent = { TOOL = "patch", raw = "GOAL: test\nTOOL: patch" }
        executor.intent_raw = executor.intent.raw
        executor.payload = "src/main.c\n<<<<<<< SEARCH\nold\n=======\nnew\n>>>>>>> REPLACE"
        executor.file_path = "src/main.c"
        executor.state = multi_stage.STATES.COMMAND_READY
        executor.iteration = 1

        -- Step 1: successful execution → goes to review
        local step = executor:feed_execution_result({ output = "[PATCH APPLIED] src/main.c", signal = "SUCCESS" })
        assert.equals(step.stage, "review", "successful exec should go to review")

        -- Step 2: reviewer says APPROVE
        local review_response = [[
<REVIEW>
VERDICT: APPROVE
All good.
</REVIEW>]]
        step = executor:feed_response(review_response)

        assert.equals(step.stage, "done", "should be done after APPROVE")
        assert.is_true(step.unfinished == nil or step.unfinished == false,
            "successful exec + APPROVE must NOT carry unfinished flag")
    end)
end)