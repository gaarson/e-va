local multi_stage = require("multi_stage_executor")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = { MAX_CONTEXT=10000, RESERVED_OUTPUT=1000, SYSTEM_PROMPT_ESTIMATE=1000, CHARS_PER_TOKEN=3.5 }, CONTEXT_FLOW = {} })
describe("executor budget", function()
  local ctx, ex
  before_each(function()
    ctx = { config = { PROJECT_ROOT=".", AGENTS={ A={ allowed_tools={"shell"} } }, LIMITS={ MAX_CONTEXT=10000, RESERVED_OUTPUT=1000, SYSTEM_PROMPT_ESTIMATE=1000, CHARS_PER_TOKEN=3.5 } }, knowledge_base={}, thoughts={} }
    ex = multi_stage.new(ctx, "A", { max_iterations=5, budget_mode="fixed", max_tokens_per_task=10 })
    ex.intent = { TOOL="shell", raw="GOAL: t\nTOOL: shell" }; ex.intent_raw = ex.intent.raw
    ex.payload="echo"; ex.state = multi_stage.STATES.REVIEWING; ex.iteration=1
  end)
  it("account_usage adds tokens correctly", function()
    ex:account_usage(100, 50)
    assert.equals(150, ex.total_tokens_used)
  end)
  it("budget exhaustion sets done + unfinished + forced_approval", function()
    ex:account_usage(100, 50)
    local step = ex:feed_response("<REVIEW>\nVERDICT: REVISE\nCORRECTION: x\n</REVIEW>")
    assert.equals("done", step.stage)
    assert.is_true(step.unfinished, "budget exhaustion must set unfinished=true")
    assert.is_true(step.forced_approval, "budget exhaustion must set forced_approval=true")
  end)
end)