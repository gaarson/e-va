local manager = require("context.manager")
local ctx = { history={}, flow_config={ storage={max_history_messages=100, max_history_tokens=50000}, compression={max_tool_output_bytes=100} } }
-- Content must be > 100 chars for _dedup_file_contexts to process it (line 68 guard)
local old_block = '<file_context path="a.lua">' .. string.rep("x", 120) .. '</file_context>'
local new_block = '<file_context path="a.lua">' .. string.rep("y", 120) .. '</file_context>'
manager.add_message(ctx,"A","user", old_block)
manager.add_message(ctx,"A","user", new_block)
assert(ctx.history.A[1].content:find("x",1,true), "old message must NOT be rewritten on add")
manager.add_message(ctx,"A","user","[SHELL] "..string.rep("z",500))
assert(#ctx.history.A[3].content <= 120, "new tool output truncated at insert")
manager.compact(ctx,"A")
assert(not ctx.history.A[1].content:find(string.rep("x",10),1,true), "compact must dedup file contexts")
print("PASSED: test_msv2_append_only")