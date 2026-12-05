-- Busted: /status reflects the live episode stage during multi-stage loop.
local ms = require("agent.multi_stage")
local status = require("status_server")

describe("MSV6 episode status", function()
  it("update_status carries episode stage during the loop", function()
    local ctx = {
      history = { A = { { role = "user", content = "TASK: x" } } },
      file_tree = "",
      knowledge_base = {},
      thoughts = {},
      config = {
        PROJECT_ROOT = ".",
        AGENTS = { A = { allowed_tools = { "shell" } } },
        LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 },
      },
    }
    function ctx:build_context() return { messages = { { role = "system", content = "SYS" } } } end
    function ctx:add_message(a, r, c) table.insert(self.history[a], { role = r, content = c }) end
    function ctx:add_executed_command() end

    local seen = {}
    local deps = {
      logger = { info = function() end, warn = function() end, error = function() end },
      utils = {
        trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        stream_token_printer = function() return function() end end,
        flush_stream_buffer = function() end,
      },
      llm = { send_request = function()
        seen[#seen + 1] = status._status and status._status.current_stage or nil
        return { choices = { { message = { content = "echo hi" } } } }
      end },
      registry = { execute = function() return { output = "hi", signal = "SUCCESS" } end },
    }

    -- Mock executor: intent -> generate -> done (single iteration)
    local ex = {}
    ex.intent = { TOOL = "shell" }
    ex.save_state_calls = 0
    function ex:start_task_with_intent(task, pctx, tool_name, hint, crit, fp)
      self.intent = { TOOL = tool_name }
      return { stage = "generate", prompt = "[GEN] Generate payload for: " .. tool_name }
    end
    function ex:feed_response(content)
      return { stage = "done", result = "OK", iterations = 1 }
    end
    function ex:save_state() self.save_state_calls = self.save_state_calls + 1 end

    local config = {
      PROJECT_ROOT = ".",
      AGENTS = { A = { allowed_tools = { "shell" } } },
      LIMITS = { MAX_CONTEXT = 10000, RESERVED_OUTPUT = 1000, SYSTEM_PROMPT_ESTIMATE = 1000 },
    }

    ms.run_multi_stage_loop(ex, "A", {}, "t", "TEST", true,
      { tool_name = "shell", payload_hint = "h", success_criteria = "s", profile = {} },
      ctx, config, deps)

    local found = false
    for _, s in ipairs(seen) do
      if s and s:find("TEST:", 1, true) then found = true end
    end
    assert.is_true(found, "status must show episode stage (got: " .. table.concat(seen, ", ") .. ")")
  end)
end)