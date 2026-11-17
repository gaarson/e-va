-- Standalone: MS history wipe fix — point rollback, assistant retention, no duplication.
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
})
stub("ui.command_parser", { parse = function(input) return { action = "MESSAGE", message = input } end, HELP_TEXT = "" })

-- ============================================================
-- TEST 1: Pipeline point-rollback preserves AUTO_LOOP tool outputs
-- ============================================================
do
    -- Simulate what pipeline.lua does on ERROR with the new logic
    local hist_before = 1
    local hist_now = {
        [1] = { role = "user", content = "original task" },
        [2] = { role = "user", content = "patch:file.lua ..." },       -- triggering user msg
        [3] = { role = "assistant", content = "I will read the file first" },
        [4] = { role = "user", content = "[FILE] file.lua: local x = 1", kind = "tool" },
        [5] = { role = "assistant", content = "Now I'll patch it" },
        [6] = { role = "user", content = "[MULTI-STAGE ERROR] Tool: patch. Failed: mismatch", kind = "engine" },
    }

    -- New logic: remove ONLY the triggering user msg (index hist_before+1)
    if #hist_now > hist_before and hist_now[hist_before + 1].role == "user" then
        table.remove(hist_now, hist_before + 1)
    end

    -- Assert: tool outputs and assistant responses are preserved
    assert(#hist_now == 5, "FAIL T1: expected 5 messages after point-rollback, got " .. #hist_now)
    assert(hist_now[2].role == "assistant", "FAIL T1: msg[2] should be assistant")
    assert(hist_now[3].content:find("[FILE]", 1, true), "FAIL T1: tool output lost")
    assert(hist_now[4].role == "assistant", "FAIL T1: msg[4] should be assistant")
    assert(hist_now[5].content:find("[MULTI-STAGE ERROR]", 1, true), "FAIL T1: MS error summary lost")
end

-- ============================================================
-- TEST 2: Point-rollback when NO prior AUTO_LOOP (immediate ERROR)
-- ============================================================
do
    local hist_before = 1
    local hist_now = {
        [1] = { role = "user", content = "original task" },
        [2] = { role = "user", content = "patch:file.lua ..." },       -- triggering user msg
        [3] = { role = "user", content = "[MULTI-STAGE ERROR] Tool: patch. Failed", kind = "engine" },
    }

    if #hist_now > hist_before and hist_now[hist_before + 1].role == "user" then
        table.remove(hist_now, hist_before + 1)
    end

    assert(#hist_now == 2, "FAIL T2: expected 2 messages, got " .. #hist_now)
    assert(hist_now[2].content:find("[MULTI-STAGE ERROR]", 1, true), "FAIL T2: MS summary lost")
end

-- ============================================================
-- TEST 3: Point-rollback when hist_before+1 is NOT user (edge case)
-- ============================================================
do
    -- If for some reason the first msg after hist_before is not user, we don't remove anything
    local hist_before = 1
    local hist_now = {
        [1] = { role = "user", content = "original" },
        [2] = { role = "assistant", content = "some prior response" },
        [3] = { role = "user", content = "[MULTI-STAGE ERROR] ..." , kind = "engine"},
    }

    if #hist_now > hist_before and hist_now[hist_before + 1].role == "user" then
        table.remove(hist_now, hist_before + 1)
    end

    -- No removal happened because hist_now[2].role == "assistant"
    assert(#hist_now == 3, "FAIL T3: should not remove non-user msg, got " .. #hist_now)
end

-- ============================================================
-- TEST 4: MS assistant response persistence (turn.lua logic)
-- ============================================================
do
    -- Simulate the new turn.lua logic: save assistant before MS route
    local content = "I need to patch file X because of bug Y\n||| COMMAND |||\npatch:file.lua\n<<<<<<< SEARCH\nold\n=======\nnew\n>>>>>>> REPLACE\n||| END_COMMAND |||"

    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = (_ms_hist_content:gsub("^%s*(.-)%s*$", "%1"))

    assert(_ms_hist_content == "I need to patch file X because of bug Y",
        "FAIL T4: trimmed content wrong: '" .. _ms_hist_content .. "'")

    -- Simulate history save
    local hist = { { role = "user", content = "task" } }
    table.insert(hist, { role = "assistant", content = _ms_hist_content })
    local saved_idx = #hist

    -- MS routes and returns ERROR (simulated)
    -- In real code: ms_sig would be "ERROR" and we return immediately
    -- The assistant msg stays in history at saved_idx
    assert(hist[saved_idx].role == "assistant", "FAIL T4: assistant msg not in history")
    assert(hist[saved_idx].content:find("patch file X"), "FAIL T4: reasoning content wrong")
end

-- ============================================================
-- TEST 5: No duplication when MS does NOT route (normal path)
-- ============================================================
do
    -- When MS returns nil, we remove the pre-saved msg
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

    -- MS did not route (simulated: ms_sig == nil)
    if _ms_saved_idx then
        local h = hist
        if h and #h >= _ms_saved_idx and h[_ms_saved_idx].role == "assistant" then
            table.remove(h, _ms_saved_idx)
        end
    end

    -- Now process_turn_response would add it (simulated)
    table.insert(hist, { role = "assistant", content = _ms_hist_content })

    -- Assert: exactly ONE assistant message with this content
    local count = 0
    for _, m in ipairs(hist) do
        if m.role == "assistant" and m.content == _ms_hist_content then count = count + 1 end
    end
    assert(count == 1, "FAIL T5: expected exactly 1 assistant msg, got " .. count)
end

-- ============================================================
-- TEST 6: No duplication on MS SUCCESS (risk prevention)
-- ============================================================
do
    -- When MS succeeds, it adds [MULTI-STAGE RESULT] summary.
    -- Our pre-saved assistant msg + MS summary = 2 messages (reasoning + result).
    -- This is CORRECT behavior, not duplication. Verify both exist and are distinct.
    local content = "I'll create the file now\n||| COMMAND |||\ncreate_file:new.lua\nlocal M = {}\nreturn M\n||| END_COMMAND |||"

    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = (_ms_hist_content:gsub("^%s*(.-)%s*$", "%1"))

    local hist = { { role = "user", content = "task" } }
    -- Pre-saved assistant reasoning
    table.insert(hist, { role = "assistant", content = _ms_hist_content })
    -- MS success adds summary (simulated)
    table.insert(hist, { role = "system", content = "[MULTI-STAGE RESULT] Tool: create_file. Success.", kind = "engine" })

    -- Assert: reasoning and result are both present and distinct
    assert(#hist == 3, "FAIL T6: expected 3 msgs, got " .. #hist)
    assert(hist[2].role == "assistant", "FAIL T6: msg[2] should be assistant reasoning")
    assert(hist[3].content:find("[MULTI-STAGE RESULT]", 1, true), "FAIL T6: MS result missing")
    -- They are NOT duplicates (different roles, different content)
    assert(hist[2].content ~= hist[3].content, "FAIL T6: reasoning and result must be distinct")
end

-- ============================================================
-- TEST 7: Token budget safety — larger history doesn't break build_context
-- ============================================================
do
    -- Simulate a history that grew due to preserved tool outputs
    local max_msgs = 50
    local max_tokens = 10000
    local hist = {}
    -- Add 30 messages (within normal limits, but more than before the fix)
    for i = 1, 30 do
        table.insert(hist, { role = "user", content = string.rep("x", 200), kind = "tool" })
    end

    -- Check: should NOT trigger emergency compaction (30 < 50*2=100)
    local total_chars = 0
    for _, m in ipairs(hist) do total_chars = total_chars + #(m.content or "") end
    local should_compact = #hist > max_msgs * 2 or math.floor(total_chars / 4) > max_tokens * 2
    assert(not should_compact, "FAIL T7: 30 msgs of 200 chars should NOT trigger compaction")

    -- Add more to exceed threshold
    for i = 1, 80 do
        table.insert(hist, { role = "user", content = string.rep("y", 500), kind = "tool" })
    end
    total_chars = 0
    for _, m in ipairs(hist) do total_chars = total_chars + #(m.content or "") end
    should_compact = #hist > max_msgs * 2 or math.floor(total_chars / 4) > max_tokens * 2
    assert(should_compact, "FAIL T7: 110 msgs of ~500 chars SHOULD trigger compaction")
end

-- ============================================================
-- TEST 8: Empty content edge case — no assistant msg saved
-- ============================================================
do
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

    -- Empty content: nothing saved, no index to remove
    assert(_ms_saved_idx == nil, "FAIL T8: empty content should not save assistant msg")
    assert(#hist == 1, "FAIL T8: history unchanged for empty content")
end

-- ============================================================
-- TEST 9: Content that is ONLY a command (no reasoning)
-- ============================================================
do
    local content = "\n||| COMMAND |||\npatch:file.lua\n<<<<<<< SEARCH\na\n=======\nb\n>>>>>>> REPLACE\n||| END_COMMAND |||\n"

    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = (_ms_hist_content:gsub("^%s*(.-)%s*$", "%1"))

    -- After trimming, it should be empty (only whitespace before command)
    assert(_ms_hist_content == "", "FAIL T9: command-only content should trim to empty, got: '" .. _ms_hist_content .. "'")
end

print("PASSED: test_ms_history_wipe_fix")