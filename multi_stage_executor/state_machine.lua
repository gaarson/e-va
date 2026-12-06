local utils = require("utils")
local registry = require("tool_registry")
local logger = require("logger")
local states = require("multi_stage_executor.states")
local parsers = require("multi_stage_executor.parsers")

-- ============================================================================
-- [MSV2:state-extract] Core state machine + token accounting, extracted
-- verbatim from multi_stage_executor/executor.lua.
-- PURE STRUCTURAL REFACTOR: behavior is byte-identical to the original.
-- `host` is the executor instance; cross-module calls go through host methods.
-- ============================================================================

local M = {}

function M.calculate_token_budget(host)
    local self = host -- local alias keeps the extracted body byte-identical
    local mode = self.budget_mode
    local ctx = self.ctx
    local config = ctx and ctx.config
    if mode == "fixed" then
        return self.max_tokens_per_task
    elseif mode == "aggressive" then
        if config and config.LIMITS then
            local available = config.LIMITS.MAX_CONTEXT - config.LIMITS.RESERVED_OUTPUT - config.LIMITS.SYSTEM_PROMPT_ESTIMATE
            return math.floor(available * 0.8)
        end
        return self.max_tokens_per_task
    else
        if config and config.LIMITS then
            local available = config.LIMITS.MAX_CONTEXT - config.LIMITS.RESERVED_OUTPUT - config.LIMITS.SYSTEM_PROMPT_ESTIMATE
            return math.floor(available * 0.6)
        end

        return self.max_tokens_per_task
    end

end

function M.feed_response(host, llm_response)
    local self = host -- local alias keeps the extracted body byte-identical
    -- Estimate tokens used by this response (rough: chars / 4)
    local tokens_used = 0
    -- [MSV3:budget-v2] heuristic estimate only when server usage is unavailable
    if not self._real_usage and llm_response and type(llm_response) == "string" then
        local chars_per_token = (self.ctx.config.LIMITS and self.ctx.config.LIMITS.CHARS_PER_TOKEN) or 3.5
        tokens_used = math.floor(#llm_response / chars_per_token)
    end
    if not llm_response or utils.trim(llm_response) == "" then
        return { stage = "error", message = "Empty LLM response received." }
    end
    if self.state == states.STATES.INTENT_DRAFT then
        self.total_tokens_used = self.total_tokens_used + tokens_used
        local intent, err = self:parse_intent(llm_response)
        if not intent then
            return { stage = "error", message = "Intent parse failed: " .. err }
        end
        self.intent     = intent
        self.intent_raw = intent.raw
        local m0 = registry.get_manifest(intent.TOOL)
        if ((m0 and m0.ms and m0.ms.target == "first_line") or intent.TOOL == "patch" or intent.TOOL == "create_file") and intent.FILE_PATH and utils.trim(intent.FILE_PATH) ~= "" then
            self.file_path = utils.trim(intent.FILE_PATH)
        end
        self.state      = states.STATES.INTENT_READY
        return { stage = "generate", system_context = self:build_generate_system_context(), prompt = self:build_generate_user_message() }
    end


    if self.state == states.STATES.INTENT_READY or self.state == states.STATES.REVISING then
        self.total_tokens_used = self.total_tokens_used + tokens_used
        self.payload = parsers.sanitize_payload(llm_response)
        local valid, err_msg = parsers.validate_payload(self.intent.TOOL, self.payload)
        if not valid then
            self.validation_retries = self.validation_retries + 1
            if self.validation_retries > self.max_validation_retries then
                logger.warn(string.format("[MULTI-STAGE] Payload validation failed after %d retries for tool '%s': %s", self.validation_retries, self.intent.TOOL, err_msg))
                self.state = states.STATES.ERROR
                return { stage = "error", message = "Payload validation failed after " .. self.validation_retries .. " retries: " .. err_msg }
            end
            logger.warn(string.format("[MULTI-STAGE] Payload validation failed (attempt %d/%d) for tool '%s': %s. Requesting regeneration.", self.validation_retries, self.max_validation_retries, self.intent.TOOL, err_msg))
            -- [MSV10:revision-dedup] _merge_correction handles the insert; no manual double-add
            self.intent_raw = self:_merge_correction("PAYLOAD VALIDATION ERROR: " .. err_msg .. ". Please fix the payload to satisfy validation requirements.")
            self.state = states.STATES.REVISING
            self.iteration = self.iteration + 1
            return { stage = "generate", system_context = self:build_generate_system_context(), prompt = self:build_generate_user_message() }
        end

        self.state   = states.STATES.COMMAND_READY
        local effective_payload = self.payload

        local m1 = registry.get_manifest(self.intent.TOOL)
        if ((m1 and m1.ms and m1.ms.target == "first_line") or self.intent.TOOL == "patch" or self.intent.TOOL == "create_file") and self.file_path and self.file_path ~= "" then
            if self.payload:sub(1, #self.file_path) ~= self.file_path then
                effective_payload = self.file_path .. "\n" .. self.payload
            end
        end

        return { stage = "execute", tool = self.intent.TOOL, payload = effective_payload }
    end

    if self.state == states.STATES.REVIEWING then
        self.total_tokens_used = self.total_tokens_used + tokens_used
        local budget = self:calculate_token_budget()

        if self.total_tokens_used > budget then
            -- [MSV2:budget-partial] budget exhaustion is an UNFINISHED result, not a fake approve
            logger.warn(string.format(
                "[MULTI-STAGE] Token budget exceeded (%d/%d, mode=%s). Returning PARTIAL/UNFINISHED.",
                self.total_tokens_used, budget, self.budget_mode
            ))
            self.state = states.STATES.APPROVED
            return { stage = "done", result = self:get_accumulated_result(), iterations = self.iteration,
                forced_approval = true, unfinished = true }
        end

        local review, err = self:parse_review(llm_response)

        if not review then
            -- [MSV9:safe-review-fallback] No keyword inference for APPROVE.
            -- First failure: retry with constrained prompt enforcing <REVIEW> format.
            -- Second failure: default to REVISE (safe).
            self._review_retries = (self._review_retries or 0) + 1
            if self._review_retries <= 1 then
                logger.warn(string.format("[MULTI-STAGE] Review parse failed (attempt %d). Retrying with constrained prompt. Error: %s", self._review_retries, err))
                local constrained_prompt = string.format([[
Your previous response could not be parsed. You MUST respond using EXACTLY this format:
<REVIEW>
VERDICT: APPROVE
</REVIEW>
or
<REVIEW>
VERDICT: REVISE
CORRECTION: <describe what to fix>
</REVIEW>
No other text outside the <REVIEW> block. No explanations. Choose APPROVE or REVISE based on your assessment of the result above.
]])
                return { stage = "review", prompt = constrained_prompt }
            else
                logger.warn(string.format("[MULTI-STAGE] Review parse failed after %d retries. Defaulting to REVISE (safe fallback). Error: %s", self._review_retries, err))
                self.review = { verdict = "REVISE", correction = "Reviewer response could not be parsed into a structured verdict after retry. Please regenerate with clearer output.", raw = utils.trim(llm_response) }
            end
        else

            self.review = review

        end

        if self.review.verdict == "APPROVE" then
            self.state = states.STATES.APPROVED
            local done_step = { stage = "done", result = self:get_accumulated_result(), iterations = self.iteration }
            -- [MSV8:false-success] honest status when last execution failed but reviewer approved
            if self._last_exec_failed then
                done_step.unfinished = true
            end
            return done_step
        end
        if self.review.verdict == "PARTIAL" then
            -- Partial approval: log which parts passed, treat as REVISE for the failed parts
            logger.info(string.format("[MULTI-STAGE] PARTIAL approval: some criteria passed, revising failed parts."))
            self.state = states.STATES.PARTIAL
            if self.iteration >= self.max_iterations then
                -- If we've exhausted iterations, force-approve the partial result
                logger.warn("[MULTI-STAGE] Partial approval with max iterations reached. Force-approving partial result.")
                self.state = states.STATES.APPROVED
                return { stage = "done", result = self:get_accumulated_result(), iterations = self.iteration, partial_approval = true, unfinished = true }
            end
            self.intent_raw = self:_merge_correction(self.review.correction)
            self.state = states.STATES.REVISING
            self.iteration = self.iteration + 1
            return { stage = "generate", system_context = self:build_generate_system_context(), prompt = self:build_generate_user_message() }
        end
        if self.review.verdict == "REVISE" then
            if self.iteration >= self.max_iterations then
                self.state = states.STATES.ERROR

                return {
                    stage = "error",
                    message = string.format(
                        "Failed to satisfy intent after %d iterations. Last correction: %s",
                        self.iteration, self.review.correction
                    ),
                }
            end

            self.intent_raw = self:_merge_correction(self.review.correction)
            self.state      = states.STATES.REVISING
            self.iteration  = self.iteration + 1

            return { stage = "generate", system_context = self:build_generate_system_context(), prompt = self:build_generate_user_message() }

        end
    end

    return { stage = "error", message = "Unexpected state: " .. self.state }
end

-- [MSV2:usage-accounting] runner reports real token usage when server provides it
-- [MSV3:budget-v2] count only UNCACHED prompt + completion; real usage disables heuristic
function M.account_usage(host, prompt_tokens, completion_tokens, cached_tokens)
    local self = host -- local alias keeps the extracted body byte-identical
    self._real_usage = true
    local p = tonumber(prompt_tokens) or 0
    local c = tonumber(completion_tokens) or 0
    local k = tonumber(cached_tokens) or 0
    if k > p then k = p end
    self.total_tokens_used = (self.total_tokens_used or 0) + (p - k) + c
end

return M