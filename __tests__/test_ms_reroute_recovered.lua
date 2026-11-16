-- Standalone: recovered content is re-routed through MS with the recovered prefix.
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
  stream_token_printer = function() return function() end end, flush_stream_buffer = function() end })
stub("llm_handler", { send_request = function()
  return { choices = { { message = { content = "" } } }, full_text = "", full_reason = "" }
end })
local recovered_prefix = { { role = "system", content = "RECOVERED" } }
local loop_calls = 0
local loop_prefix = nil
stub("agent.multi_stage", {
  recover_from_empty_response = function() return "||| COMMAND |||\npatch:a.lua\nx\n||| END_COMMAND |||", recovered_prefix, nil end,
  run_multi_stage_loop = function(_, _, _, _, _, _, _, _, _, _, prefix)
    loop_calls = loop_calls + 1; loop_prefix = prefix; return "AUTO_LOOP"
  end,
})
stub("agent.ms_router", { route = function(c)
  if c:find("patch:", 1, true) then return { action = "run", multi_exec = {}, task_desc = "t", label = "L", intent_params = {} } end
  return nil
end })
local turn = require("agent.turn")
local ctx = { history = { A = { { role = "user", content = "TASK: x" } } }, config = { AGENTS = { A = {} } } }
function ctx:sync_files() return {} end
function ctx:clear_turn_requested_files() end
function ctx:build_context() return { messages = { { role = "system", content = "S" } }, total_tokens = 10 } end
function ctx:add_message() end
function ctx:add_thought() end
local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 }, AGENTS = { A = {} }, AGENT_DEFAULTS = { min_max_tokens = 1024 } }
local sig = turn.run_agent_turn("A", { model = "m", url = "u" }, 1, ctx, config, function() end)
assert(sig == "AUTO_LOOP", "FAIL: expected AUTO_LOOP, got " .. tostring(sig))
assert(loop_calls == 1, "FAIL: MS loop must run once for recovered content, got " .. loop_calls)
assert(loop_prefix == recovered_prefix, "FAIL: MS must receive the RECOVERED prefix")
print("PASSED: test_ms_reroute_recovered")