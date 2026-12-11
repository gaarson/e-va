local socket = require("socket")
local M = {}
-- ============================================================================
-- [MSV2:runner-v2] MULTI-STAGE EPISODE RUNNER
-- KV CONTRACT (tests: __tests__/test_ms_kv.lua, agent/__tests__/test_multi_stage_kv_cache.lua):
--   1. prefix built ONCE (or reused from turn.lua) and NEVER mutated.
--   2. Everything else is APPENDED to tail.
--   3. No chat_template_kwargs toggling mid-episode.
--   4. Exit = truncate history to checkpoint + exactly ONE summary message.
-- ============================================================================
M.WORKER_MODE_NOTICE = [[
[WORKER MODE - MULTI-STAGE EPISODE]
You are now inside an isolated worker episode. The global tool-invocation rules
(||| COMMAND ||| markers, one command per turn) DO NOT apply to the messages below.
Each following message defines one stage and its own output format.
Follow ONLY the format requested by the latest stage message.
Never emit ||| COMMAND ||| markers inside this episode.]]
-- [MSV5:worker-reasoning] keep the worker's own thinking in the append-only tail
function M.append_assistant(tail, content, rd, agent_cfg)
    local reason = (rd and rd.full_reason) or ""
    if reason ~= "" and (not agent_cfg or agent_cfg.multi_stage_reasoning_echo ~= false) then
        local cap = (agent_cfg and agent_cfg.multi_stage_reasoning_chars) or 4000
        if #reason > cap then reason = require("utils").utf8_safe_truncate(reason, cap) .. "...[truncated]" end
        content = "<thinking>\n" .. reason .. "\n</thinking>\n" .. content
    end
    table.insert(tail, { role = "assistant", content = content })
end
function M.stage_request(deps, agent_cfg, full_messages, agent_name, stage_label)
    local printer = deps.utils.stream_token_printer(agent_cfg)
    local rd, err = deps.llm.send_request(agent_cfg, full_messages, { on_token = printer })
    deps.utils.flush_stream_buffer(printer)
    return rd, err
end
-- Returns content, response_data or nil,abort_reason
function M.stage_call(deps, agent_cfg, full_messages, agent_name, label, stage, status_server, tail, prefix)
    local max_tries = 2
    local attempt = 1
    local steered = 0 -- [MSV5:episode-steering]
    while attempt <= max_tries do
        status_server.poll()
        if status_server.is_cancel_requested() then return nil, nil, "Cancelled via status server" end
        local rd, err = M.stage_request(deps, agent_cfg, full_messages, agent_name, stage)
        if not rd then
            deps.logger.warn(string.format("[%s %s] network error (try %d/%d): %s", label, stage, attempt, max_tries, tostring(err)))
            if attempt == max_tries then return nil, nil, "Network error" end
            attempt = attempt + 1
            socket.sleep(2)
        else
            if rd.interrupted then
                -- [MSV5:episode-steering] capture a correction and continue the SAME episode (append-only)
                local correction
                if require("ui.tty").is_tty then
                    local cok, cap = pcall(function() return require("ui.interrupt").handle_interruption_with_capture(agent_name) end)
                    if cok then correction = cap end
                end
                if correction and deps.utils.trim(correction) ~= "" and tail and prefix and steered < 2 then
                    steered = steered + 1
                    table.insert(tail, { role = "user", content = "[USER CORRECTION DURING EPISODE]\n" .. correction })
                    for i = #full_messages, 1, -1 do full_messages[i] = nil end
                    for i = 1, #prefix do full_messages[i] = prefix[i] end
                    for i = 1, #tail do full_messages[#full_messages + 1] = tail[i] end
                    deps.logger.info(string.format("[%s %s] steering correction #%d applied", label, stage, steered))
                else
                    return nil, nil, "Interrupted by user"
                end
            else
                local content = ""
                if rd.choices and rd.choices[1] and rd.choices[1].message then
                    content = rd.choices[1].message.content or ""
                end
                if rd.finish_reason == "length" then
                    deps.logger.warn(string.format("[%s %s] truncated response (try %d/%d)", label, stage, attempt, max_tries))
                    if attempt == max_tries then return nil, nil, "Truncated response (max_tokens)" end
                    -- [MSV3:length-recover] sampling-only bump; KV-safe (no chat template change)
                    local p = agent_cfg.params
                    if p then
                      local cur = p.max_tokens or 4096
                      local cap = agent_cfg.multi_stage_max_tokens_cap or 32768
                      if cur < cap then
                        p.max_tokens = math.min(cur * 2, cap)
                        deps.logger.info(string.format("[%s] length-recover: max_tokens bumped to %d", label, p.max_tokens))
                      end
                    end
                    attempt = attempt + 1
                elseif deps.utils.trim(content) == "" then
                    deps.logger.warn(string.format("[%s %s] empty response (try %d/%d)", label, stage, attempt, max_tries))
                    if attempt == max_tries then return nil, nil, "Empty LLM response" end
                    attempt = attempt + 1
                    socket.sleep(1)
                else
                    return content, rd, nil
                end
            end
        end
    end
    return nil, nil, "Stage retries exhausted"
end

return M