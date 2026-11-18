local manager = require("context.manager")
describe("context append-only file contexts", function()
  local ctx, old_block, new_block
  before_each(function()
    ctx = { history={}, flow_config={ storage={max_history_messages=100, max_history_tokens=50000}, compression={max_tool_output_bytes=100} } }
    -- Content must be > 100 chars for _dedup_file_contexts to process it (line 68 guard)
    old_block = '<file_context path="a.lua">' .. string.rep("x", 120) .. '</file_context>'
    new_block = '<file_context path="a.lua">' .. string.rep("y", 120) .. '</file_context>'
  end)
  it("old message is NOT rewritten on add", function()
    manager.add_message(ctx, "A", "user", old_block)
    manager.add_message(ctx, "A", "user", new_block)
    assert.is_truthy(ctx.history.A[1].content:find("x", 1, true), "old message must NOT be rewritten on add")
  end)
  it("new tool output is truncated at insert", function()
    manager.add_message(ctx, "A", "user", old_block)
    manager.add_message(ctx, "A", "user", new_block)
    manager.add_message(ctx, "A", "user", "[SHELL] " .. string.rep("z", 500))
    assert.is_true(#ctx.history.A[3].content <= 120, "new tool output truncated at insert")
  end)
  it("compact dedups file contexts", function()
    manager.add_message(ctx, "A", "user", old_block)
    manager.add_message(ctx, "A", "user", new_block)
    manager.compact(ctx, "A")
    assert.is_nil(ctx.history.A[1].content:find(string.rep("x", 10), 1, true), "compact must dedup file contexts")
  end)
end)
describe("dedup with code containing angle brackets", function()
  local ctx
  before_each(function()
    ctx = { history={}, flow_config={ storage={max_history_messages=100, max_history_tokens=50000}, compression={max_tool_output_bytes=100} } }
  end)
  it("compact removes stale file_context when content has < and >", function()
    -- Realistic code with comparison operators
    local old_code = "local x = a < b\nif x > 0 then print(x) end" .. string.rep("\n-- pad", 10)
    local new_code = "local y = c < d\nif y > 1 then print(y) end" .. string.rep("\n-- pad", 10)
    local old_block = '<file_context path="src/main.lua">' .. old_code .. '</file_context>'
    local new_block = '<file_context path="src/main.lua">' .. new_code .. '</file_context>'

    manager.add_message(ctx, "A", "user", old_block)
    manager.add_message(ctx, "A", "user", new_block)
    manager.compact(ctx, "A")

    -- After compact, the OLD block should be removed from message 1
    assert.is_nil(
      ctx.history.A[1].content:find("a < b", 1, true),
      "stale file_context with angle brackets must be removed by compact"
    )
  end)
end)
