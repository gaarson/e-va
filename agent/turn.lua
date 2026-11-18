local utils = require("utils")
local socket = require("socket")
local json = require("JSON")
local ui = require("ui")
local llm = require("llm_handler")
local logger = require("logger")
local status_server = require("status_server")
local context_optimizer = require("context_optimizer")
local multi_stage_executor = require("multi_stage_executor")
local multi_stage = require("agent.multi_stage")
local tool_registry = require("tool_registry")
local command_executor = require("command_executor")
local command_parser = require("ui.command_parser")

local M = {}

--- Safely truncates a UTF-8 string to max_len bytes without cutting multibyte characters.
-- @param s string The input string.
-- @param max_len number Maximum length in bytes.
-- @return string Truncated string.
local function utf8_safe_truncate(s, max_len)
    if not s or #s <= max_len then return s end
    
    local cut_pos = max_len
    -- If the byte at cut_pos is a continuation byte (10xxxxxx), back off until we find a start byte
    while cut_pos > 1 do
        local b = string.byte(s, cut_pos)
        if b < 0x80 or b >= 0xC0 then
            -- Found a potential start byte (or ASCII). 
            -- If it's a start byte of a multibyte char, we need to check if the whole char fits.
            -- But since we are cutting AT cut_pos, and s[cut_pos] is included in the result (1-based index),
            -- we want to ensure that s[cut_pos] is not a continuation byte.
            -- If b >= 0xC0, it's a leading byte. The character starting here might extend beyond max_len.
            -- We should check if the full character fits within max_len.
            
            local char_len = 1
            if b >= 0xF0 then char_len = 4
            elseif b >= 0xE0 then char_len = 3
            elseif b >= 0xC0 then char_len = 2
            end
            
            if cut_pos + char_len - 1 > max_len then
                -- The character starting at cut_pos extends beyond the limit. Exclude it.
                return s:sub(1, cut_pos - 1)
            else
                -- The character fits exactly or within limits. Include it.
                return s:sub(1, cut_pos + char_len - 1)
            end
        elseif b >= 0x80 and b < 0xC0 then
            -- Continuation byte. Move back.
            cut_pos = cut_pos - 1
        else
            break
        end
    end
    
    return s:sub(1, max_len)
end

--- Runs a single agent turn: syncs files, builds context, sends LLM request, handles retries/interruptions,
--- routes selective multi-stage tools, recovers from empty responses, and processes the result.
-- @param agent_name string
-- @param agent_cfg table
-- @param turn number
-- @param ctx ContextFlow instance
-- @param config table
-- @param save_state function
-- @return string|nil signal ("PIPELINE_NEXT_STAGE", "ERROR", "AUTO_LOOP", or nil)
function M.run_agent_turn(agent_name, agent_cfg, turn, ctx, config, save_state)
    -- Build deps table once for multi_stage calls
    local deps = {
        logger = logger,
        utils = utils,
        llm = llm,
        context_optimizer = context_optimizer,
        
        registry = tool_registry
    }
    ctx.current_turn = turn
    -- [MSV4:recoveries-persist] counter survives across turns; reset on success in command_flow
    local synced_files = ctx:sync_files()
    if #synced_files > 0 then
        logger.info(string.format("[FS WATCHER] Auto-synced %d changed file(s): %s", #synced_files, table.concat(synced_files, ", ")))
    end
    if turn >= 3 then ctx:clear_turn_requested_files() end

    if config.PICTURES_DIR then
        local t_img = socket.gettime()
        ctx:load_images(config.PROJECT_ROOT .. "/" .. config.PICTURES_DIR)
        local img_elapsed = socket.gettime() - t_img
        local img_count = ctx.images and #ctx.images or 0
        logger.info(string.format("[TURN DIAG] Image loading: %d images loaded, %.3fs elapsed", img_count, img_elapsed))
    end
    local executor = command_executor.new(ctx, agent_name)
    local limits = config.LIMITS
    local available_tokens = limits.MAX_CONTEXT - limits.RESERVED_OUTPUT - limits.SYSTEM_PROMPT_ESTIMATE
    local t_build = socket.gettime()
    local context_data = ctx:build_context(agent_name, agent_cfg, available_tokens)
    local build_elapsed = socket.gettime() - t_build
    local messages = context_data.messages
    local total_ctx_tokens = context_data.total_tokens
    logger.info(string.format("[TURN DIAG] build_context: %.3fs elapsed, tokens=%d", build_elapsed, total_ctx_tokens))
  
    --- LLOOGG TO FILE
    -- logger.log_context(turn, agent_name .. "_PROMPT", json:encode({
    --     turn = turn, agent = agent_name, tokens = total_ctx_tokens, payload = messages
    -- }))
    logger.info(string.format("[TURN %d] Agent: %s | Active Context Tokens: ~%d / %d", turn, tostring(agent_name), total_ctx_tokens, limits.MAX_CONTEXT))
    ui.print_turn_header(turn, tostring(agent_name), total_ctx_tokens, limits.MAX_CONTEXT)
    ui.print_ai_prompt(tostring(agent_name))
    local printer = utils.stream_token_printer(agent_cfg)
    local response_data, err
    status_server.add_log(string.format("Turn %d started for agent %s", turn, agent_name))
    local max_retries, retry_delay = 5, 5
    local interruption_retries, MAX_INTERRUPTION_RETRIES = 0, 3
    local signal = nil
    while true do
        logger.info(string.format('\n[STREAM] Sending request to model=%s, stream=true', agent_cfg.model))
        for attempt = 1, max_retries do
            response_data, err = llm.send_request(agent_cfg, messages, { on_token = printer })
            if response_data then break end
            if err == 'DUPLICATE_REQUEST_BLOCKED' then
                logger.warn(string.format("[DEDUP] Duplicate request blocked on attempt %d. Waiting %ds before retry...", attempt, retry_delay))
                socket.sleep(math.max(retry_delay, 5))
                retry_delay = retry_delay * 2
            elseif type(err) == 'table' and err.type == 'CONTEXT_EXCEEDED' then
                local new_val = context_optimizer.shrink_max_tokens(agent_cfg, config.AGENT_DEFAULTS.min_max_tokens or 1024)
                logger.info(string.format('[CONTEXT OPTIMIZATION] Reduced max_tokens to %d', new_val))
            else
                logger.warn(string.format("\n[NETWORK INCIDENT] LLM API Error (Attempt %d/%d): %s", attempt, max_retries, tostring(err)))
            end
            if attempt < max_retries then
                ui.printer.retry_message(attempt, max_retries, retry_delay)
                socket.sleep(retry_delay)
                retry_delay = retry_delay * 2
            end
        end
        if not response_data then break end
        if response_data.interrupted then
            interruption_retries = interruption_retries + 1
            if interruption_retries > MAX_INTERRUPTION_RETRIES then
                logger.warn("[INTERRUPT] Max interruption retries reached. Returning AUTO_LOOP to restart turn cleanly.")
                signal = "AUTO_LOOP"
                break
            end
            local had_input = ui.interrupt.handle_interruption_with_capture(agent_name)
            if had_input then
                local cmd = command_parser.parse(had_input, config)
                if cmd.action == 'DISCARD' then
                    -- [MSV4:discard-safe] partial output was never stored in history; do NOT drop user msg
                    logger.info("[INTERRUPT] User discarded partial output. Retrying.")
                    response_data = nil
                elseif cmd.action == 'MESSAGES' then
                    logger.log_final_dump(ctx, turn, agent_name, agent_cfg)
                    response_data = nil
                elseif cmd.action == 'STATUS' then
                    ui.printer.line(string.format('[INTERRUPT] Turn %d | Agent: %s', turn, agent_name))
                    response_data = nil
                elseif cmd.action == 'HELP' then
                    io.write(command_parser.HELP_TEXT)
                    response_data = nil
                elseif cmd.action == 'ABORT' then
                    os.exit(0)
                else
                    -- Non-command input: store in history, rebuild context
                    ctx:add_message(agent_name, 'user', had_input)
                    logger.info("[INTERRUPT] User input stored in history. Returning AUTO_LOOP to rebuild context fresh.")
                    signal = "AUTO_LOOP"
                    break
                end
            else
                -- User pressed Enter with no input; just retry within same loop
                response_data = nil
            end
        else break end
    end

    utils.flush_stream_buffer(printer)
    -- [MSV4:interrupt-signal] honor AUTO_LOOP requested by interruption handling
    if signal then
        save_state()
        return signal
    end
    if not response_data then
        -- FAILSAFE LOGGING: Enhanced diagnostics for network failures
        local diag_msg = string.format("FATAL: Network unreachable after %d attempts. Err=%s, URL=%s, Model=%s",
            max_retries, tostring(err or "nil"), agent_cfg.url or "UNSET", agent_cfg.model or "UNSET")
        logger.error(diag_msg)
        status_server.add_log(string.format("Turn %d ERROR: Network unreachable for agent %s (URL=%s, Model=%s)",
            turn, agent_name, agent_cfg.url or "UNSET", agent_cfg.model or "UNSET"))
        -- Print colored [FATAL FAILURE] block
        ui.print_fatal_block({
            Agent = agent_name,
            Turn = tostring(turn),
            URL = agent_cfg.url or "UNSET",
            Model = agent_cfg.model or "UNSET",
            Error = tostring(err or "nil"),
            Troubleshooting = "1. Check LLM server, 2. Verify API key, 3. Check network, 4. Review logs"
        })
        return "ERROR"
    end
    -- [MSV5:image-ack] mark images as sent ONLY after a real response arrived
    if context_data.pending_image_hashes and ctx.last_sent_image_hashes then
        for _, h in ipairs(context_data.pending_image_hashes) do ctx.last_sent_image_hashes[h] = true end
    end
    -- Token usage tracking
    if response_data.usage and response_data.usage.total_tokens then
        status_server.update_status({tokens_used = response_data.usage.total_tokens})
    end

    -- 1. Extract response content FIRST
    local content = ""
    if response_data.choices and response_data.choices[1] and response_data.choices[1].message then
        content = response_data.choices[1].message.content or ""
    end
    -- Store reasoning separately for tool access (multi-stage generate, etc.)
    if response_data.full_reason and response_data.full_reason ~= "" then
        ctx:add_thought(turn, response_data.full_reason, agent_name) -- [MSV5:reasoning-echo]
    end

    -- HANDLE TIMED-OUT RESPONSES
    if response_data.timed_out then
        logger.warn(string.format("[STREAM TIMEOUT] Partial response received (%d chars). Stream timed out but content is usable.", #(content or "")))
        ui.print_warning(string.format("Stream timed out after %d chars of content. Response may be incomplete.", #(content or "")))
    end
    -- HANDLE TRUNCATED RESPONSES (max_tokens hit)
    if response_data.finish_reason == "length" then
        logger.warn(string.format("[TRUNCATED] Response hit max_tokens limit (%d chars). Consider increasing max_tokens in agent config.", #(content or "")))
        ui.print_warning(string.format("Response truncated: hit max_tokens limit (%d chars). Increase max_tokens in agent config for longer responses.", #(content or "")))
    end
    -- SELECTIVE MULTI-STAGE ROUTING (Two-phase tool invocation)
    -- [MSV4:reroute-recovered] reusable router; also called after empty-response recovery
    local function try_ms_route(c, prefix_msgs)
        local ms_router = require("agent.ms_router")
        local routed = ms_router.route(c, agent_name, agent_cfg, ctx, config, deps, turn)
        if not routed then return nil end
        if routed.action == "duplicate" or routed.action == "circuit_breaker" then
            save_state()
            return "AUTO_LOOP"
        elseif routed.action == "run" then
            local sig = multi_stage.run_multi_stage_loop(
                routed.multi_exec, agent_name, agent_cfg, routed.task_desc, routed.label,
                true, routed.intent_params, ctx, config, deps, prefix_msgs)
            save_state() -- [MSV5:ms-save-state] persist the episode summary immediately
            return sig
        end
        return nil
    end
    -- [SYNTAX-GUARD] Must run BEFORE anything is written to history and BEFORE MS routing.
    -- A non-native reply is dropped entirely; the model receives a registry-rendered
    -- instruction and the turn is retried via AUTO_LOOP.
    do
        local g = require("command_syntax").guard(ctx, agent_name, content)
        if g then
            logger.warn(string.format("[SYNTAX GUARD] %s dialect=%s where=%s attempt=%d",
            g.type, tostring(g.info.dialect), tostring(g.info.where), g.attempt))
            status_server.add_log(string.format("Turn %d: invalid tool syntax (%s), attempt %d",
            turn, tostring(g.info.dialect), g.attempt))
            ctx:add_message(agent_name, "user", g.message, "engine")
            save_state()
            if g.type == "ERROR" then
              ui.print_error("Model keeps emitting non-native tool syntax. Turn aborted.")
              return "ERROR"
            end
            return "AUTO_LOOP"
        end
    end

    -- [MSV7:ms-retain] Save assistant reasoning BEFORE MS routing so it survives ERROR.
    local _ms_hist_content = content
    if _ms_hist_content:find("||| COMMAND |||") then
        local _idx = _ms_hist_content:find("||| COMMAND |||")
        _ms_hist_content = _ms_hist_content:sub(1, _idx - 1)
    end
    _ms_hist_content = utils.trim(_ms_hist_content)
    local _ms_saved_idx = nil
    if _ms_hist_content ~= "" then
        ctx:add_message(agent_name, "assistant", _ms_hist_content)
        _ms_saved_idx = #(ctx.history[agent_name] or {})
    end
    local ms_sig = try_ms_route(content, messages)
    if ms_sig then return ms_sig end
    -- MS did not route: remove the pre-saved msg (process_turn_response will handle it)
    if _ms_saved_idx then
        local h = ctx.history[agent_name]
        if h and #h >= _ms_saved_idx and h[_ms_saved_idx].role == "assistant" then
            table.remove(h, _ms_saved_idx)
        end
    end
    -- HANDLE EMPTY RESPONSE: Strategy-pattern recovery
    if content == "" or utils.trim(content) == "" then
        logger.warn("[EMPTY RESPONSE] LLM returned empty content. Classifying failure and attempting targeted recovery...")
        local failure_reason = "UNKNOWN"
        local full_text = response_data and response_data.full_text or ""
        local full_reason = response_data and response_data.full_reason or ""
        local interrupted = response_data and response_data.interrupted or false

        if full_text == "" and full_reason == "" and not interrupted then
            failure_reason = "SERVER_DONE_IMMEDIATE"
            logger.warn("[FAILURE CLASSIFIER] Server sent [DONE] immediately without generating any tokens.")
        elseif err and type(err) == "table" and err.type == "CONTEXT_EXCEEDED" then
            failure_reason = "CONTEXT_OVERFLOW"
            logger.warn("[FAILURE CLASSIFIER] Context overflow detected.")
        elseif full_reason ~= "" and full_text == "" then
            failure_reason = "THINKING_ONLY"
            logger.warn("[FAILURE CLASSIFIER] Model produced thinking-only output (reasoning present, no visible content). Stream-level fallback should have handled this.")
        elseif err and (err == "HTTP 408" or err == "HTTP 504" or err:match("timeout") or err:match("TIMEOUT")) then
            failure_reason = "NETWORK_TIMEOUT"
            logger.warn("[FAILURE CLASSIFIER] Network timeout detected.")
        elseif interrupted then
            failure_reason = "USER_INTERRUPT"
            logger.warn("[FAILURE CLASSIFIER] Generation was interrupted by user.")
        end

        logger.info(string.format("[FAILURE CLASSIFIER] Classified as: %s", failure_reason))

        local recovered_content, recovered_messages, recovered_err = multi_stage.recover_from_empty_response(
            ctx, agent_name, agent_cfg, config, messages, err, response_data, failure_reason, deps
        )

        if not recovered_content or utils.trim(recovered_content) == "" then
            logger.error(string.format("[EMPTY RESPONSE] Failed after recovery attempts (reason: %s). Giving up.", failure_reason))
            ui.print_error(string.format("LLM consistently returning empty responses (classified: %s). Please check your LLM server.", failure_reason))
            return "ERROR"
        end

        content = recovered_content
        messages = recovered_messages
        err = recovered_err
        -- [MSV4:reroute-recovered] recovered content must also pass through MS
        local ms_sig2 = try_ms_route(content, messages)
        if ms_sig2 then return ms_sig2 end
    end

    -- 2. Process turn response
    local result = ctx:process_turn_response(agent_name, content, executor)
    -- Log key events
    if result.type == "EXECUTED" then
        status_server.add_log(string.format("Turn %d: Tool executed (%s)", turn, result.tool_name or "unknown"))
    elseif result.type == "ERROR" then
        status_server.add_log(string.format("Turn %d: Tool error - %s", turn, result.message or "unknown"))
    end


    -- 3. Handle result
    if result.type == "COMPLETED" then
        return "PIPELINE_NEXT_STAGE"
    elseif result.type == "ERROR" then
        logger.error("Agent execution error: " .. (result.message or "Unknown error"))
        return "ERROR"
    elseif result.type == "CIRCUIT_BREAKER" then
        logger.warn(string.format("[CIRCUIT BREAKER] Tool in cooldown. Message injected into history."))
        save_state()
        return "AUTO_LOOP"
    elseif result.type == "DUPLICATE" then
        logger.warn(string.format("[DEDUP] Blocked duplicate command. Message injected into history."))
        save_state()
        return "AUTO_LOOP"
    elseif result.type == "RETRY" then
        logger.warn(string.format("[RETRY] Command validation failed: %s", result.message or "unknown"))
        ctx:add_message(agent_name, "user", result.message)
        save_state()
        return "AUTO_LOOP"
    elseif result.type == "EXECUTED" then
        save_state()
        return "AUTO_LOOP"
    end

    save_state()

    -- Conversation
    return nil
end

return M
