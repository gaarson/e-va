-- __tests__/test_syntax_guard_turn.lua
-- Busted: turn-level integration of the non-native tool-syntax guard.
--
-- Isolation contract: busted loads ALL test files into ONE Lua state before running
-- any test. Every package.loaded stub is therefore installed in before_each (run
-- phase) and fully restored in after_each. Modules that capture stubbed upvalues
-- (agent.turn, command_syntax) are dropped so the next consumer re-requires them
-- against the real dependencies.

local TC = '<tool_call>\n{"name":"shell","arguments":{"command":"ls"}}\n</tool_call>'

-- Everything we override + everything that must be re-required afterwards.
local STUBS = {
  "socket", "JSON", "logger", "status_server", "context_optimizer",
  "multi_stage_executor", "command_executor", "ui.command_parser", "ui",
  "utils", "agent.multi_stage", "agent.ms_router", "tool_registry", "llm_handler",
  "agent.turn", "command_syntax",
}

local saved, st

local function trim(s) return (tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")) end

local function install_stubs()
  saved = {}
  for _, n in ipairs(STUBS) do
    saved[n] = package.loaded[n]
    package.loaded[n] = nil
  end

  st = { llm = 0, ms = 0, flow = 0, exec = 0, saves = 0, replies = { TC } }
  local function put(n, m) package.loaded[n] = m end

  put("socket", { sleep = function() end, gettime = function() return 0 end })
  put("JSON", { encode = function() return "{}" end, decode = function() return {} end })
  put("logger", { info = function() end, warn = function() end, error = function() end })
  put("status_server", {
    add_log = function() end, update_status = function() end,
    poll = function() end, is_cancel_requested = function() return false end,
  })
  put("context_optimizer", { shrink_max_tokens = function() return 1024 end })
  put("multi_stage_executor", { new = function() return {} end })
  put("command_executor", { new = function()
    return { parse_command = function() return nil end, validate_command = function() return true end }
  end })
  put("ui.command_parser", { parse = function() return { action = "SKIP" } end, HELP_TEXT = "" })
  put("ui", {
    print_turn_header = function() end, print_ai_prompt = function() end,
    print_warning = function() end, print_error = function() end,
    print_fatal_block = function() end,
    printer = { line = function() end, retry_message = function() end },
    interrupt = { handle_interruption_with_capture = function() return nil end },
  })
  put("utils", {
    trim = trim,
    stream_token_printer = function() return function() end end,
    flush_stream_buffer = function() end,
  })
  put("agent.multi_stage", {
    run_multi_stage_loop = function() error("MS loop must not run in this test") end,
    recover_from_empty_response = function() return nil end,
  })
  put("agent.ms_router", {
    storage_content = function(c) return c or "" end,
    route = function()
    st.ms = st.ms + 1
    return nil
  end })
  put("tool_registry", {
    tools = { shell = { desc = "run shell", usage = "shell:ls" } },
    execute = function() st.exec = st.exec + 1; return { output = "ok" } end,
    get_manifest = function() return nil end,
    is_tool_allowed = function() return true end,
    get_detailed_tool_info = function(n) return "### Tool: `" .. n .. "`\nshell:ls" end,
    generate_tool_manifest = function() return "## TOOLCHAIN INTERFACE" end,
    get_command_syntax_reminder = function(_, name)
      return "### REQUIRED COMMAND SYNTAX\n||| COMMAND |||\n"
        .. tostring(name) .. ":args\n||| END_COMMAND |||"
    end,
  })
  put("llm_handler", { send_request = function()
    st.llm = st.llm + 1
    local r = st.replies[st.llm] or st.replies[#st.replies]
    return { choices = { { message = { content = r } } } }
  end })
end

local function restore_stubs()
  -- Iterate the list, NOT pairs(saved): nil-valued originals must be restored too.
  for _, n in ipairs(STUBS) do package.loaded[n] = saved[n] end
  saved, st = nil, nil
end

local AGENT_CFG = { model = "m", url = "u" }
local CONFIG = {
  LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 },
  AGENTS = { A = { allowed_tools = { "shell" } } },
  AGENT_DEFAULTS = { min_max_tokens = 1024 },
}

local function make_ctx()
  local ctx = {
    history = { A = { { role = "user", content = "TASK: list files" } } },
    syntax_retries = {},
    flow_config = { command_flow = { tool_syntax_guard = true, max_syntax_retries = 3 } },
    config = { AGENTS = { A = { allowed_tools = { "shell" } } } },
  }
  function ctx:sync_files() return {} end
  function ctx:clear_turn_requested_files() end
  function ctx:add_thought() end
  function ctx:build_context()
    return {
      messages = { { role = "system", content = "S" }, { role = "user", content = "TASK: list files" } },
      total_tokens = 10,
    }
  end
  function ctx:add_message(a, r, c, k)
    table.insert(self.history[a], { role = r, content = c, kind = k })
  end
  function ctx:process_turn_response()
    st.flow = st.flow + 1
    return { type = "CONVERSATION" }
  end
  return ctx
end

local function run(ctx, n)
  local turn = require("agent.turn")
  return turn.run_agent_turn("A", AGENT_CFG, n, ctx, CONFIG, function() st.saves = st.saves + 1 end)
end

local function assert_no_assistant(ctx)
  for _, m in ipairs(ctx.history.A) do
    assert.is_falsy(m.role == "assistant", "malformed reply must NOT be stored as assistant")
  end
end

describe("Syntax guard inside run_agent_turn", function()
  before_each(install_stubs)
  after_each(restore_stubs)

  it("discards the reply, injects registry instruction and returns AUTO_LOOP", function()
    st.replies = { TC }
    local ctx = make_ctx()
    local sig = run(ctx, 1)

    assert.equals("AUTO_LOOP", sig)
    assert.equals(0, st.ms, "MS router must not be reached")
    assert.equals(0, st.flow, "command flow must not be reached")
    assert.equals(0, st.exec, "no tool may execute")
    assert.equals(2, #ctx.history.A, "history = task + engine instruction")
    assert.equals("engine", ctx.history.A[2].kind)
    assert.is_truthy(ctx.history.A[2].content:find("||| COMMAND |||", 1, true))
    assert.is_truthy(ctx.history.A[2].content:find("shell", 1, true))
    assert_no_assistant(ctx)
    assert.is_true(st.saves >= 1, "save_state must be called")
    assert.equals(1, ctx.syntax_retries.A)
  end)

  it("escalates to ERROR after max_syntax_retries turns", function()
    st.replies = { TC }
    local ctx = make_ctx()

    assert.equals("AUTO_LOOP", run(ctx, 1))
    assert.equals("AUTO_LOOP", run(ctx, 2))
    assert.equals("ERROR", run(ctx, 3))
    assert.equals(3, ctx.syntax_retries.A)
    assert.equals(0, st.exec)
    assert_no_assistant(ctx)
  end)

  it("resets the streak once the model answers with acceptable syntax", function()
    st.replies = { TC, "Plain analysis, no tool needed here." }
    local ctx = make_ctx()

    assert.equals("AUTO_LOOP", run(ctx, 1))
    assert.equals(1, ctx.syntax_retries.A)

    local sig = run(ctx, 2)
    assert.is_nil(sig, "conversation returns nil")
    assert.equals(0, ctx.syntax_retries.A)
    assert.equals(1, st.flow, "acceptable reply must reach the command flow")
  end)

  it("blocks execution when a tool_call tag follows a valid command block", function()
    st.replies = { "||| COMMAND |||\nshell:ls\n||| END_COMMAND |||\n" .. TC }
    local ctx = make_ctx()
    local sig = run(ctx, 1)

    assert.equals("AUTO_LOOP", sig)
    assert.equals(0, st.ms)
    assert.equals(0, st.flow)
    assert.equals(0, st.exec, "polluted tail must prevent execution")
    assert_no_assistant(ctx)
  end)

  it("guard disabled -> legacy path reaches the command flow", function()
    st.replies = { TC }
    local ctx = make_ctx()
    ctx.flow_config.command_flow.tool_syntax_guard = false
    local sig = run(ctx, 1)
    assert.is_nil(sig)
    assert.equals(1, st.flow)
    assert.is_nil(ctx.syntax_retries.A, "disabled guard must not touch the counter")
  end)
  it("allows prose after a valid command without discarding", function()
    st.replies = { "Let me check.\n||| COMMAND |||\nshell:ls\n||| END_COMMAND |||\n(I avoided the old tool_call format this time)." }
    local ctx = make_ctx()
    local sig = run(ctx, 1)
    assert.is_nil(sig, "must reach conversation/executed path, NOT AUTO_LOOP")
    assert.is_true(st.flow >= 1, "must reach command flow")
    assert.equals(0, ctx.syntax_retries.A, "no retry counted")
  end)
end)