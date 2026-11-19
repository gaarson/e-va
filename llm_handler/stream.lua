local logger = require("logger")
local M = {}
function M.process_stream(stream, profile, provider, on_token_cb)
    local patcher_core = require("patcher_core")
    local cqueues = require("cqueues")
    local json = require("JSON")
    local content_parts = {}  -- text only (what goes to history)
    local text_parts = {}     -- same as content_parts, kept for clarity
    local reason_parts = {}   -- reasoning only (stored separately)
    local buffer = ""
    local was_interrupted = false
    local last_part = nil
    local last_usage, last_finish = nil, nil -- [MSV5:sticky-fields]
    local STREAM_TIMEOUT = (profile.params and profile.params.stream_timeout) or 600
    local is_timeout = false
    local last_activity_time = cqueues.monotime()
    local BUFFER_LIMIT = 65536 -- 64KB
    local last_parse_time = cqueues.monotime()
    if patcher_core.setup_esc_monitor then
        patcher_core.setup_esc_monitor()
    end
    -- Helper: process a single SSE data line (no [DONE])
    local in_reasoning_ui = false
    local function process_data_line(json_str)
        local ok, part = pcall(json.decode, json, json_str)
        if not ok then
            logger.warn("[STREAM] SSE decode failed: " .. tostring(part)
                .. " | raw: " .. json_str:sub(1, 300))
        elseif part then
            last_part = part
            -- [MSV5:sticky-fields] usage-only final chunk must not erase finish_reason
            if part.usage then last_usage = part.usage end
            local ch = part.choices and part.choices[1]
            if ch and ch.finish_reason then last_finish = ch.finish_reason end
        end
        local ok2, c_text, c_reason = pcall(provider.extract_stream, json_str)
        if not ok2 then
            logger.error("[STREAM] extract_stream crashed: " .. tostring(c_text)
                .. " | raw: " .. json_str:sub(1, 300))
            return  -- don't kill the whole stream because of one bad chunk
        end
        -- Safe wrapper for on_token_cb: a UI-layer error must not abort the stream
        local function safe_emit(s)
            if on_token_cb then
                local cb_ok, cb_err = pcall(on_token_cb, s)
                if not cb_ok then
                    logger.error("[STREAM] on_token_cb error: " .. tostring(cb_err))
                end
            end
        end
        -- Reasoning: store separately, show in UI with <thinking> tags but NOT in content
        if c_reason and c_reason ~= "" then
            table.insert(reason_parts, c_reason)
            if not in_reasoning_ui then
                in_reasoning_ui = true
                safe_emit("\n<thinking>\n" .. c_reason)
            else
                safe_emit(c_reason)
            end
        end
        -- Text: this is what goes into content/history (clean, no tags)
        if c_text and c_text ~= "" then
            table.insert(content_parts, c_text)
            table.insert(text_parts, c_text)
            if in_reasoning_ui then
                in_reasoning_ui = false
                safe_emit("</thinking>\n\n" .. c_text)
            else
                safe_emit(c_text)
            end
        end
    end
    while true do
        local chunk, err = stream:get_next_chunk(STREAM_TIMEOUT)
        if not chunk then
            if err and err ~= "EOF" then
                logger.warn("[STREAM] Network error or timeout reading chunk: " .. tostring(err))
                is_timeout = true
            end
            break
        end
        local now = cqueues.monotime()
        last_activity_time = now
        local esc_pressed = patcher_core.consume_esc and patcher_core.consume_esc()
        local sigint_pressed = patcher_core.consume_sigint and patcher_core.consume_sigint()
        if esc_pressed or sigint_pressed then
            if esc_pressed then
                logger.warn("Generation interrupted by ESC key.")
            else
                logger.warn("Generation forcefully interrupted by SIGINT (Ctrl+C).")
            end
            local interrupt_msg = "\n\n\27[33m[SYSTEM: GENERATION INTERRUPTED BY USER]\27[0m\n"
            table.insert(content_parts, interrupt_msg)
            if on_token_cb then on_token_cb(interrupt_msg) end
            was_interrupted = true
            break
        end
        buffer = buffer .. chunk
        -- Force-flush buffer if it exceeds limit without newlines (malformed SSE protection)
        if #buffer > BUFFER_LIMIT then
            local newline_pos = buffer:find("\n")
            if not newline_pos then
                logger.warn(string.format("[STREAM] Buffer exceeded %d bytes without newline. Force-flushing.", BUFFER_LIMIT))
                local line = buffer:gsub("\r", ""):gsub("^%s+", ""):gsub("%s+$", "")
                buffer = ""
                if line ~= "" and line:sub(1, 5) == "data:" then
                    local json_str = line:sub(6):gsub("^%s+", ""):gsub("%s+$", "")
                    if not json_str:match("%[DONE%]") then
                        process_data_line(json_str)
                    end
                end
            end
        end
        while true do
            local line_end = buffer:find("\n")
            if not line_end then break end
            local line = buffer:sub(1, line_end - 1)
            buffer = buffer:sub(line_end + 1)
            line = line:gsub("\r", ""):gsub("^%s+", "")
            -- Handle SSE event: lines (optional metadata)
            if line:sub(1, 6) == "event:" then
                last_parse_time = cqueues.monotime()
            elseif line ~= "" and line:sub(1, 5) == "data:" then
                last_parse_time = cqueues.monotime()
                local json_str = line:sub(6):gsub("^%s+", ""):gsub("%s+$", "")
                if not json_str:match("%[DONE%]") then
                    process_data_line(json_str)
                end
            end
        end
        -- Warn if buffer is growing without producing lines
        if #buffer > 4096 then
            local elapsed = cqueues.monotime() - last_parse_time
            if elapsed > 5 then
                logger.warn(string.format("[STREAM] Buffer stagnation: %d bytes buffered, %.1fs since last parse", #buffer, elapsed))
            end
        end
    end
    -- Parse any remaining content in buffer after stream ends
    if #buffer > 0 then
        buffer = buffer:gsub("\r", ""):gsub("%s+$", "")
        if buffer ~= "" and buffer:sub(1, 5) == "data:" then
            local json_str = buffer:sub(6):gsub("^%s+", ""):gsub("%s+$", "")
            if not json_str:match("%[DONE%]") then
                process_data_line(json_str)
            end
        end
    end
    if patcher_core.teardown_esc_monitor then
        patcher_core.teardown_esc_monitor()
    end
    -- [MSV5:sticky-fields] use sticky finish_reason (survives trailing usage-only chunk)
    local finish_reason = last_finish
    if not finish_reason and last_part and last_part.choices and last_part.choices[1] then
        finish_reason = last_part.choices[1].finish_reason
    end
    if finish_reason then
        logger.info(string.format("[STREAM] finish_reason=%s, usage=%s", finish_reason, last_part.usage and json:encode(last_part.usage) or "nil"))
        if finish_reason == "length" then
            logger.warn("[STREAM TRUNCATED] Response hit max_tokens limit. Output may be incomplete.")
            local warn_msg = "\n\n[WARNING: Response truncated due to max_tokens limit. Content may be incomplete.]"
            table.insert(content_parts, warn_msg)
            if on_token_cb then on_token_cb(warn_msg) end
        end
    end
    local full_content = table.concat(content_parts)
    local full_text = table.concat(text_parts)
    local full_reason = table.concat(reason_parts)

    -- FALLBACK: If model produced only reasoning (thinking-only response), use it as content
    if (full_content == "" or full_content:match("^%s*$")) and #full_reason > 0 then
        logger.info(string.format("[STREAM FALLBACK] Using reasoning_content as output (%d chars). Model produced thinking-only response.", #full_reason))
        full_content = full_reason
    end
    if full_content == "" or full_content:match("^%s*$") then
        logger.warn("[STREAM EMPTY] HTTP 200 received but full_content is empty.")
        if last_part then
            logger.warn("[STREAM EMPTY] Last SSE part received: " .. json:encode(last_part))
        else
            logger.warn("[STREAM EMPTY] No SSE parts were parsed at all. Server may have sent [DONE] immediately.")
        end
        logger.warn("[STREAM EMPTY] full_reason length: " .. tostring(#full_reason) .. ", full_text length: " .. tostring(#full_text))
    end
    return {
        choices = {
            {
                message = {
                    role = "assistant",
                    content = full_content
                }
            }
        },
        full_reason = full_reason,
        full_text = full_text,
        interrupted = was_interrupted,
        timed_out = is_timeout,
        finish_reason = finish_reason,
        usage = last_usage or (last_part and last_part.usage) or nil -- [MSV5:sticky-fields]
    }
end
return M