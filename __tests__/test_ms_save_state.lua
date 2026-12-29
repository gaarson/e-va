-- Busted: save_state must be called after a multi-stage episode completes.
describe("ms save state", function()
  local loop_calls, _orig_utils
  setup(function()
    _orig_utils = package.loaded["utils"]
    local function stub(n, m) package.loaded[n] = m end
    stub("socket", { sleep = function() end, gettime = function() return 0 end })
    stub("JSON", { encode = function() return "{}" end, decode = function() return {} end })
    stub("logger", { info = function() end, warn = function() end, error = function() end })
    stub("status_server", { add_log = function() end, update_status = function() end, poll = function() end, is_cancel_requested = function() return false end })
    stub("context_optimizer", { shrink_max_tokens = function() return 1024 end })
    stub("multi_stage_executor", { new = function() return {} end })
    stub("tool_registry", { execute = function() return { output = "ok" } end })
    stub("command_executor", { new = function() return { parse_command = function() return nil end, validate_command = function() return true end } end })
    stub("ui.command_parser", { parse = function() return { action = "SKIP" } end, HELP_TEXT = "" })
    stub("ui", { print_turn_header = function() end, print_ai_prompt = function() end, print_warning = function() end,
      print_error = function() end, print_fatal_block = function() end, printer = { line = function() end, retry_message = function() end },
      interrupt = { handle_interruption_with_capture = function() return nil end } })
    stub("utils", { trim = function(s) return (tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")) end,
      stream_token_printer = function() return function() end end, flush_stream_buffer = function() end,
      utf8_safe_truncate = function(s, n) if not s then return nil end return s:sub(1, n) end })
    stub("llm_handler", { send_request = function()
      return { choices = { { message = { content = "||| COMMAND |||\npatch:a.lua\nx\n||| END_COMMAND |||" } } }, full_text = "", full_reason = "" }
    end })
    loop_calls = 0
    stub("agent.multi_stage", {
      recover_from_empty_response = function() return nil, nil, nil end,
      run_multi_stage_loop = function()
        loop_calls = loop_calls + 1
        return "AUTO_LOOP"
      end,
    })
    stub("agent.ms_router", {
      storage_content = function(c) return c or "" end,
      route = function(c)
      if c:find("patch:", 1, true) then return { action = "run", multi_exec = {}, task_desc = "t", label = "L", intent_params = {} } end
      return nil
    end })
  end)
  teardown(function()
    if _orig_utils then package.loaded["utils"] = _orig_utils end
  end)
  it("save_state is called after MS episode completes", function()
    local turn = require("agent.turn")
    local ctx = { history = { A = { { role = "user", content = "TASK: x" } } }, config = { AGENTS = { A = {} } } }
    function ctx:sync_files() return {} end
    function ctx:clear_turn_requested_files() end
    function ctx:build_context() return { messages = { { role = "system", content = "S" } }, total_tokens = 10 } end
    function ctx:add_message() end
    function ctx:add_thought() end
    local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 }, AGENTS = { A = {} }, AGENT_DEFAULTS = { min_max_tokens = 1024 } }
    local saved_calls = 0
    local sig = turn.run_agent_turn("A", { model = "m", url = "u" }, 1, ctx, config, function() saved_calls = saved_calls + 1 end)
    assert.equals("AUTO_LOOP", sig)
    assert.equals(1, loop_calls, "MS loop must run once")
    assert.is_true(saved_calls >= 1, "save_state must run after MS episode")
  end)
end)