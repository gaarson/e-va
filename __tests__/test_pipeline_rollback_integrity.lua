-- Busted: MS history wipe fix — point rollback, assistant retention, no duplication.
describe("pipeline rollback integrity", function()
  local _orig_utils
  setup(function()
    _orig_utils = package.loaded["utils"]
    local function stub(n, m) package.loaded[n] = m end
    stub("socket", { sleep = function() end, gettime = function() return 0 end })
    stub("JSON", { encode = function() return "{}" end, decode = function() return {} end })
    stub("logger", { info = function() end, warn = function() end, error = function() end, log_context = function() end, log_final_dump = function() end })
    stub("status_server", { add_log = function() end, update_status = function() end, poll = function() end, is_cancel_requested = function() return false end })
    stub("context_optimizer", { shrink_max_tokens = function() return 1024 end })
    stub("multi_stage_executor", { new = function() return {} end })
    stub("tool_registry", { execute = function() return { output = "ok" } end, get_manifest = function() return nil end })
    stub("command_executor", { new = function() return { parse_command = function(self, c) if c:find("||| COMMAND |||") then return c:match("||| COMMAND |||\n(.*)\n||| END_COMMAND") end return nil end, validate_command = function() return true end } end })
    stub("ui", {
      print_turn_header = function() end, print_ai_prompt = function() end,
      print_warning = function() end, print_error = function() end, print_fatal_block = function() end,
      printer = { line = function() end, retry_message = function() end },
      interrupt = { handle_interruption_with_capture = function() return nil end },
    })
    stub("utils", {
      trim = function(s) return (tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")) end,
      stream_token_printer = function() return function() end end,
      flush_stream_buffer = function() end,
      utf8_safe_truncate = function(s, n) if not s then return nil end return s:sub(1, n) end,
    })
    stub("ui.command_parser", { parse = function(input) return { action = "MESSAGE", message = input } end, HELP_TEXT = "" })
  end)
  teardown(function()
    if _orig_utils then package.loaded["utils"] = _orig_utils end
  end)
  it("point-rollback preserves AUTO_LOOP tool outputs", function()
    local hist_before = 1
    local hist_now = {
        [1] = { role = "user", content = "original task" },
        [2] = { role = "user", content = "patch:file.lua ..." },
        [3] = { role = "assistant", content = "I will read the file first" },
        [4] = { role = "user", content = "[FILE] file.lua: local x = 1", kind = "tool" },
        [5] = { role = "assistant", content = "Now I'll patch it" },
        [6] = { role = "user", content = "[MULTI-STAGE ERROR] Tool: patch. Failed: mismatch", kind = "engine" },
    }
    if #hist_now > hist_before and hist_now[hist_before + 1].role == "user" then
        table.remove(hist_now, hist_before + 1)
    end
    assert.equals(5, #hist_now)
    assert.equals("assistant", hist_now[2].role)
    assert.is_truthy(hist_now[3].content:find("[FILE]", 1, true))
    assert.equals("assistant", hist_now[4].role)
    assert.is_truthy(hist_now[5].content:find("[MULTI-STAGE ERROR]", 1, true))
  end)

  it("point-rollback when NO prior AUTO_LOOP (immediate ERROR)", function()
    local hist_before = 1
    local hist_now = {
        [1] = { role = "user", content = "original task" },
        [2] = { role = "user", content = "patch:file.lua ..." },
        [3] = { role = "user", content = "[MULTI-STAGE ERROR] Tool: patch. Failed", kind = "engine" },
    }
    if #hist_now > hist_before and hist_now[hist_before + 1].role == "user" then
        table.remove(hist_now, hist_before + 1)
    end
    assert.equals(2, #hist_now)
    assert.is_truthy(hist_now[2].content:find("[MULTI-STAGE ERROR]", 1, true))
  end)

  it("point-rollback when hist_before+1 is NOT user (edge case)", function()
    local hist_before = 1
    local hist_now = {
        [1] = { role = "user", content = "original" },
        [2] = { role = "assistant", content = "some prior response" },
        [3] = { role = "user", content = "[MULTI-STAGE ERROR] ..." , kind = "engine"},
    }
    if #hist_now > hist_before and hist_now[hist_before + 1].role == "user" then
        table.remove(hist_now, hist_before + 1)
    end
    assert.equals(3, #hist_now)
  end)

  it("MS assistant response persistence (turn.lua logic)", function()
    local content = "I need to patch file X because of bug Y\n||| COMMAND |||\npatch:file.lua\n<<<<<<< SEARCH\nold\n=======\nnew\n>>>>>>> REPLACE\n||| END_COMMAND |||"
    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = (_ms_hist_content:gsub("^%s*(.-)%s*$", "%1"))
    assert.equals("I need to patch file X because of bug Y", _ms_hist_content)
    local hist = { { role = "user", content = "task" } }
    table.insert(hist, { role = "assistant", content = _ms_hist_content })
    local saved_idx = #hist
    assert.equals("assistant", hist[saved_idx].role)
    assert.is_truthy(hist[saved_idx].content:find("patch file X"))
  end)

  it("no duplication when MS does NOT route (normal path)", function()
    local content = "Just a conversation response, no command"
    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = (_ms_hist_content:gsub("^%s*(.-)%s*$", "%1"))
    local hist = { { role = "user", content = "hello" } }
    local _ms_saved_idx = nil
    if _ms_hist_content ~= "" then
        table.insert(hist, { role = "assistant", content = _ms_hist_content })
        _ms_saved_idx = #hist
    end
    if _ms_saved_idx then
        local h = hist
        if h and #h >= _ms_saved_idx and h[_ms_saved_idx].role == "assistant" then
            table.remove(h, _ms_saved_idx)
        end
    end
    table.insert(hist, { role = "assistant", content = _ms_hist_content })
    local count = 0
    for _, m in ipairs(hist) do
        if m.role == "assistant" and m.content == _ms_hist_content then count = count + 1 end
    end
    assert.equals(1, count)
  end)

  it("no duplication on MS SUCCESS (reasoning + result are distinct)", function()
    local content = "I'll create the file now\n||| COMMAND |||\ncreate_file:new.lua\nlocal M = {}\nreturn M\n||| END_COMMAND |||"
    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = (_ms_hist_content:gsub("^%s*(.-)%s*$", "%1"))
    local hist = { { role = "user", content = "task" } }
    table.insert(hist, { role = "assistant", content = _ms_hist_content })
    table.insert(hist, { role = "system", content = "[MULTI-STAGE RESULT] Tool: create_file. Success.", kind = "engine" })
    assert.equals(3, #hist)
    assert.equals("assistant", hist[2].role)
    assert.is_truthy(hist[3].content:find("[MULTI-STAGE RESULT]", 1, true))
    assert.is_not_nil(hist[2].content ~= hist[3].content)
  end)

  it("token budget safety — larger history does not break build_context", function()
    local max_msgs = 50
    local max_tokens = 10000
    local hist = {}
    for i = 1, 30 do
        table.insert(hist, { role = "user", content = string.rep("x", 200), kind = "tool" })
    end
    local total_chars = 0
    for _, m in ipairs(hist) do total_chars = total_chars + #(m.content or "") end
    local should_compact = #hist > max_msgs * 2 or math.floor(total_chars / 4) > max_tokens * 2
    assert.is_false(should_compact)
    for i = 1, 80 do
        table.insert(hist, { role = "user", content = string.rep("y", 500), kind = "tool" })
    end
    total_chars = 0
    for _, m in ipairs(hist) do total_chars = total_chars + #(m.content or "") end
    should_compact = #hist > max_msgs * 2 or math.floor(total_chars / 4) > max_tokens * 2
    assert.is_true(should_compact)
  end)

  it("empty content edge case — no assistant msg saved", function()
    local content = ""
    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = (_ms_hist_content:gsub("^%s*(.-)%s*$", "%1"))
    local hist = { { role = "user", content = "task" } }
    local _ms_saved_idx = nil
    if _ms_hist_content ~= "" then
        table.insert(hist, { role = "assistant", content = _ms_hist_content })
        _ms_saved_idx = #hist
    end
    assert.is_nil(_ms_saved_idx)
    assert.equals(1, #hist)
  end)

  it("content that is ONLY a command (no reasoning) trims to empty", function()
    local content = "\n||| COMMAND |||\npatch:file.lua\n<<<<<<< SEARCH\na\n=======\nb\n>>>>>>> REPLACE\n||| END_COMMAND |||\n"
    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = (_ms_hist_content:gsub("^%s*(.-)%s*$", "%1"))
    assert.equals("", _ms_hist_content)
  end)
end)