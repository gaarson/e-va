local M = {}
local utils = require("utils")
-- ============================================================================
-- [MSV2:runner-v2] POST-LOOP FINALIZE (extracted verbatim from run_multi_stage_loop)
-- ep carries: step, abort_reason, label, deps, agent_cfg, saved_max_tokens,
-- history, checkpoint, llm_calls, total_prompt, total_cached, total_completion,
-- last_signal, last_exec_ok, last_executed_cmd, profile, ms0, tool_name0,
-- intent_params, ctx, multi_exec, tool_registry.
-- Returns 'PIPELINE_NEXT_STAGE' | 'AUTO_LOOP' | 'ERROR'.
-- ============================================================================
function M.finalize(ep)
    local step = ep.step
    local label, deps, agent_cfg = ep.label, ep.deps, ep.agent_cfg
    local ctx, multi_exec, tool_registry = ep.ctx, ep.multi_exec, ep.tool_registry
    local profile, ms0 = ep.profile, ep.ms0

    if ep.abort_reason then step = { stage = "error", message = ep.abort_reason } end
    -- [MSV3:episode-metrics] one line per episode for acceptance reporting
    do
      local hit = ep.total_prompt > 0 and math.floor(100 * ep.total_cached / ep.total_prompt) or 0
      deps.logger.info(string.format(
        "[%s] episode metrics: llm_calls=%d steps=%d prompt=%d cached=%d(%d%%) completion=%d outcome=%s",
        label, ep.llm_calls, (step.iterations or 0), ep.total_prompt, ep.total_cached, hit, ep.total_completion, tostring(step.stage)))
    end
    -- [MSV4:tokens-restore] restore even when original was nil
    if agent_cfg.params then
      agent_cfg.params.max_tokens = ep.saved_max_tokens
    end
    -- === ROLLBACK ===
    while #ep.history > ep.checkpoint do table.remove(ep.history) end
    local tool_name = multi_exec.intent and multi_exec.intent.TOOL or ep.tool_name0
    if step.stage == "done" then
        deps.logger.info(string.format("[%s] Completed in %d iterations, %d LLM calls.", label, step.iterations or 0, ep.llm_calls))
        local result_summary
        if type(profile.crystallize or ms0.crystallize) == "function" then
            local cok, cres = pcall(profile.crystallize or ms0.crystallize, multi_exec)
            result_summary = (cok and type(cres) == "string") and cres or tostring(step.result or "")
        elseif multi_exec.get_crystallized and (ep.episode_active or step.unfinished) then -- [MSV5:episode-active]
            result_summary = multi_exec:get_crystallized()
        else
            -- [MSV11:final-result] Prefer the LATEST single execution result over the accumulated
            -- blob. step.result carries get_accumulated_result(), which joins every iteration
            -- (including failed ones) with '--- ITERATION BOUNDARY ---'. On the SUCCESS path that
            -- leaks broken intermediate diffs into the main agent's context even when the final
            -- file is valid. The error branch below deliberately keeps the full history.
            result_summary = tostring((multi_exec.get_final_result and multi_exec:get_final_result()) or step.result or "")
        end
        -- [MSV5:intent-echo] preserve the agent's own rationale for this operation
        local intent_line = ep.intent_params and ep.intent_params.reasoning_excerpt
        if intent_line and intent_line ~= "" then
            result_summary = "Agent intent: " .. intent_line .. "\n" .. result_summary
        end
        -- [DIFF-AWARE-TRUNCATE] This cap used to head-slice the result at 6000 chars, which cut
        -- the unified diff mid-hunk and printed '[TRUNCATED - full transcript on disk]'. From such
        -- a cut the reader cannot tell "the diff is simply large" from "the patch only partly
        -- applied", so the diff is now preserved byte-intact and the budget is spent on the
        -- surrounding prose instead.
        if #result_summary > 6000 then
            result_summary = utils.preserve_diff_truncate(result_summary, 6000)
        end
        -- [MSV5:cb-per-tool] record failures per tool; reset only the tool that really succeeded
        if ctx.record_ms_outcome then
            for t, c in pairs(multi_exec.tool_failures or {}) do
                if c > 0 and t ~= tool_name then ctx:record_ms_outcome(t, false, c) end
            end
            local own = (multi_exec.tool_failures or {})[tool_name] or 0
            ctx:record_ms_outcome(tool_name, ep.last_exec_ok, ep.last_exec_ok and 0 or math.max(own, 1))
        end
        -- [MSV5:per-step-dedup] record under the LAST executed tool's own dedup policy
        local last_tool_name = ep.last_executed_cmd and (ep.last_executed_cmd:match("^([^:]+)") or tool_name) or tool_name
        local last_ms = (tool_registry.get_manifest(last_tool_name) or {}).ms or {}
        local dedup_policy = last_ms.dedup or profile.dedup or ms0.dedup or "exact"
        if dedup_policy ~= "none" and ep.last_executed_cmd and ep.last_exec_ok and ctx.add_executed_command then
            ctx:add_executed_command(ep.last_executed_cmd)
            if dedup_policy == "target" and ctx.add_ms_executed then
                local fp = multi_exec.file_path
                ctx:add_ms_executed(last_tool_name .. ((fp and fp ~= "") and (":" .. fp) or ""))
                if fp and fp ~= "" and ctx.mark_file_mutated then ctx:mark_file_mutated(fp) end -- [MSV7:self-invalidate]
            end
        end
        local status_line
        if step.denied then
          status_line = "OPERATION WAS NOT EXECUTED (DENIED by user or security policy). Do NOT claim success. Choose a different approach or ask the user."
        elseif ep.last_signal == "PIPELINE_NEXT_STAGE" then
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
        ctx:add_message(ep.agent_name, "system", string.format(
            "[MULTI-STAGE RESULT] Tool: %s. Iterations: %d.\n%s\n%s",
            tool_name, step.iterations or 0, status_line, result_summary), "engine") -- [MSV4:msg-kind]
        if multi_exec.save_state then multi_exec:save_state() end
        -- [MSV3:signal-prop] propagate terminal signal instead of swallowing it
        if ep.last_signal == "PIPELINE_NEXT_STAGE" then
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
          -- [DIFF-AWARE-TRUNCATE] Same rule as the success path: never cut a diff in half. The
          -- error path still shows the FULL history of prior executions, it just protects any
          -- diff sections inside it from being sliced mid-hunk.
          if #acc > 2000 then acc = utils.preserve_diff_truncate(acc, 2000) end
          err_summary = err_summary .. string.format(
            "\nWARNING: %d execution(s) already ran before the failure. Disk/external state MAY be partially changed. Verify before retrying.\n%s",
            applied, acc)
        end
        ctx:add_message(ep.agent_name, "system", err_summary, "engine") -- [MSV4:msg-kind]
        return "ERROR"
    end
end

return M