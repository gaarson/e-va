-- Busted: CONTEXT_OVERFLOW recovery prunes oldest, preserves TASK anchor and newest messages.
local ms = require("agent.multi_stage")
require("ui").configure("silent")

describe("MSV6 recovery prune direction", function()
  it("_prune_oldest keeps TASK anchor", function()
    local h = { { role = "user", content = "TASK: original" }, { role = "user", content = "m2" }, { role = "assistant", content = "m3" } }
    assert.is_true(ms._prune_oldest(h))
    assert.equals("TASK: original", h[1].content)
    assert.equals("m3", h[2].content)
  end)

  it("_prune_oldest without anchor removes first", function()
    local h = { { role = "user", content = "a" }, { role = "user", content = "b" } }
    ms._prune_oldest(h)
    assert.equals("b", h[1].content)
  end)

  it("_prune_oldest on empty table returns false", function()
    local h = {}
    assert.is_false(ms._prune_oldest(h))
  end)

  it("overflow recovery preserves task and newest", function()
    local hist = { { role = "user", content = "TASK: original" } }
    for i = 2, 9 do hist[i] = { role = "user", content = "msg" .. i } end
    local ctx = { history = { A = hist } }
    function ctx:build_context() return { messages = { { role = "system", content = "S" } } } end
    local deps = {
      logger = { info = function() end, warn = function() end, error = function() end },
      utils = { trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        stream_token_printer = function() return function() end end, flush_stream_buffer = function() end },
      llm = { send_request = function() return nil, "still empty" end },
      context_optimizer = { shrink_max_tokens = function() return 1024 end },
    }
    local config = { AGENT_DEFAULTS = { min_max_tokens = 1024 },
      LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 }, CONTEXT_FLOW = {} }
    ms.recover_from_empty_response(ctx, "A", {}, config, {}, nil, {}, "CONTEXT_OVERFLOW", deps)
    assert.equals("TASK: original", ctx.history.A[1].content, "TASK anchor must survive")
    assert.equals("msg9", ctx.history.A[#ctx.history.A].content, "newest message must survive")
    assert.is_true(#ctx.history.A < 9, "some messages must be pruned")
  end)
end)