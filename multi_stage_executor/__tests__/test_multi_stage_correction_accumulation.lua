local utils = require("utils")
local tool_registry = require("tool_registry")
require("tools").init(nil)
local multi_stage = require("multi_stage_executor")
local parsers = require("multi_stage_executor.parsers")
local function make_mock_ctx()
    return {
        config = {
            AGENTS = { test_agent = { name = "test_agent", allowed_tools = {"patch","create_file","shell","delegate_plan"} } },
            PROJECT_ROOT = ".",
            LIMITS = { CHARS_PER_TOKEN = 3.5, MAX_CONTEXT = 8000, RESERVED_OUTPUT = 2000, SYSTEM_PROMPT_ESTIMATE = 1000 }
        },
        knowledge_base = {},
        history = {},
        add_message = function(self, agent, role, content)
            if not self.history[agent] then self.history[agent] = {} end
            table.insert(self.history[agent], { role = role, content = content })
        end
    }
end
local function make_executor(overrides)
    overrides = overrides or {}
    local ctx = make_mock_ctx()
    local exec = multi_stage.new(ctx, "test_agent", {
        max_iterations = overrides.max_iterations or 10,
        max_tokens_per_task = overrides.max_tokens or 10000
    })
    exec.intent = { TOOL = "shell", raw = "GOAL: Test goal\nTOOL: shell" }
    exec.intent_raw = exec.intent.raw
    exec.payload = "echo hello"
    exec.last_result = "hello"
    exec.state = multi_stage.STATES.REVIEWING
    exec.iteration = overrides.iteration or 0
    return exec, ctx
end
-- ============================================================
-- _merge_correction: Structure and accumulation
-- ============================================================
describe("_merge_correction", function()
    it("appends a single REVISION block after first correction", function()
        local exec = make_executor()
        exec.intent_raw = "GOAL: Test goal\nTOOL: shell"
        local result = exec:_merge_correction("Fix the indentation.")
        assert.truthy(result:find("<REVISION iteration=", 1, true), "should contain REVISION tag")
        assert.truthy(result:find("Fix the indentation.", 1, true), "should contain correction text")
        -- Count REVISION blocks
        local count = 0
        for _ in result:gmatch("<REVISION ") do count = count + 1 end
        assert.equals(1, count, "exactly 1 REVISION block after first correction")
    end)
    it("lists all corrections individually when count <= 3", function()
        local exec = make_executor()
        exec.intent_raw = "GOAL: Test goal\nTOOL: shell"
        exec:_merge_correction("First fix.")
        exec.iteration = 1
        local result = exec:_merge_correction("Second fix.")
        assert.truthy(result:find("Correction #1", 1, true), "should label correction #1")
        assert.truthy(result:find("First fix.", 1, true), "correction #1 text present")
        assert.truthy(result:find("Correction #2", 1, true), "should label correction #2")
        assert.truthy(result:find("Second fix.", 1, true), "correction #2 text present")
    end)
    it("summarizes earlier corrections when count > 3", function()
        local exec = make_executor()
        exec.intent_raw = "GOAL: Test goal\nTOOL: shell"
        exec:_merge_correction("Fix A.")
        exec.iteration = 1
        exec:_merge_correction("Fix B.")
        exec.iteration = 2
        exec:_merge_correction("Fix C.")
        exec.iteration = 3
        local result = exec:_merge_correction("Fix D.")
        assert.truthy(result:find("Accumulated reviewer notes", 1, true), "should contain accumulated summary")
        assert.truthy(result:find("Correction #4 (latest)", 1, true), "should label latest correction")
        assert.truthy(result:find("Fix D.", 1, true), "latest correction text present")
    end)
    it("always produces exactly 1 REVISION block (replaces, not appends)", function()
        local exec = make_executor()
        exec.intent_raw = "GOAL: Test goal\nTOOL: shell"
        exec:_merge_correction("Fix 1.")
        exec.iteration = 1
        local result2 = exec:_merge_correction("Fix 2.")
        exec.iteration = 2
        local result3 = exec:_merge_correction("Fix 3.")
        -- Each call REPLACES intent_raw with original + 1 REVISION block
        local count = 0
        for _ in result3:gmatch("<REVISION ") do count = count + 1 end
        assert.equals(1, count, "exactly 1 REVISION block (old ones replaced)")
    end)
    it("intent_raw grows monotonically across corrections", function()
        local exec = make_executor()
        exec.intent_raw = "GOAL: Test goal\nTOOL: shell"
        local len_after_1 = #exec:_merge_correction("Fix 1.")
        exec.iteration = 1
        local len_after_2 = #exec:_merge_correction("Fix 2.")
        exec.iteration = 2
        local len_after_3 = #exec:_merge_correction("Fix 3.")
        exec.iteration = 3
        local len_after_4 = #exec:_merge_correction("Fix 4.")
        assert.is_true(len_after_1 < len_after_2, "intent_raw grows after 2nd correction")
        assert.is_true(len_after_2 < len_after_3, "intent_raw grows after 3rd correction")
        -- After 4th, summarization kicks in but still grows (summary + latest > 3 individual)
        assert.is_true(len_after_3 < len_after_4, "intent_raw still grows after 4th (summarized form)")
    end)
    it("handles very long correction text triggering summarize path", function()
        local exec = make_executor()
        exec.intent_raw = "GOAL: Test goal\nTOOL: shell"
        local long_correction = string.rep("This is a very detailed correction about the code structure. ", 20)
        assert.is_true(#long_correction > 500, "test correction should be > 500 chars")
        exec:_merge_correction(long_correction)
        exec.iteration = 1
        exec:_merge_correction("Short fix.")
        exec.iteration = 2
        exec:_merge_correction("Another short fix.")
        exec.iteration = 3
        local result = exec:_merge_correction("Final fix.")
        assert.truthy(result:find("Accumulated reviewer notes", 1, true), "should have summary")
    end)
    it("iteration tag uses current iteration value (0-indexed at first call)", function()
        local exec = make_executor({ iteration = 0 })
        exec.intent_raw = "GOAL: Test goal\nTOOL: shell"
        local result = exec:_merge_correction("Fix.")
        assert.truthy(result:find('iteration="0"', 1, true), "first correction should have iteration=0")
    end)
    it("preserves original GOAL and TOOL in intent_raw", function()
        local exec = make_executor()
        exec.intent_raw = "GOAL: Fix the parser\nTOOL: shell"
        local result = exec:_merge_correction("Use different approach.")
        assert.truthy(result:find("GOAL: Fix the parser", 1, true), "original GOAL preserved")
        assert.truthy(result:find("TOOL: shell", 1, true), "original TOOL preserved")
    end)
end)
-- ============================================================
-- get_accumulated_result
-- ============================================================
describe("get_accumulated_result", function()
    it("returns empty string when no executions and no last_result", function()
        local ctx = make_mock_ctx()
        local exec = multi_stage.new(ctx, "test_agent")
        exec:reset()
        local result = exec:get_accumulated_result()
        assert.equals("", result, "should return empty string")
    end)
    it("returns last_result when execution_results is empty but last_result is set", function()
        local ctx = make_mock_ctx()
        local exec = multi_stage.new(ctx, "test_agent")
        exec:reset()
        exec.last_result = "single result"
        local result = exec:get_accumulated_result()
        assert.equals("single result", result)
    end)
    it("concatenates multiple execution results with separator", function()
        local ctx = make_mock_ctx()
        local exec = multi_stage.new(ctx, "test_agent")
        exec:reset()
        exec.execution_results = { "result one", "result two", "result three" }
        local result = exec:get_accumulated_result()
        assert.truthy(result:find("result one", 1, true))
        assert.truthy(result:find("--- ITERATION BOUNDARY ---", 1, true))
        assert.truthy(result:find("result two", 1, true))
        assert.truthy(result:find("result three", 1, true))
        local sep_count = 0
        for _ in result:gmatch("--- ITERATION BOUNDARY ---") do sep_count = sep_count + 1 end
        assert.equals(2, sep_count, "should have exactly 2 separators for 3 results")
    end)
    it("BUG CHECK: failed execution results are included in accumulated output", function()
        local ctx = make_mock_ctx()
        local exec = multi_stage.new(ctx, "test_agent", { max_iterations = 5 })
        exec.intent = { TOOL = "shell", raw = "GOAL: test\nTOOL: shell" }
        exec.intent_raw = exec.intent.raw
        exec.payload = "bad command"
        exec.state = multi_stage.STATES.COMMAND_READY
        exec.iteration = 0
        -- Simulate a FAILED execution (contains [ERROR])
        local result1 = exec:feed_execution_result({ output = "[ERROR] command not found", signal = "EXECUTION_FAILED" })
        assert.equals("generate", result1.stage, "should retry on failure")
        -- Now simulate success
        exec.state = multi_stage.STATES.COMMAND_READY
        exec.iteration = 1
        local result2 = exec:feed_execution_result({ output = "success output", signal = "MUTATION_SUCCESS" })
        assert.equals("review", result2.stage, "should go to review on success")
        -- Check accumulated result
        local accumulated = exec:get_accumulated_result()
        -- BUG: The failed "[ERROR] command not found" is in the accumulated result
        assert.truthy(accumulated:find("[ERROR]", 1, true),
            "BUG CONFIRMED: failed execution output is included in get_accumulated_result")
        assert.truthy(accumulated:find("success output", 1, true), "successful output also present")
    end)
    it("single successful execution includes signal and output markers", function()
        local ctx = make_mock_ctx()
        local exec = multi_stage.new(ctx, "test_agent")
        exec.intent = { TOOL = "shell", raw = "GOAL: test\nTOOL: shell" }
        exec.intent_raw = exec.intent.raw
        exec.payload = "echo ok"
        exec.state = multi_stage.STATES.COMMAND_READY
        exec.iteration = 0
        exec:feed_execution_result({ output = "ok", signal = "MUTATION_SUCCESS" })
        local accumulated = exec:get_accumulated_result()
        assert.truthy(accumulated:find("MUTATION_SUCCESS", 1, true), "signal present")
        assert.truthy(accumulated:find("ok", 1, true), "output present")
    end)
end)
-- ============================================================
-- summarize_correction edge cases
-- ============================================================
describe("summarize_correction (parsers)", function()
    it("returns text as-is when <= 500 chars", function()
        local text = "Fix the bug on line 42."
        assert.equals(text, parsers.summarize_correction(text))
    end)
    it("truncates text > 500 chars to at most 503 chars", function()
        local text = string.rep("a", 600)
        local result = parsers.summarize_correction(text)
        assert.is_true(#result <= 503, "result should be <= 503 (500 + '...'), got " .. #result)
    end)
    it("finds sentence boundary for truncation when period exists after pos 480", function()
        -- Build: 479 chars + ". " + more text (total > 500)
        local prefix = string.rep("x", 479)
        local text = prefix .. ". The rest of the sentence continues here with more words."
        assert.is_true(#text > 500, "test text should be > 500 chars")
        local result = parsers.summarize_correction(text)
        -- Should end with "..." (plain string check)
        assert.is_true(result:sub(-3) == "...", "should end with '...'")
    end)
    it("finds first '. ' at or after position 480 (conservative truncation)", function()
        -- Period right at position 480: code truncates immediately there
        local prefix = string.rep("a", 479)
        local text = prefix .. ". first sentence ends here. " .. string.rep("c", 10) .. ". second sentence."
        assert.is_true(#text > 500, "test text should be > 500 chars")
        local result = parsers.summarize_correction(text)
        -- Truncates at the period (pos 480), so result is a's + '.' + '...'
        assert.is_true(result:sub(-3) == "...", "should end with ...")
        assert.falsy(result:find("first sentence", 1, true),
            "content after the period is truncated (conservative boundary)")
    end)
    it("uses first '. ' occurrence when multiple exist after pos 480", function()
        -- Two periods after pos 480: one at ~485, one at ~495
        local prefix = string.rep("a", 483)
        local text = prefix .. ". early. " .. string.rep("d", 10) .. ". late."
        assert.is_true(#text > 500, "test text should be > 500 chars")
        local result = parsers.summarize_correction(text)
        -- Should truncate at the FIRST '. ' (pos ~484), not the second
        assert.truthy(result:find("early", 1, true) == nil or #result < 500,
            "truncates before or at first period zone")
        assert.falsy(result:find("late", 1, true),
            "second period zone content is lost (first period used)")
    end)
    it("handles text with no periods at all (falls back to 497+...)", function()
        local text = string.rep("x", 600)
        local result = parsers.summarize_correction(text)
        assert.equals(500, #result, "should be exactly 500 chars (497 + '...')")
        assert.is_true(result:sub(-3) == "...", "should end with '...'")
    end)
    it("handles empty correction string", function()
        local result = parsers.summarize_correction("")
        assert.equals("", result, "empty string returns empty")
    end)
    it("trims whitespace before processing", function()
        local text = "  " .. string.rep("x", 510) .. "  "
        local result = parsers.summarize_correction(text)
        assert.is_true(#result <= 503, "trimmed and truncated")
    end)
    it("handles text exactly at 500 char boundary (no truncation)", function()
        local text = string.rep("a", 499) .. "."
        assert.equals(500, #text, "test text should be exactly 500 chars")
        local result = parsers.summarize_correction(text)
        assert.equals(text, result, "exactly 500 chars should NOT be truncated")
    end)
end)
-- ============================================================
-- Integration: full multi-iteration cycle with correction accumulation
-- ============================================================
describe("Integration: multi-iteration correction flow", function()
    it("4 iterations produce valid intent_raw with all corrections listed", function()
        local ctx = make_mock_ctx()
        local exec = multi_stage.new(ctx, "test_agent", { max_iterations = 10 })
        exec:start_task("Fix the parser bug", "Project uses Lua")
        -- Iteration 0: intent
        local step = exec:feed_response([[
<INTENT>
GOAL: Fix parser bug
TOOL: shell
PAYLOAD_HINT: Run test
SUCCESS_CRITERIA: Test passes
</INTENT>
]])
        assert.equals("generate", step.stage)
        -- Iteration 0: generate -> execute -> review (REVISE)
        step = exec:feed_response("echo hello")
        assert.equals("execute", step.stage)
        step = exec:feed_execution_result({ output = "hello" })
        assert.equals("review", step.stage)
        step = exec:feed_response([[
<REVIEW>
VERDICT: REVISE
CORRECTION: Use printf instead of echo.
</REVIEW>
]])
        assert.equals("generate", step.stage, "should regenerate after REVISE")
        -- Iteration 1: generate -> execute -> review (REVISE)
        step = exec:feed_response('printf "%s" hello')
        assert.equals("execute", step.stage)
        step = exec:feed_execution_result({ output = "hello" })
        assert.equals("review", step.stage)
        step = exec:feed_response([[
<REVIEW>
VERDICT: REVISE
CORRECTION: Add -n flag to suppress newline.
</REVIEW>
]])
        assert.equals("generate", step.stage)
        -- Iteration 2: generate -> execute -> review (REVISE)
        step = exec:feed_response('printf -n "%s" hello')
        assert.equals("execute", step.stage)
        step = exec:feed_execution_result({ output = "hello" })
        assert.equals("review", step.stage)
        step = exec:feed_response([[
<REVIEW>
VERDICT: REVISE
CORRECTION: Redirect output to file instead of stdout.
</REVIEW>
]])
        assert.equals("generate", step.stage)
        -- Iteration 3: generate -> execute -> review (APPROVE)
        step = exec:feed_response('printf -n "%s" hello > out.txt')
        assert.equals("execute", step.stage)
        step = exec:feed_execution_result({ output = "done" })
        assert.equals("review", step.stage)
        step = exec:feed_response([[
<REVIEW>
VERDICT: APPROVE
</REVIEW>
]])
        assert.equals("done", step.stage, "should complete after APPROVE")
        -- Verify corrections count
        assert.equals(3, #exec.corrections, "should have exactly 3 corrections")
        -- At the point of last revision (iteration 2), we had 3 corrections -> listed individually
        assert.truthy(exec.intent_raw:find("Correction #1", 1, true), "correction #1 labeled")
        assert.truthy(exec.intent_raw:find("Correction #2", 1, true), "correction #2 labeled")
        assert.truthy(exec.intent_raw:find("Correction #3", 1, true), "correction #3 labeled")
    end)
    it("5 iterations trigger summarization of earlier corrections", function()
        local ctx = make_mock_ctx()
        local exec = multi_stage.new(ctx, "test_agent", { max_iterations = 10 })
        exec:start_task("Fix bug", "")
        -- First get past intent
        local step = exec:feed_response([[
<INTENT>
GOAL: Fix bug
TOOL: shell
PAYLOAD_HINT: echo
SUCCESS_CRITERIA: works
</INTENT>
]])
        assert.equals("generate", step.stage)
        -- Helper to do one full iteration cycle
        local function do_iteration(correction_text)
            local s = exec:feed_response("echo test")
            assert.equals("execute", s.stage)
            s = exec:feed_execution_result({ output = "test" })
            assert.equals("review", s.stage)
            s = exec:feed_response(string.format([[
<REVIEW>
VERDICT: REVISE
CORRECTION: %s
</REVIEW>
]], correction_text))
            assert.equals("generate", s.stage, "should regenerate")
        end
        -- 5 REVISE iterations
        do_iteration("Fix A: use double quotes.")
        do_iteration("Fix B: add error handling.")
        do_iteration("Fix C: rename variable.")
        do_iteration("Fix D: add logging.")
        do_iteration("Fix E: final tweak.")
        -- After 5 corrections, the last _merge_correction should have summarized 1-4
        assert.equals(5, #exec.corrections, "should have 5 corrections")
        assert.truthy(exec.intent_raw:find("Accumulated reviewer notes", 1, true),
            "should contain accumulated summary after >3 corrections")
        assert.truthy(exec.intent_raw:find("Correction #5 (latest)", 1, true),
            "should label the 5th as latest")
    end)
end)
