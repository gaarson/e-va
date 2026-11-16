local multi_stage = require("multi_stage_executor")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = { MAX_CONTEXT=10000, RESERVED_OUTPUT=1000, SYSTEM_PROMPT_ESTIMATE=1000, CHARS_PER_TOKEN=3.5 }, CONTEXT_FLOW = {} })
local ctx = { config = { PROJECT_ROOT=".", AGENTS={ A={ allowed_tools={"shell"} } }, LIMITS={ MAX_CONTEXT=10000, RESERVED_OUTPUT=1000, SYSTEM_PROMPT_ESTIMATE=1000, CHARS_PER_TOKEN=3.5 } }, knowledge_base={}, thoughts={} }
local ex = multi_stage.new(ctx, "A", { max_iterations=5, budget_mode="fixed", max_tokens_per_task=10 })
ex.intent = { TOOL="shell", raw="GOAL: t\nTOOL: shell" }; ex.intent_raw = ex.intent.raw
ex.payload="echo"; ex.state = multi_stage.STATES.REVIEWING; ex.iteration=1
ex:account_usage(100, 50)
assert(ex.total_tokens_used == 150, "account_usage should add tokens")
local step = ex:feed_response("<REVIEW>\nVERDICT: REVISE\nCORRECTION: x\n</REVIEW>")
assert(step.stage == "done", "should be done stage")
assert(step.unfinished == true, "budget exhaustion must set unfinished=true")
assert(step.forced_approval == true, "budget exhaustion must set forced_approval=true")
print("PASSED: test_msv2_budget")