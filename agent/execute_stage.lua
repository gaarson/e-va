local socket = require("socket")
local utils = require("utils")
local markers = require("protocol.markers") -- [AUDIT A1]
local M = {}
-- ============================================================================
-- [MSV2:runner-v2] EXECUTE STAGE (extracted verbatim from run_multi_stage_loop)
-- ep is ONE mutable episode state table shared with the caller. This function
-- WRITES BACK into ep (last_executed_cmd / last_signal / last_exec_ok) and
-- RETURNS the next step value so the caller can continue its loop.
-- ============================================================================
function M.run_execute_step(ep)
    local step = ep.step
    local label, agent_name = ep.label, ep.agent_name
    local ctx, deps, agent_cfg = ep.ctx, ep.deps, ep.agent_cfg
    local multi_exec, tool_registry = ep.multi_exec, ep.tool_registry
    local tail, profile, ms0 = ep.tail, ep.profile, ep.ms0

    deps.logger.info(string.format("[%s EXECUTE] Tool: %s", label, step.tool))
    ep.last_executed_cmd = step.tool .. ":" .. step.payload
    -- [MSV4:sanitize-parity] shared sanitizer + tool authorization (same rules as direct lane)
    do
      local _tn = deps.utils.trim(ep.last_executed_cmd:match("^([^:]+)") or "")
      local _args = ep.last_executed_cmd:sub(#_tn + 2)
      local _acfg = ctx.config and ctx.config.AGENTS and ctx.config.AGENTS[agent_name]
      if _acfg and _acfg.allowed_tools and not tool_registry.is_tool_allowed(_acfg, _tn) then
        step = { stage = "error", message = "Command rejected: Unauthorized tool '" .. _tn .. "'." }
        ep.step = step
        return step
      end
      if _tn == "shell" then
        local sok, serr = require("command_executor").sanitize_shell_command(_args)
        if not sok then
          step = { stage = "error", message = "Command rejected: " .. tostring(serr) }
          ep.step = step
          return step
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
            ep.step = step
            return step
        end
    end
    -- [MSV3:docs-clean] worker already has generate_hint; skip first-call docs noise
    ctx._tools_first_call_seen = ctx._tools_first_call_seen or {}
    ctx._tools_first_call_seen[step.tool] = true
    local execution_timeout = (agent_cfg.multi_stage_execution_timeout or 120)
    local ok, res = pcall(function()
        local start_time = socket.gettime()
        local result = deps.registry.execute(ep.last_executed_cmd, ctx, agent_name)
        local elapsed = socket.gettime() - start_time
        if elapsed > execution_timeout then
            deps.logger.warn(string.format("[%s EXECUTE] Tool '%s' took %.1fs (threshold: %ds)", label, step.tool, elapsed, execution_timeout))
        end
        return result
    end)
    local exec_result = ok and res or { output = "[EXECUTION ERROR]: " .. tostring(res), signal = "ERROR" }
    -- [MSV3:signal-prop] remember terminal signals (delegate_plan / task_complete)
    if type(exec_result) == "table" and exec_result.signal then
      ep.last_signal = exec_result.signal
    end
    -- [MSV5:classify-verdict] use single-source classify_result (pcall no longer swallows verdict)
    do
      local _reg2 = require("tool_registry")
      local m_ok, cerr = _reg2.classify_result(step.tool, exec_result)
      if not m_ok then deps.logger.info(string.format("[%s] classify: %s", label, tostring(cerr))) end
      ep.last_exec_ok = m_ok
    end
    -- [MSV4:denied-detect] denial is NOT success: no dedup, no CB reset, honest summary
    local exec_denied = false
    if type(exec_result) == "table" then
      local _sig = tostring(exec_result.signal or "")
      local _out = tostring(exec_result.output or "")
      if _sig == "DENIED" or markers.find(_out, "SECURITY_DENY") or _out:find("Command execution DENIED", 1, true) then -- [AUDIT A1]
        exec_denied = true
        ep.last_exec_ok = false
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
                    -- [DIFF-AWARE-TRUNCATE] An observation may embed a unified diff. Head-slicing
                    -- cut the hunk mid-line, so the reader could not tell "the diff is simply large"
                    -- from "the patch only partly applied". Preserve the diff byte-intact and spend
                    -- the budget on the surrounding prose instead.
                    if #observation > max_chars then
                        observation = utils.preserve_diff_truncate(observation, max_chars)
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
    elseif ep.episode_active then -- [MSV5:episode-active]
        step = multi_exec:feed_readonly_result(exec_result, observation)
    else
        if observation and multi_exec.attach_observation then
            multi_exec:attach_observation(observation)
        end
        step = multi_exec:feed_execution_result(exec_result)
    end
    ep.step = step
    if multi_exec.save_state then multi_exec:save_state() end
    return step
end

return M