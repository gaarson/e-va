-- Busted: interruption signal must be honored; DISCARD must not drop history.
describe("interrupt signal", function()
  local llm_calls, config, _orig_utils
  setup(function()
    _orig_utils = package.loaded["utils"]
    local function stub(n, m) package.loaded[n] = m end
    stub("socket", { sleep = function() end, gettime = function() return 0 end })
    stub("JSON", { encode = function() return "{}" end, decode = function() return {} end })
    stub("logger", { info = function() end, warn = function() end, error = function() end, log_context = function() end, log_final_dump = function() end })
    stub("status_server", { add_log = function() end, update_status = function() end, poll = function() end, is_cancel_requested = function() return false end })
    stub("context_optimizer", { shrink_max_tokens = function() return 1024 end })
    stub("multi_stage_executor", { new = function() return {} end })
    stub("agent.multi_stage", { run_multi_stage_loop = function() return "AUTO_LOOP" end, recover_from_empty_response = function() return nil end })
    stub("tool_registry", { execute = function() return { output = "ok" } end })
    stub("command_executor", { new = function() return { parse_command = function() return nil end, validate_command = function() return true end } end })
    stub("ui", {
      print_turn_header = function() end, print_ai_prompt = function() end,
      print_warning = function() end, print_error = function() end, print_fatal_block = function() end,
      printer = { line = function() end, retry_message = function() end },
      interrupt = { handle_interruption_with_capture = function() return "use another approach" end },
    })
    stub("utils", {
      trim = function(s) return (tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")) end,
      stream_token_printer = function() return function() end end,
      flush_stream_buffer = function() end,
      utf8_safe_truncate = function(s, n) if not s then return nil end return s:sub(1, n) end,
    })
    stub("ui.command_parser", { parse = function(input) return { action = "MESSAGE", message = input } end, HELP_TEXT = "" })
    llm_calls = 0
    stub("llm_handler", { send_request = function()
      llm_calls = llm_calls + 1
      return { interrupted = true, choices = { { message = { content = "partial" } } } }
    end })
    config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 }, AGENTS = { A = {} }, AGENT_DEFAULTS = { min_max_tokens = 1024 } }
  end)
  teardown(function()
    if _orig_utils then package.loaded["utils"] = _orig_utils end
  end)
  local function make_ctx()
    local ctx = { history = { A = { { role = "user", content = "TASK: original" } } }, config = { AGENTS = { A = {} } } }
    function ctx:sync_files() return {} end
    function ctx:clear_turn_requested_files() end
    function ctx:build_context() return { messages = { { role = "system", content = "S" }, { role = "user", content = "TASK: original" } }, total_tokens = 10 } end
    function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
    function ctx:add_thought() end
    function ctx:drop_last_message(a) local h = self.history[a]; if #h > 0 then table.remove(h) return true end return false end
    function ctx:process_turn_response() return { type = "CONVERSATION" } end
    return ctx
  end
  it("correction path returns AUTO_LOOP and preserves history", function()
    local turn = require("agent.turn")
    local ctx = make_ctx()
    local saved = 0
    local sig = turn.run_agent_turn("A", { model = "m", url = "u" }, 1, ctx, config, function() saved = saved + 1 end)
    assert.equals("AUTO_LOOP", sig)
    assert.equals(2, #ctx.history.A)
    assert.equals("TASK: original", ctx.history.A[1].content)
    assert.is_true(saved >= 1, "save_state not called")
  end)
  it("DISCARD path preserves history and returns AUTO_LOOP", function()
    package.loaded["ui.command_parser"] = { parse = function() return { action = "DISCARD" } end, HELP_TEXT = "" }
    package.loaded["agent.turn"] = nil
    local turn2 = require("agent.turn")
    local ctx2 = make_ctx()
    local sig2 = turn2.run_agent_turn("A", { model = "m", url = "u" }, 1, ctx2, config, function() end)
    assert.equals("AUTO_LOOP", sig2)
    assert.equals(1, #ctx2.history.A)
    assert.equals("TASK: original", ctx2.history.A[1].content)
  end)
end)