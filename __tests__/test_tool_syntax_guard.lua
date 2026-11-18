-- Busted: non-native tool syntax must be rejected, reply discarded, registry docs re-injected.
local syntax = require("command_syntax")
local cmd_flow = require("context.command_flow")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
require("ui").configure("silent")

local function mkctx()
  local ctx = {
    history = {},
    syntax_retries = {},
    executed_commands = {},
    consecutive_recoveries = 0,
    circuit_breaker_state = {},
    knowledge_base = {},
    current_turn = 1,
    flow_config = { command_flow = {
      max_retries = 3, tool_syntax_guard = true, max_syntax_retries = 3,
      auto_squash_on_mutation = false, dedup_exceptions = { "shell*" },
    } },
    config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = { "shell", "patch", "create_file" } } } },
  }
  function ctx:add_message(a, r, c, k)
    self.history[a] = self.history[a] or {}
    table.insert(self.history[a], { role = r, content = c, kind = k })
  end
  return ctx
end

local function executor(cmd, valid)
  return {
    parse_command = function() return cmd, (cmd and nil or "No valid command block found.") end,
    validate_command = function() return valid ~= false, "nope" end,
  }
end

local TC = '<tool_call>\n{"name":"shell","arguments":{"command":"ls"}}\n</tool_call>'

describe("command_syntax.scan", function()
  it("detects <tool_call> without markers", function()
    local i = syntax.scan(TC)
    assert.is_not_nil(i)
    assert.equals("tool_call", i.dialect)
    assert.equals("shell", i.tool_name)
    assert.equals("no_markers", i.where)
  end)

  it("detects <function=NAME> dialect", function()
    local i = syntax.scan('<function=shell>{"command":"ls"}</function>')
    assert.is_not_nil(i)
    assert.equals("shell", i.tool_name)
  end)

  it("detects bare JSON call", function()
    assert.is_not_nil(syntax.scan('{"name":"shell","arguments":{"command":"ls"}}'))
  end)

  it("detects fenced JSON call", function()
    assert.is_not_nil(syntax.scan('```json\n{"name":"shell","arguments":{}}\n```'))
  end)

  it("detects harmony token", function()
    assert.is_not_nil(syntax.scan('to=functions.shell<|message|>{"command":"ls"}'))
  end)

  it("detects trailing call AFTER a valid command block", function()
    local raw = "reasoning\n||| COMMAND |||\nshell:ls\n||| END_COMMAND |||\n" .. TC
    local i = syntax.scan(raw)
    assert.is_not_nil(i)
    assert.equals("trailing", i.where)
  end)

  it("does NOT touch payload bytes inside markers", function()
    local raw = "||| COMMAND |||\ncreate_file:a.lua\nlocal s = '<tool_call>{\"name\":\"x\",\"arguments\":{}}</tool_call>'\n||| END_COMMAND |||"
    assert.is_nil(syntax.scan(raw))
  end)

  it("does NOT trigger on plain conversation", function()
    assert.is_nil(syntax.scan("I analysed the parser; the marker handling looks correct."))
  end)

  it("does NOT trigger on prose mention without a call structure", function()
    assert.is_nil(syntax.scan("Weak models emit <tool_call> instead of markers. We must reject that."))
  end)

  it("does NOT trigger on explanatory lua fence", function()
    assert.is_nil(syntax.scan("Example:\n```lua\nlocal s = '<tool_call>{\"name\":\"a\",\"arguments\":{}}</tool_call>'\n```\nThat is wrong."))
  end)

  it("does NOT trigger on a clean command", function()
    assert.is_nil(syntax.scan("||| COMMAND |||\nshell:ls\n||| END_COMMAND |||"))
  end)
  it("does NOT trigger on prose mentioning tool_call after a valid command", function()
    local raw = "||| COMMAND |||\nshell:ls\n||| END_COMMAND |||\nNote: I previously considered using tool_call format."
    assert.is_nil(syntax.scan(raw))
  end)
  it("does NOT trigger on parenthetical mentioning tool_call after a valid command", function()
    local raw = "||| COMMAND |||\nshell:ls\n||| END_COMMAND |||\n(earlier I tried <tool_call> but switched)"
    assert.is_nil(syntax.scan(raw))
  end)
  it("still catches a genuine second invocation after a valid command", function()
    local raw = "||| COMMAND |||\nshell:ls\n||| END_COMMAND |||\n" .. TC
    local i = syntax.scan(raw)
    assert.is_not_nil(i)
    assert.equals("trailing", i.where)
  end)
  it("does NOT trigger on no_markers prose with a lone tool_call tag and no payload", function()
    assert.is_nil(syntax.scan("I think <tool_call> is a weird tag"))
  end)
end)

describe("command_flow integration", function()
  it("discards the reply and returns RETRY with registry instruction", function()
    local ctx = mkctx()
    local res = cmd_flow.process_turn_response(ctx, "A", TC, executor(nil))
    assert.equals("RETRY", res.type)
    assert.is_true(res.syntax)
    assert.is_truthy(res.message:find("||| COMMAND |||", 1, true))
    assert.is_truthy(res.message:find("shell", 1, true))
    assert.is_truthy(res.message:find("INVALID TOOL SYNTAX", 1, true))
    for _, m in ipairs(ctx.history.A or {}) do
      assert.is_falsy(m.role == "assistant", "bad reply must NOT be stored")
      assert.is_falsy(tostring(m.content):find("<tool_call>", 1, true))
    end
  end)

  it("escalates to ERROR after max_syntax_retries", function()
    local ctx = mkctx()
    assert.equals("RETRY", cmd_flow.process_turn_response(ctx, "A", TC, executor(nil)).type)
    assert.equals("RETRY", cmd_flow.process_turn_response(ctx, "A", TC, executor(nil)).type)
    local r3 = cmd_flow.process_turn_response(ctx, "A", TC, executor(nil))
    assert.equals("ERROR", r3.type)
  end)

  it("2nd attempt carries the full manifest", function()
    local ctx = mkctx()
    cmd_flow.process_turn_response(ctx, "A", TC, executor(nil))
    local r2 = cmd_flow.process_turn_response(ctx, "A", TC, executor(nil))
    assert.is_truthy(r2.message:find("TOOLCHAIN INTERFACE", 1, true))
  end)

  it("resets the streak on a valid reply", function()
    local ctx = mkctx()
    cmd_flow.process_turn_response(ctx, "A", TC, executor(nil))
    assert.equals(1, ctx.syntax_retries.A)
    cmd_flow.process_turn_response(ctx, "A", "just talking", executor(nil))
    assert.equals(0, ctx.syntax_retries.A)
  end)

  it("trailing call blocks execution of the valid command", function()
    local ctx = mkctx()
    local executed = false
    local orig = registry.execute
    registry.execute = function() executed = true; return { output = "ok" } end
    local raw = "||| COMMAND |||\nshell:ls\n||| END_COMMAND |||\n" .. TC
    local res = cmd_flow.process_turn_response(ctx, "A", raw, executor("shell:ls"))
    registry.execute = orig
    assert.equals("RETRY", res.type)
    assert.is_false(executed, "command must NOT run when tail is polluted")
  end)

  it("guard disabled -> legacy conversation behaviour", function()
    local ctx = mkctx()
    ctx.flow_config.command_flow.tool_syntax_guard = false
    local res = cmd_flow.process_turn_response(ctx, "A", TC, executor(nil))
    assert.equals("CONVERSATION", res.type)
  end)
end)

describe("registry reminder", function()
  it("includes tool docs for a known tool", function()
    local txt = registry.get_command_syntax_reminder({ allowed_tools = { "shell" } }, "shell", false)
    assert.is_truthy(txt:find("||| COMMAND |||", 1, true))
    assert.is_truthy(txt:find("Tool: `shell`", 1, true))
  end)
  it("warns when tool is not allowed", function()
    local txt = registry.get_command_syntax_reminder({ allowed_tools = { "read_file" } }, "shell", false)
    assert.is_truthy(txt:find("NOT in your allowed_tools", 1, true))
  end)
end)