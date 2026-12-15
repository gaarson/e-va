local utils = require("utils")
local registry = require("tool_registry")
local logger = require("logger")
local states = require("multi_stage_executor.states")
local parsers = require("multi_stage_executor.parsers")

-- ============================================================================
-- [MSV2:episode-ext] read-only autopilot + observation + crystallization,
-- extracted verbatim from multi_stage_executor/executor.lua.
-- PURE STRUCTURAL REFACTOR: behavior is byte-identical to the original.
-- `host` is the executor instance; cross-module calls go through host methods.
-- ============================================================================

local M = {}

-- [MSV6:episode-budget] unified budget check for ro/mixed episodes (tokens + wall clock)
function M.episode_budget_exhausted(host)
    local self = host -- local alias keeps the extracted body byte-identical
    local budget = self:calculate_token_budget()
    if (self.total_tokens_used or 0) > budget then return true, "token budget" end
    local pol = self.episode_policy or (self.readonly_profile and self.readonly_profile.policy) or {}
    local lim = self.ctx and self.ctx.config and self.ctx.config.LIMITS
    local max_sec = pol.max_seconds or (lim and lim.MS_EPISODE_MAX_SECONDS) or 300
    if self._episode_started and (os.time() - self._episode_started) > max_sec then return true, "time budget" end
    return false
end

function M.start_readonly(host, task, tool_name, payload, profile)
    local self = host -- local alias keeps the extracted body byte-identical
    self:reset()
    self.task = task
    self.intent = { GOAL = task or "", TOOL = tool_name, FILE_PATH = "", PAYLOAD_HINT = "", SUCCESS_CRITERIA = (profile and profile.success_criteria) or "", raw = "GOAL: " .. (task or "") .. "\nTOOL: " .. tool_name }
    self.intent_raw = self.intent.raw
    self.payload = payload
    self.readonly_profile = profile or {}
    self._tools_used = { [tool_name] = true } -- [MSV6:crystal-v2]
    self:_capture_fs() -- [MSV4:artifacts]
    self.readonly_steps = 0
    self._episode_started = os.time() -- [MSV6:episode-budget]
    self.observations = {}
    self.state = states.STATES.COMMAND_READY
    self.iteration = 1
    return { stage = "execute", tool = tool_name, payload = payload }
end

function M.feed_readonly_result(host, result, observation)
    local self = host -- local alias keeps the extracted body byte-identical
    local output_str = type(result) == "table" and tostring(result.output or "") or tostring(result or "")
    local signal_str = type(result) == "table" and tostring(result.signal or "") or ""
    local tool = registry.tools[self.intent.TOOL]
    local ok = true
    if tool and tool.manifest and tool.manifest.classify then
        ok = registry.classify_result(self.intent.TOOL, type(result) == "table" and result or { output = output_str, signal = signal_str }) -- [MSV5:hook-hardening]
    elseif signal_str == "FAILURE" or signal_str == "ERROR" then
        ok = false
    end
    self.readonly_steps = self.readonly_steps + 1
    table.insert(self.execution_results, (ok and "[OK] " or "[FAIL] ") .. output_str)
    if observation and observation ~= "" then
        table.insert(self.observations, observation)
        self.last_result = output_str .. "\n<observation>\n" .. observation .. "\n</observation>"
    else
        self.last_result = output_str
    end
    if not ok then
        -- [MSV6:ro-failures] per-tool failure tracking for CB + optional single retry
        self.tool_failures[self.intent.TOOL] = (self.tool_failures[self.intent.TOOL] or 0) + 1
        local pol = (self.readonly_profile and self.readonly_profile.policy) or self.episode_policy or {}
        local max_steps = pol.max_steps or 1
        local retry_allowed = pol.retry_on_fail ~= false
        self._ro_retries = self._ro_retries or 0
        if retry_allowed and self._ro_retries < 1 and self.readonly_steps < max_steps then
            self._ro_retries = self._ro_retries + 1
            self.state = states.STATES.COMMAND_READY
            return { stage = "execute", tool = self.intent.TOOL, payload = self.payload }
        end
        self.state = states.STATES.ERROR
        return { stage = "error", message = "Read-only tool failed: " .. output_str:sub(1, 300) }
    end
    -- [MSV6:episode-budget] stop honestly when tokens/time are exhausted
    local exhausted, why = self:_episode_budget_exhausted()
    if exhausted then
        self.state = states.STATES.APPROVED
        return { stage = "done", result = self:get_crystallized(), iterations = self.readonly_steps,
            unfinished = true, forced_approval = true, budget_reason = why }
    end
    local max_steps = (self.readonly_profile.policy and self.readonly_profile.policy.max_steps) or 1
    if self.readonly_steps < max_steps then
        self.state = states.STATES.REVIEWING
        return { stage = "next_action", prompt = self:build_next_action_prompt() }
    end
    -- [MSV3:readonly-unfinished] step cap without explicit DONE is PARTIAL, not success
    self.state = states.STATES.APPROVED
    return { stage = "done", result = self:get_crystallized(), iterations = self.readonly_steps, unfinished = true }
end

function M.feed_next_action(host, content)
    local self = host -- local alias keeps the extracted body byte-identical
    local trimmed = utils.trim(content or "")
    if trimmed == "" then
        return { stage = "error", message = "Empty next_action response" }
    end
    if trimmed:upper():match("^DONE") then
        self.state = states.STATES.APPROVED
        return { stage = "done", result = self:get_crystallized(), iterations = self.readonly_steps }
    end
    -- [MSV3:multi-tool] optional tool switch within allowed read-only siblings
    local switch_name, switch_payload = trimmed:match("^([%w_]+):(.*)$")
    if switch_name and self.episode_tools then
      local allowed = false
      for _, n in ipairs(self.episode_tools) do if n == switch_name then allowed = true break end end
      if allowed then
        self.intent.TOOL = switch_name
        self._tools_used = self._tools_used or {}
        self._tools_used[switch_name] = true
        trimmed = switch_payload
      end
    end
    local payload = parsers.sanitize_payload(trimmed)
    -- [MSV3:na-validate] validate before executing; one re-ask on failure
    local vok, verr = parsers.validate_payload(self.intent.TOOL, payload)
    if not vok then
      self._na_retries = (self._na_retries or 0) + 1
      if self._na_retries > 1 then
        self.state = states.STATES.ERROR
        return { stage = "error", message = "next_action payload invalid after retry: " .. tostring(verr) }
      end
      self.state = states.STATES.REVIEWING
      return { stage = "next_action",
        prompt = self:build_next_action_prompt() .. "\n\n[VALIDATION ERROR] " .. tostring(verr) .. "\nOutput a corrected JSON payload or DONE." }
    end
    self._na_retries = 0
    -- [MSV6:episode-budget]
    local exhausted, why = self:_episode_budget_exhausted()
    if exhausted then
        self.state = states.STATES.APPROVED
        return { stage = "done", result = self:get_crystallized(), iterations = self.readonly_steps,
            unfinished = true, forced_approval = true, budget_reason = why }
    end
    self.payload = payload
    self.state = states.STATES.COMMAND_READY
    return { stage = "execute", tool = self.intent.TOOL, payload = self.payload }
end

-- [MSV4:artifacts] snapshot file_states at episode start for artifact reporting
function M.capture_fs(host)
    local self = host -- local alias keeps the extracted body byte-identical
    self._fs_before = {}
    local fs = self.ctx and self.ctx.file_states
    if type(fs) == "table" then for k, v in pairs(fs) do self._fs_before[k] = v end end
end

-- [MSV6:crystal-v2] mutation domain for the crystallized header
function M.mutation_domain(host)
    local self = host -- local alias keeps the extracted body byte-identical
    local rp = self.readonly_profile
    if rp and rp.mutation_domain then return rp.mutation_domain end
    local mf = registry.get_manifest(self.intent and self.intent.TOOL or "")
    local ms = mf and mf.ms
    if ms and ms.mutation_domain then return ms.mutation_domain end
    return "unknown"
end

-- Deterministic crystallization: knowledge, not raw dump.
function M.get_crystallized(host)
    local self = host -- local alias keeps the extracted body byte-identical
    -- [DIFF-AWARE-TRUNCATE] last_result carries the tool's unified diff. Head-slicing it cut the
    -- hunk mid-line, so the reader could not tell "the diff is large" from "the patch only partly
    -- applied". The diff is now preserved byte-intact and the budget is spent on surrounding prose.
    local last = self.last_result or ""
    if #last > 4000 then last = utils.preserve_diff_truncate(last, 4000) end
    local fails = 0
    for _, c in pairs(self.tool_failures or {}) do fails = fails + c end
    local parts = {
        string.format("ok=%s tool=%s domain=%s target=%s steps=%d failed_attempts=%d",
            tostring(self.state == states.STATES.APPROVED), self.intent and self.intent.TOOL or "?", self:_mutation_domain(),
            (self.file_path ~= "" and self.file_path) or "-", (self.readonly_steps or self.iteration or 0), fails), -- [MSV4:mixed-episode]
    }
    if #self.observations > 0 then
        local obs = self.observations[#self.observations]
        -- [DIFF-AWARE-TRUNCATE] mutation observations may embed a diff; keep it whole.
        if #obs > 2000 then obs = utils.preserve_diff_truncate(obs, 2000) end
        table.insert(parts, "key_observation:\n" .. obs)
    end
    -- [MSV4:artifacts] report files changed during this episode
    local changed = {}
    local fs = self.ctx and self.ctx.file_states
    if type(fs) == "table" and self._fs_before then
        for p, st in pairs(fs) do
            if self._fs_before[p] ~= st and (st == "RECENTLY_MODIFIED" or st == "CREATED" or st == "MODIFIED") then
                changed[#changed + 1] = p
            end
        end
    end
    if #changed > 0 then
        table.sort(changed)
        table.insert(parts, "artifacts: " .. table.concat(changed, ", "))
    end
    -- [MSV3:mcp-visual] main lane must know visual artifacts exist
    if (self._visual_images or 0) > 0 then
      local q = self._visual_queued -- [MSV5:image-queue-honesty]
      table.insert(parts, string.format("visual_attachments: %d image(s)%s", self._visual_images,
        (q and q > 0) and string.format(" (%d queued for the main lane)", q) or " (worker-only; not queued)"))
    end
    -- [MSV6:crystal-v2] tool chain + reviewer follow_ups
    if self._tools_used then
        local names = {}
        for n in pairs(self._tools_used) do names[#names + 1] = n end
        if #names > 0 then table.sort(names); table.insert(parts, "tools: " .. table.concat(names, " -> ")) end
    end
    if self.review and self.review.correction and self.review.correction ~= "" then
        local fu = self.review.correction
        if #fu > 300 then fu = fu:sub(1, 300) .. "..." end
        table.insert(parts, "follow_ups: " .. fu)
    end
    table.insert(parts, "final_output:\n" .. last)
    return table.concat(parts, "\n")
end

-- Observation hook for mutating episodes: enrich review input.
function M.attach_observation(host, observation)
    local self = host -- local alias keeps the extracted body byte-identical
    if observation and observation ~= "" then
        self.last_result = (self.last_result or "") .. "\n<observation>\n" .. observation .. "\n</observation>"
        table.insert(self.observations, observation)
    end
end

return M