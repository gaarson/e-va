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
    -- Index 1 (task message) is protected: old content must survive
    assert.is_truthy(ctx.history.A[1].content:find(string.rep("x", 10), 1, true), "index 1 must be preserved by compact")
    -- Index 2 keeps its own (newer) content
    assert.is_truthy(ctx.history.A[2].content:find(string.rep("y", 10), 1, true), "index 2 must retain new content")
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

    -- Index 1 (task message) is protected: old content must survive
    assert.is_truthy(
      ctx.history.A[1].content:find("a < b", 1, true),
      "index 1 must be preserved even with angle brackets in content"
    )
    -- Index 2 keeps its own (newer) content
    assert.is_truthy(
      ctx.history.A[2].content:find("c < d", 1, true),
      "index 2 must retain new content"
    )
  end)
end)
describe("task message protection", function()
  local ctx
  before_each(function()
    ctx = { history={}, flow_config={ storage={max_history_messages=100, max_history_tokens=50000}, compression={max_tool_output_bytes=100} } }
  end)
  it("task file_context survives compact when same path reappears later", function()
    local task_content = "ORIGINAL_TASK_CONTENT" .. string.rep("p", 100)
    local later_content = "UPDATED_LATER_CONTENT" .. string.rep("q", 100)
    local task_block = '<file_context path="target.lua">' .. task_content .. '</file_context>'
    local later_block = '<file_context path="target.lua">' .. later_content .. '</file_context>'
    manager.add_message(ctx, "A", "user", task_block)
    manager.add_message(ctx, "A", "user", later_block)
    manager.compact(ctx, "A")
    assert.is_truthy(
      ctx.history.A[1].content:find("ORIGINAL_TASK_CONTENT", 1, true),
      "task file_context must survive compact"
    )
  end)
  it("multiple file_context blocks in task all survive", function()
    local block_a_old = '<file_context path="a.lua">' .. string.rep("AAAA", 30) .. '</file_context>'
    local block_b_old = '<file_context path="b.lua">' .. string.rep("BBBB", 30) .. '</file_context>'
    local task_msg = block_a_old .. "\n" .. block_b_old
    local block_a_new = '<file_context path="a.lua">' .. string.rep("CCCC", 30) .. '</file_context>'
    local block_b_new = '<file_context path="b.lua">' .. string.rep("DDDD", 30) .. '</file_context>'
    local later_msg = block_a_new .. "\n" .. block_b_new
    manager.add_message(ctx, "A", "user", task_msg)
    manager.add_message(ctx, "A", "user", later_msg)
    manager.compact(ctx, "A")
    assert.is_truthy(
      ctx.history.A[1].content:find(string.rep("AAAA", 10), 1, true),
      "task block a.lua must survive compact"
    )
    assert.is_truthy(
      ctx.history.A[1].content:find(string.rep("BBBB", 10), 1, true),
      "task block b.lua must survive compact"
    )
  end)
  it("dedup still removes stale blocks from non-task messages", function()
    local task_block = '<file_context path="x.lua">' .. "TASK_X" .. string.rep("t", 100) .. '</file_context>'
    local old_block = '<file_context path="x.lua">' .. "OLD_X" .. string.rep("o", 100) .. '</file_context>'
    local new_block = '<file_context path="x.lua">' .. "NEW_X" .. string.rep("n", 100) .. '</file_context>'
    manager.add_message(ctx, "A", "user", task_block)
    manager.add_message(ctx, "A", "user", old_block)
    manager.add_message(ctx, "A", "user", new_block)
    manager.compact(ctx, "A")
    -- Index 2 (non-task) should have its stale block removed
    assert.is_nil(
      ctx.history.A[2].content:find("OLD_X", 1, true),
      "stale block in non-task message must be removed by compact"
    )
    -- Index 1 (task) must still contain its content
    assert.is_truthy(
      ctx.history.A[1].content:find("TASK_X", 1, true),
      "task message must be preserved"
    )
  end)
end)