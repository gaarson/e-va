local utils = require("utils")
local registry = require("tool_registry")
local logger = require("logger")
local states = require("multi_stage_executor.states")
local prompts = require("multi_stage_executor.prompts")
local parsers = require("multi_stage_executor.parsers")

-- [MSV2:facade] The heavy lifting now lives in focused modules; this file is the
-- stable public API (thin facade). Every method keeps its original name and
-- colon-signature so all existing call sites and tests are unaffected.
local context_builder = require("multi_stage_executor.context_builder")
local prompt_builders = require("multi_stage_executor.prompt_builders")
local episode         = require("multi_stage_executor.episode")
local result_ingest   = require("multi_stage_executor.result_ingest")
local state_machine   = require("multi_stage_executor.state_machine")

local M = {}

function M.new(ctx, agent_name, opts)
    opts = opts or {}
    return setmetatable({
        ctx               = ctx,
        agent_name        = agent_name,
        state             = states.STATES.IDLE,
        task              = nil,
        intent            = nil,
        intent_raw        = nil,
        payload           = nil,
        last_result       = nil,
        execution_results = {},
        review            = nil,
        corrections       = {},
        iteration         = 0,
        max_iterations    = opts.max_iterations or 3,
        total_tokens_used = 0,
        max_tokens_per_task = opts.max_tokens_per_task or 32000,
        max_context_chars   = opts.max_context_chars or 16000,
        budget_mode       = opts.budget_mode or "adaptive",
        file_path         = opts.file_path or nil,
        project_context   = nil,
        validation_retries = 0,
        max_validation_retries = opts.max_validation_retries or 2,
        tool_failures     = {},          -- Fix #6: per-tool failure tracking
        partial_passed_criteria = {},    -- Fix #7: track which criteria passed in PARTIAL
        prompts = {
            intent    = opts.intent_prompt    or prompts.DEFAULT_INTENT_PROMPT,
            generate  = opts.generate_prompt  or prompts.DEFAULT_GENERATE_PROMPT,
            review    = opts.review_prompt    or prompts.DEFAULT_REVIEW_PROMPT,
        },

    }, { __index = M })

end


function M:parse_intent(text)
    if not text then return nil, "Empty response" end
    local block = text:match("<INTENT>(.-)</INTENT>")

    if not block then
        return nil, "No <INTENT>...</INTENT> block found in response."
    end

    local intent = {
        GOAL             = parsers.extract_field(block, "GOAL"),
        TOOL             = parsers.extract_field(block, "TOOL"),
        FILE_PATH        = parsers.extract_field(block, "FILE_PATH"),
        PAYLOAD_HINT     = parsers.extract_field(block, "PAYLOAD_HINT"),
        SUCCESS_CRITERIA = parsers.extract_field(block, "SUCCESS_CRITERIA"),
        raw              = utils.trim(block),
    }

    intent.TOOL = (intent.TOOL:match("^%S+") or "")
    if intent.GOAL == "" then return nil, "Intent missing GOAL field." end
    if intent.TOOL == "" then return nil, "Intent missing TOOL field." end
    if intent.TOOL == "NONE" then
        return nil, "Agent reported no suitable tool available: " .. intent.GOAL
    end

    if not registry.tools[intent.TOOL] then
        return nil, string.format("Intent references unknown tool '%s'.", intent.TOOL)
    end

    return intent, nil
end


function M:parse_review(text)
    if not text then return nil, "Empty review response" end

    local block = text:match("<REVIEW>(.-)</REVIEW>")
    if not block then
        return nil, "No <REVIEW>...</REVIEW> block found."
    end

    local verdict = block:match("VERDICT:%s*(%S+)")

    if not verdict then return nil, "Review missing VERDICT field." end

    verdict = verdict:upper()

    if verdict ~= "APPROVE" and verdict ~= "REVISE" and verdict ~= "PARTIAL" then
        return nil, "Invalid VERDICT: '" .. verdict .. "'. Expected APPROVE, REVISE, or PARTIAL."
    end
    local correction = nil
    if verdict == "REVISE" or verdict == "PARTIAL" then
        correction = parsers.extract_field(block, "CORRECTION")
        if correction == "" then
            return nil, "VERDICT is REVISE but CORRECTION block is empty."
        end
    end
    local partial_criteria = parsers.extract_field(block, "PARTIAL_CRITERIA")

    return { verdict = verdict, correction = correction, raw = utils.trim(block), partial_passed = verdict == "PARTIAL", partial_criteria = (partial_criteria ~= "" and partial_criteria) or nil }, nil
end


-- ============================================================================
-- [MSV2:facade] Delegated methods. Signatures are unchanged; bodies live in the
-- modules required above.
-- ============================================================================

function M:build_intent_prompt(task, project_context)
    return prompt_builders.build_intent_prompt(self, task, project_context)
end

function M:build_generate_system_context()
    return context_builder.build_generate_system_context(self)
end

function M:build_generate_user_message()
    return prompt_builders.build_generate_user_message(self)
end

-- DEPRECATED: Kept for backward compatibility with tests.
function M:build_generate_prompt()
    return self:build_generate_system_context() .. "\n\n" .. self:build_generate_user_message()
end

function M:build_review_prompt()
    return prompt_builders.build_review_prompt(self)
end


function M:start_task_with_intent(task, project_context, tool_name, payload_hint, success_criteria, file_path)
    self:reset()

    if file_path and file_path ~= "" then
        self.file_path = utils.trim(file_path)
    end

    if not tool_name or utils.trim(tool_name) == "" then
        return { stage = "error", message = "start_task_with_intent: tool_name is empty." }
    end

    if not registry.tools[tool_name] then
        return { stage = "error", message = string.format("start_task_with_intent: unknown tool '%s'.", tool_name) }
    end

    local agent_cfg = self.ctx.config.AGENTS[self.agent_name]

    if agent_cfg and not registry.is_tool_allowed(agent_cfg, tool_name) then
        return { stage = "error", message = string.format("start_task_with_intent: tool '%s' is not allowed for agent '%s'.", tool_name, self.agent_name) }
    end

    self:_capture_fs() -- [MSV4:artifacts]
    local complexity = parsers.estimate_complexity(tool_name, payload_hint, file_path)

    if complexity == "simple" then
        self.max_iterations = 2 -- [MSV5:simple-revision] allow exactly one revision
        logger.info(string.format("[MULTI-STAGE] Complexity heuristic: '%s' classified as SIMPLE. Limiting to 2 iterations (1 initial + 1 revision). Review still runs but cannot revise.", tool_name))
    end

    self.task      = task
    self.project_context = project_context or ''
    self.intent    = {
        GOAL             = task or "",
        TOOL             = tool_name,
        FILE_PATH        = self.file_path or "",
        PAYLOAD_HINT     = payload_hint or "",
        SUCCESS_CRITERIA = success_criteria or "",
        raw              = string.format("GOAL: %s\nTOOL: %s\nFILE_PATH: %s\nPAYLOAD_HINT: %s\nSUCCESS_CRITERIA: %s",
            task or "", tool_name or "", self.file_path or "", payload_hint or "", success_criteria or ""),
    }

    self.intent_raw = self.intent.raw
    self._tools_used = { [tool_name] = true } -- [MSV6:crystal-v2]
    self.state      = states.STATES.INTENT_READY
    self.iteration  = 1
    return { stage = "generate", system_context = self:build_generate_system_context(), prompt = self:build_generate_user_message() }

end

function M:start_task(task, project_context)
    self:reset()

    self.task      = task
    self.project_context = project_context or ''
    self.state     = states.STATES.INTENT_DRAFT

    self.iteration = 1

    return { stage = "intent", prompt = self:build_intent_prompt(task, project_context) }
end


function M:calculate_token_budget()
    return state_machine.calculate_token_budget(self)
end


function M:feed_response(llm_response)
    return state_machine.feed_response(self, llm_response)
end

function M:feed_execution_result(output)
    return result_ingest.feed_execution_result(self, output)
end


function M:_merge_correction(correction)
    return result_ingest.merge_correction(self, correction)
end


function M:get_accumulated_result()
    return result_ingest.get_accumulated_result(self)
end
-- [MSV11:final-result] Latest attempt ONLY, for the SUCCESS path. get_accumulated_result
-- concatenates every iteration (including failed ones) separated by '--- ITERATION BOUNDARY ---';
-- that full history is what the error/warning path needs, but the success path must not leak
-- broken intermediate diffs into the main agent's context.
function M:get_final_result()
    return result_ingest.get_final_result(self)
end
-- [MSV2:usage-accounting] runner reports real token usage when server provides it
function M:account_usage(prompt_tokens, completion_tokens, cached_tokens)
    return state_machine.account_usage(self, prompt_tokens, completion_tokens, cached_tokens)
end

function M:reset()
    self.state        = states.STATES.IDLE
    self.task         = nil
    self.intent       = nil
    self.intent_raw   = nil
    self.payload      = nil
    self.last_result  = nil
    self.execution_results = {}
    self.review       = nil
    self.corrections  = {}
    self.iteration    = 0
    self.validation_retries = 0
    self.tool_failures = {}
    self.partial_passed_criteria = {}
    self.budget_retry_done = false
    self._real_usage = false -- [MSV3:budget-v2]
    self._na_retries = 0 -- [MSV3:na-validate]
    self._ro_retries = 0 -- [MSV6:ro-failures]
    self._visual_images = 0 -- [MSV3:mcp-visual]
    self._visual_queued = 0 -- [MSV5:image-queue-honesty]
    self.episode_policy = nil -- [MSV3:retry-policy]
    self._tools_used = nil -- [MSV3:multi-tool]
    -- [MSV4:diff-revision][MSV13:revision-view] Renamed from _ctx_snapshot: the
    -- revision baseline is now seeded once per path and never advanced by rendering,
    -- so it must be cleared between episodes exactly as the old snapshot was.
    self._ctx_baseline = {}
    self._intent_base = nil -- [MSV10:revision-dedup]
    self.episode_tools = nil -- [MSV3:multi-tool]
    self.observations = {} -- [MSV8:false-success] ensure get_crystallized() safe in mutating path
    self._review_retries = 0 -- [MSV9:safe-review-fallback]
end
-- Fix #5: State persistence
function M:save_state()
    local json = require("JSON")
    local os_mod = require("os")
    os_mod.execute(string.format("mkdir -p '%s/.e-va-conf'", self.ctx.config.PROJECT_ROOT))
    local state_file = string.format("%s/.e-va-conf/.multi_stage_state_%s.json", self.ctx.config.PROJECT_ROOT, self.agent_name)
    local snap = {
        task = self.task or "",
        intent_tool = self.intent and self.intent.TOOL or "",
        intent_goal = self.intent and self.intent.GOAL or "",
        intent_raw = self.intent_raw or "",
        payload = self.payload or "",
        last_result_summary = "",
        state = self.state or "",
        iteration = self.iteration or 0,
        total_tokens_used = self.total_tokens_used or 0,
        file_path = self.file_path or "",
        tool_failures = self.tool_failures or {},
        partial_passed_criteria = self.partial_passed_criteria or {},
    }
    if self.last_result then
        local lr = tostring(self.last_result)
        snap.last_result_summary = lr:sub(1, 1000)
    end
    local encoded = json:encode(snap)
    local f = io.open(state_file, "w")
    if f then f:write(encoded); f:close() end
end

-- ============================================================================
-- [MSV2:episode-ext] read-only autopilot + observation + crystallization
-- ============================================================================

function M:_episode_budget_exhausted()
    return episode.episode_budget_exhausted(self)
end

function M:start_readonly(task, tool_name, payload, profile)
    return episode.start_readonly(self, task, tool_name, payload, profile)
end

function M:feed_readonly_result(result, observation)
    return episode.feed_readonly_result(self, result, observation)
end

function M:build_next_action_prompt()
    return prompt_builders.build_next_action_prompt(self)
end

function M:feed_next_action(content)
    return episode.feed_next_action(self, content)
end

-- [MSV4:artifacts] snapshot file_states at episode start for artifact reporting
function M:_capture_fs()
    return episode.capture_fs(self)
end

-- [MSV6:crystal-v2] mutation domain for the crystallized header
function M:_mutation_domain()
    return episode.mutation_domain(self)
end

-- Deterministic crystallization: knowledge, not raw dump.
function M:get_crystallized()
    return episode.get_crystallized(self)
end

-- Observation hook for mutating episodes: enrich review input.
function M:attach_observation(observation)
    return episode.attach_observation(self, observation)
end

return M