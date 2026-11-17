local socket = require("socket")
local ui = require("ui")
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
function M._prune_oldest(history)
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
        M._prune_oldest(history)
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
        M._prune_oldest(history)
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
-- ============================================================================
-- [MSV2:runner-v2] MULTI-STAGE EPISODE RUNNER
-- KV CONTRACT (tests: __tests__/test_ms_kv.lua, agent/__tests__/test_multi_stage_kv_cache.lua):
--   1. prefix built ONCE (or reused from turn.lua) and NEVER mutated.
--   2. Everything else is APPENDED to tail.
--   3. No chat_template_kwargs toggling mid-episode.
--   4. Exit = truncate history to checkpoint + exactly ONE summary message.
-- ============================================================================
local WORKER_MODE_NOTICE = [[
[WORKER MODE - MULTI-STAGE EPISODE]
You are now inside an isolated worker episode. The global tool-invocation rules
(||| COMMAND ||| markers, one command per turn) DO NOT apply to the messages below.
Each following message defines one stage and its own output format.
Follow ONLY the format requested by the latest stage message.
Never emit ||| COMMAND ||| markers inside this episode.]]
-- [MSV5:worker-reasoning] keep the worker's own thinking in the append-only tail
local function _append_assistant(tail, content, rd, agent_cfg)
    local reason = (rd and rd.full_reason) or ""
    if reason ~= "" and (not agent_cfg or agent_cfg.multi_stage_reasoning_echo ~= false) then
        local cap = (agent_cfg and agent_cfg.multi_stage_reasoning_chars) or 4000
        if #reason > cap then reason = require("utils").utf8_safe_truncate(reason, cap) .. "...[truncated]" end
        content = "<thinking>\n" .. reason .. "\n</thinking>\n" .. content
    end
    table.insert(tail, { role = "assistant", content = content })
end
local function _stage_request(deps, agent_cfg, full_messages, agent_name, stage_label)
    local printer = deps.utils.stream_token_printer(agent_cfg)
    local rd, err = deps.llm.send_request(agent_cfg, full_messages, { on_token = printer })
    deps.utils.flush_stream_buffer(printer)
    return rd, err
end
-- Returns content, response_data or nil,abort_reason
local function _stage_call(deps, agent_cfg, full_messages, agent_name, label, stage, status_server, tail, prefix)
    local max_tries = 2
    local attempt = 1
    local steered = 0 -- [MSV5:episode-steering]
    while attempt <= max_tries do
        status_server.poll()
        if status_server.is_cancel_requested() then return nil, nil, "Cancelled via status server" end
        local rd, err = _stage_request(deps, agent_cfg, full_messages, agent_name, stage)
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
function M.run_multi_stage_loop(multi_exec, agent_name, agent_cfg, last_user_msg, label, skip_intent, intent_params, ctx, config, deps, prefix_messages)
    label = label or "MULTI-STAGE"
    local status_server = require("status_server")
    local tool_registry = require("tool_registry")
    local history = ctx.history[agent_name] or {}
    local checkpoint = #history
    -- [MSV2:prefix-reuse] reuse the exact messages of the last main-lane request when provided
    local prefix
    if prefix_messages and #prefix_messages > 0 then
        prefix = prefix_messages
    else
        local limits = config.LIMITS
        local available_tokens = limits.MAX_CONTEXT - limits.RESERVED_OUTPUT - limits.SYSTEM_PROMPT_ESTIMATE
        prefix = ctx:build_context(agent_name, agent_cfg, available_tokens).messages
    end
    local prefix_len = #prefix
    -- [MSV2:cache-metrics] cheap prefix fingerprint for cache-hit diagnostics
    do
        local h, chars = 5381, 0
        for i = 1, prefix_len do
            local c = prefix[i].content
            local n = type(c) == "string" and #c or 0
            chars = chars + n
            h = (h * 33 + n + i) % 4294967295
        end
        deps.logger.info(string.format("[%s] prefix fingerprint=%08x msgs=%d chars=%d", label, h, prefix_len, chars))
    end
    local tail = {}
    local last_worker_context = nil
    local llm_calls = 0
    local total_prompt, total_cached, total_completion = 0, 0, 0 -- [MSV3:episode-metrics]
    local last_executed_cmd = nil
    local last_signal = nil -- [MSV3:signal-prop] terminal tool signals must survive the episode
    local last_exec_ok = false -- [MSV3:dedup-ok] failed executions must not poison dedup
    table.insert(tail, { role = "user", content = WORKER_MODE_NOTICE })
    local profile = (intent_params and intent_params.profile) or {}
    local tool_name0 = (intent_params and intent_params.tool_name) or (multi_exec.intent and multi_exec.intent.TOOL) or "unknown"
    local manifest0 = tool_registry.get_manifest(tool_name0)
    local ms0 = manifest0 and manifest0.ms or {}
    local step
    local episode_active = false -- [MSV5:episode-active] true only when start_readonly really ran
    -- [MSV4:mixed-episode] multi-step episodes also for mutating tools with policy.max_steps>1
    local ep_pol = profile.policy or ms0.policy or {}
    local episode_mode = ((profile.read_only or ms0.read_only) or (ep_pol.max_steps or 1) > 1)
        and skip_intent and intent_params
        and intent_params.initial_payload and multi_exec.start_readonly
    if episode_mode then
        -- [MSV5:ro-bare-generic] empty args would hit lazy-docs; {} only when it validates
        local ro_payload = intent_params.initial_payload
        local parsers0 = require("multi_stage_executor.parsers")
        if ro_payload == "" and parsers0.validate_payload(tool_name0, "{}") then
          ro_payload = "{}"
        end
        if ro_payload == "" then
          -- required args unknown: generate the payload first (never execute blind)
          step = multi_exec:start_task_with_intent(last_user_msg, ctx.file_tree or "",
            intent_params.tool_name, intent_params.payload_hint, intent_params.success_criteria, intent_params.file_path)
        else
          -- [MSV6:ro-target] first_line target must survive into the episode payload
          if profile.target == "first_line" and intent_params.file_path and intent_params.file_path ~= "" then
            if ro_payload:sub(1, #intent_params.file_path) ~= intent_params.file_path then
              ro_payload = intent_params.file_path .. "\n" .. ro_payload
            end
          end
          step = multi_exec:start_readonly(last_user_msg, intent_params.tool_name, ro_payload, profile)
          episode_active = true
        end
        multi_exec.episode_tools = intent_params.episode_tools -- [MSV3:multi-tool]
    elseif skip_intent and intent_params then
        step = multi_exec:start_task_with_intent(last_user_msg, ctx.file_tree or "",
            intent_params.tool_name, intent_params.payload_hint, intent_params.success_criteria, intent_params.file_path)
    else
        step = multi_exec:start_task(last_user_msg, ctx.file_tree or "")
    end
    -- [MSV4:policy-after-start] start_* calls reset(); assign policy AFTER them
    multi_exec.episode_policy = profile.policy or ms0.policy or {}
    local abort_reason = nil
    local saved_max_tokens = agent_cfg.params and agent_cfg.params.max_tokens -- [MSV3:length-recover]
    while step.stage ~= "done" and step.stage ~= "error" do
        status_server.poll()
        if status_server.is_cancel_requested() then abort_reason = "Cancelled via status server"; break end
        if step.stage == "intent" or step.stage == "generate" or step.stage == "review" then
            if step.system_context and step.system_context ~= last_worker_context then
                table.insert(tail, { role = "user", content = "<worker_context>\n" .. step.system_context .. "\n</worker_context>" })
                last_worker_context = step.system_context
            end
            table.insert(tail, { role = "user", content = step.prompt })
            local full_messages = {}
            for i = 1, prefix_len do full_messages[i] = prefix[i] end
            for i = 1, #tail do full_messages[#full_messages + 1] = tail[i] end
            deps.logger.info(string.format("[%s %s] LLM call #%d (prefix=%d msgs, tail=%d msgs)", label, step.stage, llm_calls + 1, prefix_len, #tail))
            ui.print_ai_prompt(agent_name, step.stage)
            status_server.update_status({ agent_name = agent_name, current_stage = label .. ":" .. tostring(step.stage), state = "running" }) -- [MSV6:episode-status]
            local content, rd, why = _stage_call(deps, agent_cfg, full_messages, agent_name, label, step.stage, status_server, tail, prefix)
            llm_calls = llm_calls + 1
            if not content then abort_reason = why; break end
            if rd and rd.usage and multi_exec.account_usage then
                local cached = rd.usage.prompt_tokens_details and rd.usage.prompt_tokens_details.cached_tokens
                multi_exec:account_usage(rd.usage.prompt_tokens, rd.usage.completion_tokens, cached)
                total_prompt = total_prompt + (tonumber(rd.usage.prompt_tokens) or 0)
                total_cached = total_cached + (tonumber(cached) or 0)
                total_completion = total_completion + (tonumber(rd.usage.completion_tokens) or 0)
            end
            if rd and rd.usage and rd.usage.prompt_tokens_details then
                deps.logger.info(string.format("[%s] cache: cached_tokens=%s prompt_tokens=%s",
                    label, tostring(rd.usage.prompt_tokens_details.cached_tokens), tostring(rd.usage.prompt_tokens)))
            end
            _append_assistant(tail, content, rd, agent_cfg) -- [MSV5:worker-reasoning]
            step = multi_exec:feed_response(content)
            if multi_exec.save_state then multi_exec:save_state() end
        elseif step.stage == "next_action" then
            table.insert(tail, { role = "user", content = step.prompt })
            local full_messages = {}
            for i = 1, prefix_len do full_messages[i] = prefix[i] end
            for i = 1, #tail do full_messages[#full_messages + 1] = tail[i] end
            ui.print_ai_prompt(agent_name, "next_action")
            status_server.update_status({ agent_name = agent_name, current_stage = label .. ":next_action", state = "running" }) -- [MSV6:episode-status]
            local content, rd, why = _stage_call(deps, agent_cfg, full_messages, agent_name, label, "next_action", status_server, tail, prefix)
            llm_calls = llm_calls + 1
            if not content then abort_reason = why; break end
            if rd and rd.usage and multi_exec.account_usage then
                local cached = rd.usage.prompt_tokens_details and rd.usage.prompt_tokens_details.cached_tokens
                multi_exec:account_usage(rd.usage.prompt_tokens, rd.usage.completion_tokens, cached)
                total_prompt = total_prompt + (tonumber(rd.usage.prompt_tokens) or 0)
                total_cached = total_cached + (tonumber(cached) or 0)
                total_completion = total_completion + (tonumber(rd.usage.completion_tokens) or 0)
            end
            _append_assistant(tail, content, rd, agent_cfg) -- [MSV5:worker-reasoning]
            step = multi_exec:feed_next_action(content)
        elseif step.stage == "execute" then
            deps.logger.info(string.format("[%s EXECUTE] Tool: %s", label, step.tool))
            last_executed_cmd = step.tool .. ":" .. step.payload
            -- [MSV4:sanitize-parity] shared sanitizer + tool authorization (same rules as direct lane)
            do
              local _tn = deps.utils.trim(last_executed_cmd:match("^([^:]+)") or "")
              local _args = last_executed_cmd:sub(#_tn + 2)
              local _acfg = ctx.config and ctx.config.AGENTS and ctx.config.AGENTS[agent_name]
              if _acfg and _acfg.allowed_tools and not tool_registry.is_tool_allowed(_acfg, _tn) then
                step = { stage = "error", message = "Command rejected: Unauthorized tool '" .. _tn .. "'." }
                break
              end
              if _tn == "shell" then
                local sok, serr = require("command_executor").sanitize_shell_command(_args)
                if not sok then
                  step = { stage = "error", message = "Command rejected: " .. tostring(serr) }
                  break
                end
              end
            end
            -- [MSV4:per-step-policy] resolve CURRENT tool manifest (tool may switch mid-episode)
            local cur_mf = tool_registry.get_manifest(step.tool)
            local cur_ms = (cur_mf and cur_mf.ms) or {}
            local cur_pol = cur_ms.policy or profile.policy or ms0.policy or {}
            local cur_ro = cur_ms.read_only or false
            multi_exec.episode_policy = cur_pol -- [MSV5:per-step-retry] executor must see CURRENT tool policy
            if cur_pol.hitl_on_mutate and not cur_ro then
                local ui_sec = require("ui.security_prompt")
                local allowed, reason = ui_sec.confirm(agent_name .. " wants to execute " .. step.tool, "n")
                if not allowed then
                    step = { stage = "error", message = "Denied by user: " .. tostring(reason) }
                    break
                end
            end
            -- [MSV3:docs-clean] worker already has generate_hint; skip first-call docs noise
            ctx._tools_first_call_seen = ctx._tools_first_call_seen or {}
            ctx._tools_first_call_seen[step.tool] = true
            local execution_timeout = (agent_cfg.multi_stage_execution_timeout or 120)
            local ok, res = pcall(function()
                local start_time = socket.gettime()
                local result = deps.registry.execute(last_executed_cmd, ctx, agent_name)
                local elapsed = socket.gettime() - start_time
                if elapsed > execution_timeout then
                    deps.logger.warn(string.format("[%s EXECUTE] Tool '%s' took %.1fs (threshold: %ds)", label, step.tool, elapsed, execution_timeout))
                end
                return result
            end)
            local exec_result = ok and res or { output = "[EXECUTION ERROR]: " .. tostring(res), signal = "ERROR" }
            -- [MSV3:signal-prop] remember terminal signals (delegate_plan / task_complete)
            if type(exec_result) == "table" and exec_result.signal then
              last_signal = exec_result.signal
            end
            -- [MSV5:classify-verdict] use single-source classify_result (pcall no longer swallows verdict)
            do
              local _reg2 = require("tool_registry")
              local m_ok, cerr = _reg2.classify_result(step.tool, exec_result)
              if not m_ok then deps.logger.info(string.format("[%s] classify: %s", label, tostring(cerr))) end
              last_exec_ok = m_ok
            end
            -- [MSV4:denied-detect] denial is NOT success: no dedup, no CB reset, honest summary
            local exec_denied = false
            if type(exec_result) == "table" then
              local _sig = tostring(exec_result.signal or "")
              local _out = tostring(exec_result.output or "")
              if _sig == "DENIED" or _out:find("[SECURITY DENY]", 1, true) or _out:find("Command execution DENIED", 1, true) then
                exec_denied = true
                last_exec_ok = false
              end
            end
            -- [MSV2:observe] tool-specific live observation appended to tail
            local observe_fn = cur_ms.observe or profile.observe or ms0.observe -- [MSV4:per-step-policy]
            local observation = nil
            local observation_multipart_sent = false -- [MSV3:mcp-visual]
            if type(observe_fn) == "function" then
                local ook, ores = pcall(observe_fn, ctx, exec_result)
                if ook and ores then
                    if type(ores) == "table" then
                        observation = ores.text or ""
                        -- [MSV6:observe-cap] observe bypasses the MCP wrapper truncation; cap it here
                        do
                            local lim = ctx.config and ctx.config.LIMITS
                            local max_chars = math.floor(((lim and lim.MCP_MAX_OUTPUT_TOKENS) or 4000) * ((lim and lim.CHARS_PER_TOKEN) or 3.5))
                            if #observation > max_chars then
                                observation = observation:sub(1, max_chars) .. "\n...[OBSERVATION TRUNCATED]"
                            end
                        end
                        if ores.images and #ores.images > 0 then
                            local parts = { { type = "text", text = "<observation>\n" .. observation .. "\n</observation>" } }
                            for _, img in ipairs(ores.images) do
                                table.insert(parts, { type = "image_url", image_url = { url = "data:" .. (img.mime_type or "image/png") .. ";base64," .. img.base64_data } })
                            end
                            table.insert(tail, { role = "user", content = parts })
                            observation = nil -- already in tail as multipart
                            observation_multipart_sent = true
                            -- [MSV4:observe-queue] observe images must also reach the main lane
                            local queued = 0 -- [MSV5:image-queue-honesty]
                            if ctx.add_image then
                                for _, img in ipairs(ores.images) do
                                    if ctx:add_image(img.base64_data, img.mime_type) then queued = queued + 1 end
                                end
                            end
                            multi_exec._visual_images = (multi_exec._visual_images or 0) + #ores.images
                            multi_exec._visual_queued = (multi_exec._visual_queued or 0) + queued -- [MSV5:image-queue-honesty]
                        end
                    else
                        observation = tostring(ores)
                    end
                end
            end
            -- [MSV3:mcp-visual] tool-produced images reach the worker even without an observe hook
            if type(exec_result) == "table" and exec_result.images and #exec_result.images > 0 and not observation_multipart_sent then
              local note = "[visual result: " .. #exec_result.images .. " image(s) attached]"
              local parts = { { type = "text", text = "<observation>\n" .. note .. "\n</observation>" } }
              for _, img in ipairs(exec_result.images) do
                table.insert(parts, { type = "image_url", image_url = { url = "data:" .. (img.mime_type or "image/png") .. ";base64," .. img.base64_data } })
              end
              table.insert(tail, { role = "user", content = parts })
              local queued2 = 0 -- [MSV5:image-queue-honesty]
              if ctx.add_image then
                for _, img in ipairs(exec_result.images) do
                  if ctx:add_image(img.base64_data, img.mime_type) then queued2 = queued2 + 1 end
                end
              end
              multi_exec._visual_images = (multi_exec._visual_images or 0) + #exec_result.images
              multi_exec._visual_queued = (multi_exec._visual_queued or 0) + queued2 -- [MSV5:image-queue-honesty]
              if not observation or observation == "" then observation = note end
            end
            if observation and observation ~= "" then
                table.insert(tail, { role = "user", content = "<observation>\n" .. observation .. "\n</observation>" })
            end
            if exec_denied then
                -- [MSV4:denied-done] finish honestly without review/retry
                step = { stage = "done", denied = true, iterations = multi_exec.iteration or 1,
                    result = "[NOT EXECUTED] " .. tostring(exec_result.output or "") }
            elseif episode_active then -- [MSV5:episode-active]
                step = multi_exec:feed_readonly_result(exec_result, observation)
            else
                if observation and multi_exec.attach_observation then
                    multi_exec:attach_observation(observation)
                end
                step = multi_exec:feed_execution_result(exec_result)
            end
            if multi_exec.save_state then multi_exec:save_state() end
        else
            abort_reason = "Unknown stage: " .. tostring(step.stage)
            break
        end
    end
    if abort_reason then step = { stage = "error", message = abort_reason } end
    -- [MSV3:episode-metrics] one line per episode for acceptance reporting
    do
      local hit = total_prompt > 0 and math.floor(100 * total_cached / total_prompt) or 0
      deps.logger.info(string.format(
        "[%s] episode metrics: llm_calls=%d steps=%d prompt=%d cached=%d(%d%%) completion=%d outcome=%s",
        label, llm_calls, (step.iterations or 0), total_prompt, total_cached, hit, total_completion, tostring(step.stage)))
    end
    -- [MSV4:tokens-restore] restore even when original was nil
    if agent_cfg.params then
      agent_cfg.params.max_tokens = saved_max_tokens
    end
    -- === ROLLBACK ===
    while #history > checkpoint do table.remove(history) end
    local tool_name = multi_exec.intent and multi_exec.intent.TOOL or tool_name0
    if step.stage == "done" then
        deps.logger.info(string.format("[%s] Completed in %d iterations, %d LLM calls.", label, step.iterations or 0, llm_calls))
        local result_summary
        if type(profile.crystallize or ms0.crystallize) == "function" then
            local cok, cres = pcall(profile.crystallize or ms0.crystallize, multi_exec)
            result_summary = (cok and type(cres) == "string") and cres or tostring(step.result or "")
        elseif multi_exec.get_crystallized and (episode_active or step.unfinished) then -- [MSV5:episode-active]
            result_summary = multi_exec:get_crystallized()
        else
            result_summary = tostring(step.result or "")
        end
        -- [MSV5:intent-echo] preserve the agent's own rationale for this operation
        local intent_line = intent_params and intent_params.reasoning_excerpt
        if intent_line and intent_line ~= "" then
            result_summary = "Agent intent: " .. intent_line .. "\n" .. result_summary
        end
        if #result_summary > 6000 then
            result_summary = result_summary:sub(1, 6000) .. '\n...[TRUNCATED - full transcript on disk]'
        end
        -- [MSV5:cb-per-tool] record failures per tool; reset only the tool that really succeeded
        if ctx.record_ms_outcome then
            for t, c in pairs(multi_exec.tool_failures or {}) do
                if c > 0 and t ~= tool_name then ctx:record_ms_outcome(t, false, c) end
            end
            local own = (multi_exec.tool_failures or {})[tool_name] or 0
            ctx:record_ms_outcome(tool_name, last_exec_ok, last_exec_ok and 0 or math.max(own, 1))
        end
        -- [MSV5:per-step-dedup] record under the LAST executed tool's own dedup policy
        local last_tool_name = last_executed_cmd and (last_executed_cmd:match("^([^:]+)") or tool_name) or tool_name
        local last_ms = (tool_registry.get_manifest(last_tool_name) or {}).ms or {}
        local dedup_policy = last_ms.dedup or profile.dedup or ms0.dedup or "exact"
        if dedup_policy ~= "none" and last_executed_cmd and last_exec_ok and ctx.add_executed_command then
            ctx:add_executed_command(last_executed_cmd)
            if dedup_policy == "target" and ctx.add_ms_executed then
                local fp = multi_exec.file_path
                ctx:add_ms_executed(last_tool_name .. ((fp and fp ~= "") and (":" .. fp) or ""))
                if fp and fp ~= "" and ctx.mark_file_mutated then ctx:mark_file_mutated(fp) end -- [MSV7:self-invalidate]
            end
        end
        local status_line
        if step.denied then
          status_line = "OPERATION WAS NOT EXECUTED (DENIED by user or security policy). Do NOT claim success. Choose a different approach or ask the user."
        elseif last_signal == "PIPELINE_NEXT_STAGE" then
          status_line = "STAGE ADVANCE REQUESTED. DO NOT REPEAT THIS OPERATION."
        elseif step.unfinished then
            status_line = "STATUS: PARTIAL/UNFINISHED (budget or iteration limit). Verify the result before relying on it. DO NOT REPEAT THIS OPERATION blindly."
        elseif profile.read_only or ms0.read_only then
            status_line = "OPERATION COMPLETED SUCCESSFULLY. DO NOT REPEAT THIS OPERATION."
        elseif (profile.mutation_domain or ms0.mutation_domain) == "external" then -- [MSV5:mutation-domain]
            status_line = "OPERATION EXECUTED SUCCESSFULLY (external state changed; this tool did NOT write local files). DO NOT REPEAT THIS OPERATION."
        else
            status_line = "CHANGE HAS BEEN APPLIED TO DISK SUCCESSFULLY. DO NOT REPEAT THIS OPERATION."
        end
        ctx:add_message(agent_name, "system", string.format(
            "[MULTI-STAGE RESULT] Tool: %s. Iterations: %d.\n%s\n%s",
            tool_name, step.iterations or 0, status_line, result_summary), "engine") -- [MSV4:msg-kind]
        if multi_exec.save_state then multi_exec:save_state() end
        -- [MSV3:signal-prop] propagate terminal signal instead of swallowing it
        if last_signal == "PIPELINE_NEXT_STAGE" then
          deps.logger.info(string.format("[%s] Terminal signal PIPELINE_NEXT_STAGE propagated.", label))
          return "PIPELINE_NEXT_STAGE"
        end
        return "AUTO_LOOP"
    else
        deps.logger.error(string.format("[%s] Error: %s. Rolling back to checkpoint.", label, tostring(step.message)))
        if ctx.record_ms_outcome then
            for t, c in pairs(multi_exec.tool_failures or {}) do -- [MSV5:cb-per-tool]
                if c > 0 and t ~= tool_name then ctx:record_ms_outcome(t, false, c) end
            end
            local own = (multi_exec.tool_failures or {})[tool_name] or 0
            ctx:record_ms_outcome(tool_name, false, math.max(own, 1))
        end
        -- [MSV3:partial-visible] never hide executions that already ran before the failure
        local err_summary = string.format("[MULTI-STAGE ERROR] Tool: %s. Failed: %s", tool_name, tostring(step.message))
        local applied = multi_exec.execution_results and #multi_exec.execution_results or 0
        if applied > 0 and multi_exec.get_accumulated_result then
          local acc = multi_exec:get_accumulated_result()
          if #acc > 2000 then acc = acc:sub(1, 2000) .. "\n...[truncated]" end
          err_summary = err_summary .. string.format(
            "\nWARNING: %d execution(s) already ran before the failure. Disk/external state MAY be partially changed. Verify before retrying.\n%s",
            applied, acc)
        end
        ctx:add_message(agent_name, "system", err_summary, "engine") -- [MSV4:msg-kind]
        return "ERROR"
    end
end
return M