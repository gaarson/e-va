local socket = require("socket")
local M = {}
-- Deep copy a table (handles nested tables, not circular refs)
function M.deep_copy_table(t)
    if type(t) ~= "table" then return t end
    local copy = {}
    for k, v in pairs(t) do
        copy[k] = M.deep_copy_table(v)
    end
    return copy
end
-- [MSV6:prune-direction] remove the OLDEST non-anchor message; never eat the current task
function M.prune_oldest(history)
    local idx = 1
    local first = history[1]
    if first and first.role == "user" and type(first.content) == "string" and first.content:match("^TASK:") then
        idx = 2
    end
    if idx > #history then return false end
    table.remove(history, idx)
    return true
end
-- Recovery Strategy Pattern: each strategy returns (content, messages_mutated, err)
-- or (nil, messages, err) if it doesn't apply or fails.
local function strategy_context_overflow(state)
    if state.failure_reason ~= "CONTEXT_OVERFLOW" then return nil, state.messages, state.err end
    state.logger.info(string.format("[RECOVERY %d/%d] CONTEXT_OVERFLOW: Aggressively pruning history before retry...", state.attempt, state.max_attempts))
    local history = state.ctx.history[state.agent_name] or {}
    local max_remove = 5
    local removed = 0
    while removed < max_remove and #history > 3 do
        M.prune_oldest(history)
        removed = removed + 1
    end
    state.pruned_count = state.pruned_count + removed
    state.logger.info(string.format("[RECOVERY] Pruned %d messages from history.", removed))
    local new_val = state.context_optimizer.shrink_max_tokens(state.agent_cfg, state.config.AGENT_DEFAULTS.min_max_tokens or 1024)
    state.logger.info(string.format("[RECOVERY] Reduced max_tokens to %d", new_val))
    -- Rebuild messages from pruned history
    local limits = state.config.LIMITS
    local available_tokens = limits.MAX_CONTEXT - limits.RESERVED_OUTPUT - limits.SYSTEM_PROMPT_ESTIMATE
    local context_data = state.ctx:build_context(state.agent_name, state.agent_cfg, available_tokens)
    local new_messages = context_data.messages
    local printer = state.utils.stream_token_printer(state.agent_cfg)
    local rd, e = state.llm.send_request(state.agent_cfg, new_messages, { on_token = printer })
    state.utils.flush_stream_buffer(printer)
    if rd and rd.choices and rd.choices[1] and rd.choices[1].message then
        return rd.choices[1].message.content, new_messages, e
    end
    return nil, new_messages, e
end
local function strategy_network_timeout(state)
    if state.failure_reason ~= "NETWORK_TIMEOUT" then return nil, state.messages, state.err end
    state.logger.info(string.format("[RECOVERY %d/%d] NETWORK_TIMEOUT: Retrying with increased delay (10s)...", state.attempt, state.max_attempts))
    socket.sleep(10)
    local printer = state.utils.stream_token_printer(state.agent_cfg)
    local rd, e = state.llm.send_request(state.agent_cfg, state.messages, { on_token = printer })
    state.utils.flush_stream_buffer(printer)
    if rd and rd.choices and rd.choices[1] and rd.choices[1].message then
        return rd.choices[1].message.content, state.messages, e
    end
    return nil, state.messages, e
end
local function strategy_blind_retry(state)
    if state.failure_reason ~= "SERVER_DONE_IMMEDIATE" and state.failure_reason ~= "UNKNOWN" then return nil, state.messages, state.err end
    state.logger.info(string.format("[RECOVERY %d/%d] %s: Blind retry with same messages (2s delay)...", state.attempt, state.max_attempts, state.failure_reason))
    socket.sleep(2)
    local printer = state.utils.stream_token_printer(state.agent_cfg)
    local rd, e = state.llm.send_request(state.agent_cfg, state.messages, { on_token = printer })
    state.utils.flush_stream_buffer(printer)
    if rd and rd.choices and rd.choices[1] and rd.choices[1].message then
        return rd.choices[1].message.content, state.messages, e
    end
    return nil, state.messages, e
end
local function strategy_smart_continuation(state)
    state.logger.info(string.format("[RECOVERY %d/%d] Generating smart continuation prompt...", state.attempt, state.max_attempts))
    local msgs = M.deep_copy_table(state.messages)
    local smart_prompt
    if state.optimizer and type(state.optimizer.generate_continuation_prompt) == "function" then
        smart_prompt = state.optimizer.generate_continuation_prompt(state.ctx, state.config)
    end
    if smart_prompt then
        state.logger.info("[SMART CONTINUATION] Using optimizer-generated prompt: " .. smart_prompt:sub(1, 80) .. "...")
        table.insert(msgs, { role = "user", content = smart_prompt })
    else
        local fallback = (state.config.CONTEXT_FLOW and state.config.CONTEXT_FLOW.command_flow and state.config.CONTEXT_FLOW.command_flow.continuation_prompt) or "Please continue with the task."
        state.logger.info("[SMART CONTINUATION] Optimizer unavailable, using fallback: " .. fallback)
        table.insert(msgs, { role = "user", content = fallback })
    end
    local printer = state.utils.stream_token_printer(state.agent_cfg)
    local rd, e = state.llm.send_request(state.agent_cfg, msgs, { on_token = printer })
    state.utils.flush_stream_buffer(printer)
    if rd and rd.choices and rd.choices[1] and rd.choices[1].message then
        return rd.choices[1].message.content, msgs, e
    end
    return nil, msgs, e
end
local function strategy_final_context_reduction(state)
    -- Only if we haven't already pruned in context_overflow
    if state.pruned_count > 0 then return nil, state.messages, state.err end
    state.logger.info(string.format("[RECOVERY %d/%d] Final attempt: Reducing context by removing last 5 history messages...", state.attempt, state.max_attempts))
    local history = state.ctx.history[state.agent_name] or {}
    local max_remove = 5
    local removed = 0
    while removed < max_remove and #history > 3 do
        M.prune_oldest(history)
        removed = removed + 1
    end
    state.pruned_count = state.pruned_count + removed
    state.logger.info(string.format("[RECOVERY] Pruned %d additional messages from history.", removed))
    local new_val = state.context_optimizer.shrink_max_tokens(state.agent_cfg, state.config.AGENT_DEFAULTS.min_max_tokens or 1024)
    state.logger.info(string.format("[RECOVERY] Reduced max_tokens to %d", new_val))
    local limits = state.config.LIMITS
    local available_tokens = limits.MAX_CONTEXT - limits.RESERVED_OUTPUT - limits.SYSTEM_PROMPT_ESTIMATE
    local context_data = state.ctx:build_context(state.agent_name, state.agent_cfg, available_tokens)
    local new_messages = context_data.messages
    local printer = state.utils.stream_token_printer(state.agent_cfg)
    local rd, e = state.llm.send_request(state.agent_cfg, new_messages, { on_token = printer })
    state.utils.flush_stream_buffer(printer)
    if rd and rd.choices and rd.choices[1] and rd.choices[1].message then
        return rd.choices[1].message.content, new_messages, e
    end
    return nil, new_messages, e
end
-- Dispatcher: only APPLICABLE strategies consume the attempt budget.
function M.recover_from_empty_response(ctx, agent_name, agent_cfg, config, messages, err, response_data, failure_reason, deps)
    local state = {
        ctx = ctx,
        agent_name = agent_name,
        agent_cfg = agent_cfg,
        config = config,
        messages = messages,
        err = err,
        response_data = response_data,
        failure_reason = failure_reason,
        attempt = 0,
        max_attempts = 3,
        pruned_count = 0,
        logger = deps.logger,
        utils = deps.utils,
        llm = deps.llm,
        context_optimizer = deps.context_optimizer,
        optimizer = deps.optimizer,
    }
    -- Each entry declares WHEN it applies. Non-applicable strategies are skipped
    -- entirely and must NOT increment state.attempt.
    local specific_strategies = {
        { fn = strategy_context_overflow, reasons = { CONTEXT_OVERFLOW = true } },
        { fn = strategy_network_timeout,  reasons = { NETWORK_TIMEOUT = true } },
        { fn = strategy_blind_retry,      reasons = { SERVER_DONE_IMMEDIATE = true, UNKNOWN = true, THINKING_ONLY = true } },
    }
    local fallback_strategies = {
        strategy_smart_continuation,
        strategy_final_context_reduction,
    }
    -- [MSV2:user-interrupt] never blind-retry a user interruption
    if failure_reason == "USER_INTERRUPT" then return nil, messages, err end
    local function try(fn)
        state.attempt = state.attempt + 1
        local content, new_msgs, new_err = fn(state)
        if content and deps.utils.trim(content) ~= "" then
            deps.logger.info(string.format("[EMPTY RESPONSE] Recovery successful after %d attempt(s)!", state.attempt))
            return true, content, new_msgs, new_err
        end
        return false
    end
    for _, s in ipairs(specific_strategies) do
        if s.reasons[state.failure_reason] then
            if state.attempt >= state.max_attempts then break end
            local ok, content, new_msgs, new_err = try(s.fn)
            if ok then return content, new_msgs, new_err end
        end
    end
    for _, fn in ipairs(fallback_strategies) do
        if state.attempt >= state.max_attempts then break end
        local ok, content, new_msgs, new_err = try(fn)
        if ok then return content, new_msgs, new_err end
    end
    return nil, messages, err
end

return M