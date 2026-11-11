-- Standalone test: KV-cache contract of the multi-stage episode runner.
local ms = require("agent.multi_stage")
require("ui").configure("silent")
local BASE = {
  { role = "system", content = "SYSTEM PROMPT" },
  { role = "user",   content = "TASK: demo" },
}
local ctx = {
  history = { A = { { role = "user", content = "TASK: demo" } } },
  file_tree = "",
  config = {},
}
function ctx:build_context()
  return { messages = { BASE[1], BASE[2] } }
end
function ctx:add_message(agent, role, content)
  table.insert(self.history[agent], { role = role, content = content })
end
function ctx:add_executed_command() end
local exec = { intent = { TOOL = "create_file" }, file_path = "a.txt", n = 0 }
function exec:start_task_with_intent()
  return { stage = "generate", system_context = "CTX-1", prompt = "GEN-1" }
end
function exec:feed_response()
  self.n = self.n + 1
  if self.n == 1 then
    return { stage = "execute", tool = "create_file", payload = "a.txt\nhello" }
  end
  return { stage = "done", result = "written", iterations = 1 }
end
function exec:feed_execution_result()
  return { stage = "review", prompt = "REVIEW-1" }
end
function exec:save_state() end
local captured = {}
local deps = {
  logger = { info = function() end, warn = function() end, error = function() end },
  utils = {
    trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
    stream_token_printer = function() return function() end end,
    flush_stream_buffer = function() end,
  },
  llm = {
    send_request = function(cfg, msgs, opts)
      opts = opts or {}
      assert(not (opts.override_params and opts.override_params.chat_template_kwargs),
        "FAIL: chat_template_kwargs overridden mid-episode (breaks KV cache)")
      table.insert(captured, msgs)
      return { choices = { { message = { content = "RESP" } } } }
    end,
  },
  registry = { execute = function() return { output = "[OK] written" } end },
}
local config = { LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 } }
local before = #ctx.history.A
local sig = ms.run_multi_stage_loop(exec, "A", {}, "task", "TEST", true,
  { tool_name = "create_file", payload_hint = "h", success_criteria = "s", file_path = "a.txt" },
  ctx, config, deps)
assert(sig == "AUTO_LOOP", "FAIL: expected AUTO_LOOP, got " .. tostring(sig))
assert(#captured == 2, "FAIL: expected 2 LLM calls (generate+review), got " .. #captured)
for i, msgs in ipairs(captured) do
  assert(#msgs >= 2, "FAIL: message list too short")
  for j = 1, 2 do
    assert(msgs[j].role == BASE[j].role and msgs[j].content == BASE[j].content,
      "FAIL: prefix changed at call " .. i .. ", message " .. j)
  end
end
for i = 2, #captured do
  assert(#captured[i] > #captured[i - 1],
    "FAIL: tail is not append-only between calls " .. (i - 1) .. " and " .. i)
end
assert(#ctx.history.A == before + 1,
  "FAIL: history must grow by exactly 1 after rollback, got " .. (#ctx.history.A - before))
assert(ctx.history.A[#ctx.history.A].content:find("%[MULTI%-STAGE RESULT%]", 1),
  "FAIL: summary message missing")
print("PASSED: test_ms_kv (calls=" .. #captured .. ", stable prefix verified)")
