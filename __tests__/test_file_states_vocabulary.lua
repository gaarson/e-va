-- Busted: mutations are visible to handoff memo, changes summary and completion report.
local registry = require("tool_registry")
local handoff = require("context.handoff")
local builder = require("context.builder")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {}, CREATE_BACKUPS = false })

local function tmpctx()
  local dir = os.tmpname(); os.remove(dir); os.execute("mkdir -p '" .. dir .. "'")
  local ctx = { config = { PROJECT_ROOT = dir, CREATE_BACKUPS = false, HANDOFF = {}, AGENTS = { A = { allowed_tools = { "*" } } } },
    knowledge_base = {}, file_states = {}, pinned_files = {}, last_actions = {}, execution_plan = {},
    recent_tool_outputs = {}, current_task_index = 1,
    flow_config = { token_estimation = { chars_per_token = 3.5 } } }
  function ctx:add_file(p, c) self.knowledge_base[p] = c; self.file_states[p] = "READ" end
  function ctx:pin_file(p) self.pinned_files[p] = true end
  function ctx:squash_last_mutation() end
  function ctx:estimate_tokens(t) return math.ceil(#tostring(t or "") / 3.5) end
  function ctx:add_tool_output() end
  return ctx, dir
end

describe("MSV6 file_states vocabulary", function()
  it("create_file sets CREATED; patch sets MODIFIED", function()
    local ctx, dir = tmpctx()
    registry.execute("create_file:new.lua\nlocal x = 1\n", ctx, "A")
    assert.equals("CREATED", ctx.file_states["new.lua"])
    registry.execute("patch:new.lua\n<<<<<<< SEARCH\nlocal x = 1\n=======\nlocal x = 2\n>>>>>>> REPLACE", ctx, "A")
    assert.equals("MODIFIED", ctx.file_states["new.lua"])
    os.execute("rm -rf '" .. dir .. "'")
  end)

  it("handoff memo lists modified files", function()
    local ctx, dir = tmpctx()
    ctx.file_states["a.lua"] = "MODIFIED"; ctx.file_states["b.lua"] = "CREATED"
    local memo = handoff.generate_handoff_memo(ctx, "A", {})
    assert.is_truthy(memo:find("<files_modified>", 1, true))
    assert.is_truthy(memo:find("a.lua", 1, true))
    assert.is_truthy(memo:find("b.lua", 1, true))
    os.execute("rm -rf '" .. dir .. "'")
  end)

  it("changes summary includes MODIFIED/CREATED", function()
    local ctx, dir = tmpctx()
    ctx.file_states["a.lua"] = "MODIFIED"
    assert.is_truthy(builder.get_changes_summary(ctx):find("a.lua", 1, true))
    os.execute("rm -rf '" .. dir .. "'")
  end)

  it("task_complete completion report lists files", function()
    local ctx, dir = tmpctx()
    ctx.execution_plan = { { file = "a.lua", instruction = "x" } }
    ctx.current_task_index = 1
    ctx.file_states["a.lua"] = "MODIFIED"
    local res = registry.execute("task_complete", ctx, "A")
    assert.equals("PIPELINE_NEXT_STAGE", res.signal)
    assert.is_truthy(res.output:find("Files modified", 1, true))
    assert.is_truthy(res.output:find("a.lua (MODIFIED)", 1, true))
    os.execute("rm -rf '" .. dir .. "'")
  end)
end)