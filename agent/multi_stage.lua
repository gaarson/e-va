local socket = require("socket")
local ui = require("ui")

local recovery     = require("agent.recovery")
local stage_call   = require("agent.stage_call")
local execute_stage = require("agent.execute_stage")
local finalize_mod  = require("agent.finalize")

local M = {}

-- ============================================================================
-- RE-EXPORTS (tests call these directly on the module)
-- ============================================================================
M.deep_copy_table          = recovery.deep_copy_table
M._prune_oldest            = recovery.prune_oldest
M.recover_from_empty_response = recovery.recover_from_empty_response

function M.run_multi_stage_loop(multi_exec, agent_name, agent_cfg, last_user_msg, label, skip_intent, intent_params, ctx, config, deps, prefix_messages)
    label = label or "MULTI-STAGE"
    local status_server = require("status_server")
    local tool_registry = require("tool_registry")
    -- Materialise the agent's history table BEFORE capturing it.
    -- `ctx.history[agent_name] or {}` used to return a throwaway table that was never
    -- written back into ctx.history, so every message appended during the episode was
    -- silently discarded and `checkpoint` was frozen at 0 (breaking the
    -- "truncate to checkpoint" contract documented in agent/stage_call.lua).
    if not ctx.history[agent_name] then ctx.history[agent_name] = {} end
    local history = ctx.history[agent_name]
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
    table.insert(tail, { role = "user", content = stage_call.WORKER_MODE_NOTICE })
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

    -- === SHARED EPISODE STATE (mutated by execute_stage / finalize) ===
    local ep = {
        step = step,
        label = label,
        agent_name = agent_name,
        ctx = ctx,
        deps = deps,
        agent_cfg = agent_cfg,
        multi_exec = multi_exec,
        tool_registry = tool_registry,
        status_server = status_server,
        tail = tail,
        prefix = prefix,
        profile = profile,
        ms0 = ms0,
        episode_active = episode_active,
        history = history,
        checkpoint = checkpoint,
        saved_max_tokens = agent_cfg.params and agent_cfg.params.max_tokens, -- [MSV3:length-recover]
        tool_name0 = tool_name0,
        intent_params = intent_params,
        llm_calls = 0,
        total_prompt = 0, total_cached = 0, total_completion = 0, -- [MSV3:episode-metrics]
        last_executed_cmd = nil,
        last_signal = nil, -- [MSV3:signal-prop] terminal tool signals must survive the episode
        last_exec_ok = false, -- [MSV3:dedup-ok] failed executions must not poison dedup
        abort_reason = nil,
    }

    while step.stage ~= "done" and step.stage ~= "error" do
        status_server.poll()
        if status_server.is_cancel_requested() then ep.abort_reason = "Cancelled via status server"; break end
        if step.stage == "intent" or step.stage == "generate" or step.stage == "review" then
            if step.system_context and step.system_context ~= last_worker_context then
                table.insert(tail, { role = "user", content = "<worker_context>\n" .. step.system_context .. "\n</worker_context>" })
                last_worker_context = step.system_context
            end
            table.insert(tail, { role = "user", content = step.prompt })
            local full_messages = {}
            for i = 1, prefix_len do full_messages[i] = prefix[i] end
            for i = 1, #tail do full_messages[#full_messages + 1] = tail[i] end
            deps.logger.info(string.format("[%s %s] LLM call #%d (prefix=%d msgs, tail=%d msgs)", label, step.stage, ep.llm_calls + 1, prefix_len, #tail))
            ui.print_ai_prompt(agent_name, step.stage)
            status_server.update_status({ agent_name = agent_name, current_stage = label .. ":" .. tostring(step.stage), state = "running" }) -- [MSV6:episode-status]
            local content, rd, why = stage_call.stage_call(deps, agent_cfg, full_messages, agent_name, label, step.stage, status_server, tail, prefix)
            ep.llm_calls = ep.llm_calls + 1
            if not content then ep.abort_reason = why; break end
            if rd and rd.usage and multi_exec.account_usage then
                local cached = rd.usage.prompt_tokens_details and rd.usage.prompt_tokens_details.cached_tokens
                multi_exec:account_usage(rd.usage.prompt_tokens, rd.usage.completion_tokens, cached)
                ep.total_prompt = ep.total_prompt + (tonumber(rd.usage.prompt_tokens) or 0)
                ep.total_cached = ep.total_cached + (tonumber(cached) or 0)
                ep.total_completion = ep.total_completion + (tonumber(rd.usage.completion_tokens) or 0)
            end
            if rd and rd.usage and rd.usage.prompt_tokens_details then
                deps.logger.info(string.format("[%s] cache: cached_tokens=%s prompt_tokens=%s",
                    label, tostring(rd.usage.prompt_tokens_details.cached_tokens), tostring(rd.usage.prompt_tokens)))
            end
            stage_call.append_assistant(tail, content, rd, agent_cfg) -- [MSV5:worker-reasoning]
            step = multi_exec:feed_response(content)
            if multi_exec.save_state then multi_exec:save_state() end
        elseif step.stage == "next_action" then
            table.insert(tail, { role = "user", content = step.prompt })
            local full_messages = {}
            for i = 1, prefix_len do full_messages[i] = prefix[i] end
            for i = 1, #tail do full_messages[#full_messages + 1] = tail[i] end
            ui.print_ai_prompt(agent_name, "next_action")
            status_server.update_status({ agent_name = agent_name, current_stage = label .. ":next_action", state = "running" }) -- [MSV6:episode-status]
            local content, rd, why = stage_call.stage_call(deps, agent_cfg, full_messages, agent_name, label, "next_action", status_server, tail, prefix)
            ep.llm_calls = ep.llm_calls + 1
            if not content then ep.abort_reason = why; break end
            if rd and rd.usage and multi_exec.account_usage then
                local cached = rd.usage.prompt_tokens_details and rd.usage.prompt_tokens_details.cached_tokens
                multi_exec:account_usage(rd.usage.prompt_tokens, rd.usage.completion_tokens, cached)
                ep.total_prompt = ep.total_prompt + (tonumber(rd.usage.prompt_tokens) or 0)
                ep.total_cached = ep.total_cached + (tonumber(cached) or 0)
                ep.total_completion = ep.total_completion + (tonumber(rd.usage.completion_tokens) or 0)
            end
            stage_call.append_assistant(tail, content, rd, agent_cfg) -- [MSV5:worker-reasoning]
            step = multi_exec:feed_next_action(content)
        elseif step.stage == "execute" then
            step = execute_stage.run_execute_step(ep)
        else
            ep.abort_reason = "Unknown stage: " .. tostring(step.stage)
            break
        end
        ep.step = step
    end

    return finalize_mod.finalize(ep)
end

return M