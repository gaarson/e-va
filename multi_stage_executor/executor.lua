local utils = require("utils")
local registry = require("tool_registry")
local logger = require("logger")
local states = require("multi_stage_executor.states")
local prompts = require("multi_stage_executor.prompts")
local parsers = require("multi_stage_executor.parsers")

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


function M:build_intent_prompt(task, project_context)
    local tools_list = {}
    local guidelines = {}
    for name, tool in pairs(registry.tools) do
        if registry.is_tool_allowed(self.ctx.config.AGENTS[self.agent_name], name) then
            tools_list[#tools_list + 1] = string.format("- %s: %s", name, tool.desc or "(no description)")
            -- Collect intent guidelines from manifests
            if tool.manifest and tool.manifest.intent_guideline then
                guidelines[#guidelines + 1] = tool.manifest.intent_guideline
            end
        end
    end
    table.sort(tools_list)
    local guidelines_str = ""
    if #guidelines > 0 then
        guidelines_str = "\n\nTOOL SELECTION GUIDELINES:\n" .. table.concat(guidelines, "\n")
    end
    return parsers.render(self.prompts.intent, {
        task_description     = task or "",
        project_context      = project_context or "",
        available_tools_list = table.concat(tools_list, "\n"),
        tool_selection_guidelines = guidelines_str,
    })
end

function M:build_generate_system_context()
    local tool_name = self.intent and self.intent.TOOL or ""
    local tool = registry.tools[tool_name]
    -- [MSV2:build-context-hook] tool-specific ground truth (files OR live observations)
    local ms = tool and tool.manifest and tool.manifest.ms
    if ms and type(ms.build_context) == "function" then
        local ok, custom = pcall(ms.build_context, self.ctx, self.intent or {})
        if ok and type(custom) == "string" and custom ~= "" then
            local hint0 = ""
            if tool.manifest.generate_hint then
                if type(tool.manifest.generate_hint) == "function" then
                    local hok2, hout2 = pcall(tool.manifest.generate_hint) -- [MSV5:hook-hardening]
                    hint0 = (hok2 and type(hout2) == "string") and hout2 or ""
                else
                    hint0 = tool.manifest.generate_hint
                end
            end
            return parsers.render(self.prompts.generate_system or prompts.DEFAULT_GENERATE_SYSTEM, {
                context_block = "\n" .. custom,
                tool_specific_hint = hint0 ~= "" and ("\n" .. hint0) or "",
            })
        end
    end
    local tool_hint = ""
    if tool and tool.manifest then
        if type(tool.manifest.generate_hint) == "function" then
            local hok, hout = pcall(tool.manifest.generate_hint) -- [MSV5:hook-hardening]
            tool_hint = (hok and type(hout) == "string") and hout or ""
        elseif tool.manifest.generate_hint then
            tool_hint = tool.manifest.generate_hint
        end
    end
    local hint_block = ""
    if tool_hint ~= "" then
        hint_block = "\n\n" .. tool_hint
    end
    -- Normalize file_path for KB key comparison
    local norm_file_path = self.file_path or ''
    if norm_file_path ~= '' and self.ctx and self.ctx.config and self.ctx.config.PROJECT_ROOT then
        norm_file_path = utils.normalize_path(self.ctx.config.PROJECT_ROOT, norm_file_path)
    end
    -- Determine file block status attribute (revision iterations mark previous state)
    local file_status_attr = ''
    if self.iteration > 1 then
        file_status_attr = ' status="CURRENT_STATE_AFTER_PREVIOUS_ATTEMPT"'
    end
    -- Build context block from knowledge_base (relevant source files)
    local context_block = ''
    local max_context_chars = self.max_context_chars
    local collected = {}
    local total_len = 0
    -- [MSV4:diff-revision] on revisions send a diff instead of the full file when shorter
    local function maybe_diff(path, fc)
        self._ctx_snapshot = self._ctx_snapshot or {}
        local prev = self._ctx_snapshot[path]
        local out = fc
        if self.iteration > 1 and prev and prev ~= fc then
            local okd, d = pcall(utils.compute_diff, prev, fc, path, path)
            if okd and type(d) == "string" and #d < #fc then out = d end
        end
        self._ctx_snapshot[path] = fc
        return out
    end
    if self.ctx and self.ctx.knowledge_base then
        local kb = self.ctx.knowledge_base
        local intent_text = self.intent_raw or ''
        local task_text = self.task or ''
        local file_path = norm_file_path
        local sorted_keys = {}
        for path in pairs(kb) do
            sorted_keys[#sorted_keys + 1] = path
        end
        table.sort(sorted_keys)
        for _, path in ipairs(sorted_keys) do
            local file_content = kb[path]
            if total_len < max_context_chars then
                local is_relevant = false
                if intent_text:find(path, 1, true) then
                    is_relevant = true
                elseif task_text:find(path, 1, true) then
                    is_relevant = true
                end
                if file_path ~= '' and path == file_path then
                    is_relevant = true
                end
                if is_relevant then
                    local remaining = max_context_chars - total_len
                    local fc = file_content
                    if #fc > remaining - 50 then
                        fc = fc:sub(1, math.max(remaining - 50, 0)) .. '\n...[truncated]'
                    end
                    fc = maybe_diff(path, fc) -- [MSV4:diff-revision]
                    local block = string.format('<file path="%s"%s>\n%s\n</file>', path, file_status_attr, fc)
                    collected[#collected + 1] = block
                    total_len = total_len + #block
                end
            end
        end
    end
    -- If target file not in KB, try reading from disk
    if self.file_path and self.file_path ~= '' then
        local already_included = false
        for _, block in ipairs(collected) do
            if block:find(norm_file_path, 1, true) then
                already_included = true
                break
            end
        end
        if not already_included and self.ctx and self.ctx.config and self.ctx.config.PROJECT_ROOT then
            local full_path = self.ctx.config.PROJECT_ROOT .. '/' .. norm_file_path
            local f = io.open(full_path, 'r')
            if f then
                local fc = f:read('*a')
                f:close()
                local remaining = max_context_chars - total_len
                if remaining > 100 then
                    if #fc > remaining - 50 then
                        fc = fc:sub(1, math.max(remaining - 50, 0)) .. '\n...[truncated]'
                    end
                    fc = maybe_diff(norm_file_path, fc) -- [MSV4:diff-revision]
                    local block = string.format('<file path="%s"%s>\n%s\n</file>', norm_file_path, file_status_attr, fc)
                    collected[#collected + 1] = block
                end
            end
        end
    end
    if #collected > 0 then
        local sep = '\n'
        context_block = sep .. '<project_context>' .. sep .. 'Relevant source files for reference (use as ground truth):' .. sep .. table.concat(collected, sep) .. sep .. '</project_context>'
    end
    -- Include thinking history so generate stage has awareness of prior reasoning
    if self.ctx and self.ctx.thoughts and #self.ctx.thoughts > 0 then
        -- [MSV2:thoughts-cap] last 3 thoughts, each <= 1500 chars
        local thoughts_lines = {}
        local start_idx = math.max(1, #self.ctx.thoughts - 2)
        for i = start_idx, #self.ctx.thoughts do
            local th = self.ctx.thoughts[i]
            local c = th.content or ""
            if #c > 1500 then c = c:sub(1, 1500) .. "...[truncated]" end
            table.insert(thoughts_lines, c)
        end
        context_block = context_block .. '\n\n<thinking_history>\n' .. table.concat(thoughts_lines, '\n') .. '\n</thinking_history>'
    end
    local template = self.prompts.generate_system or prompts.DEFAULT_GENERATE_SYSTEM
    return parsers.render(template, {
        context_block = context_block,
        tool_specific_hint = hint_block,
    })
end
function M:build_generate_user_message()
    local tool_name = self.intent and self.intent.TOOL or ""
    local feedback_block = ""
    if self.tool_failures and self.tool_failures[tool_name] and self.tool_failures[tool_name] >= 2 then
        feedback_block = "\n\n<FEEDBACK>\nThis tool ('" .. tool_name .. "') has failed " .. self.tool_failures[tool_name] .. " times previously.\nReview past corrections carefully and ensure the payload addresses ALL previous issues.\n</FEEDBACK>"
    end
    local template = self.prompts.generate_user or prompts.DEFAULT_GENERATE_USER
    return parsers.render(template, {
        intent_text = self.intent_raw or "",
        feedback_block = feedback_block,
    })
end
-- DEPRECATED: Kept for backward compatibility with tests.
function M:build_generate_prompt()
    return self:build_generate_system_context() .. "\n\n" .. self:build_generate_user_message()
end

function M:build_review_prompt()
    local tool_name = self.intent and self.intent.TOOL or ""
    local tool = registry.tools[tool_name]
    local tool_checks = ""
    if tool and tool.manifest then
        if type(tool.manifest.review_checks) == "function" then
            local cok2, cout = pcall(tool.manifest.review_checks) -- [MSV5:hook-hardening]
            tool_checks = (cok2 and type(cout) == "string") and cout or ""
        elseif tool.manifest.review_checks then
            tool_checks = tool.manifest.review_checks
        end
    end
    local checks_block = ""
    if tool_checks ~= "" then
        checks_block = "\n\n" .. tool_checks
    end

    return parsers.render(self.prompts.review, {
        intent_text      = self.intent_raw or "",
        payload_text     = self.payload or "",
        execution_output = self.last_result or "",
        tool_specific_checks = checks_block,
    })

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


function M:feed_response(llm_response)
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

function M:feed_execution_result(output)
    if self.state ~= states.STATES.COMMAND_READY then
        return { stage = "error", message = "Not in COMMAND_READY state." }
    end

    local output_str

    local signal_str

    if type(output) == "table" then
        output_str = output.output ~= nil and tostring(output.output) or ""
        signal_str = output.signal ~= nil and tostring(output.signal) or ""
    elseif type(output) == "string" then
        output_str = output
        signal_str = ""
    else
        output_str = tostring(output or "")
        signal_str = ""
    end

    local result_parts = {}

    if signal_str ~= "" then
        table.insert(result_parts, string.format("[SIGNAL] %s", signal_str))
    end

    if output_str ~= "" then
        table.insert(result_parts, string.format("[OUTPUT] %s", output_str))
    end

    local enriched_result = table.concat(result_parts, "\n")

    if enriched_result == "" then
        enriched_result = "<empty output>"
    end

    local tool_name = self.intent and self.intent.TOOL or ""
    local tool = registry.tools[tool_name]
    if tool and tool.manifest and tool.manifest.enrich_result then
        local eok, eout = pcall(tool.manifest.enrich_result, enriched_result, self.ctx, self.payload, self.intent, self.file_path) -- [MSV5:hook-hardening]
        if eok and type(eout) == "string" then enriched_result = eout
        else logger.warn(string.format("[MULTI-STAGE] enrich_result hook failed for '%s': %s", tool_name, tostring(eout))) end
    end

    self.last_result = enriched_result
    table.insert(self.execution_results, enriched_result)
    -- [MSV2:classify-v2] classify receives the FULL result table; signal ERROR counts as failure.
    local signal_failure = signal_str:find('FAILURE') ~= nil or signal_str:find('ERROR') ~= nil
    local has_failure
    local classify_input = (type(output) == "table") and output or { output = output_str, signal = signal_str }
    if tool and tool.manifest and tool.manifest.classify then
        local ok = registry.classify_result(tool_name, classify_input) -- [MSV5:hook-hardening]
        has_failure = signal_failure or (not ok)
    else
        has_failure = signal_failure
            or output_str:find('%[PATCH FAILED%]') ~= nil
            or output_str:find('%[ERROR%]') ~= nil
            or output_str:find('%[DISK ERROR%]') ~= nil
            or output_str:find('%[MCP EXECUTION ERROR%]') ~= nil
            or output_str:find('%[MCP IPC ERROR%]') ~= nil
    end
    if has_failure then
        self.tool_failures[tool_name] = (self.tool_failures[tool_name] or 0) + 1
        logger.info(string.format("[MULTI-STAGE] Tool failure detected for '%s' (count: %d)", tool_name, self.tool_failures[tool_name]))
    end
    -- FIX #5: If execution failed and we have iterations left, retry generation instead of reviewing
    -- [MSV3:retry-policy] honor manifest policy.retry_on_fail=false
    local retry_allowed = (self.episode_policy == nil) or (self.episode_policy.retry_on_fail ~= false)
    if has_failure and not retry_allowed then
      self.state = states.STATES.ERROR
      return { stage = "error", message = "Execution failed and retry_on_fail=false: " .. output_str:sub(1, 300) }
    end
    if has_failure and retry_allowed and self.iteration < self.max_iterations then
        local error_snippet = output_str:sub(1, 500)
        local correction = 'EXECUTION FAILED: ' .. error_snippet .. '. Fix the payload to avoid this error.'
        logger.info(string.format('[MULTI-STAGE] Execution failed, retrying generation (iteration %d/%d)', self.iteration + 1, self.max_iterations))
        self.intent_raw = self:_merge_correction(correction)
        self.state      = states.STATES.REVISING
        self.iteration  = self.iteration + 1
        return { stage = 'generate', system_context = self:build_generate_system_context(), prompt = self:build_generate_user_message() }
    end
    -- [MSV8:false-success] remember if last execution failed (for honest status on APPROVE)
    self._last_exec_failed = has_failure or nil
    self.state = states.STATES.REVIEWING
    return { stage = "review", prompt = self:build_review_prompt() }
end


function M:_merge_correction(correction)
    local new_corrections = self.corrections
    table.insert(new_corrections, correction)
    -- [MSV10:revision-dedup] Store original intent base once; rebuild REVISION from scratch each time (O(n) not O(n²))
    if not self._intent_base then
        self._intent_base = self.intent_raw or (self.intent and self.intent.raw) or ""
    end
    local revision_parts = {}
    -- Fix #4: Keep full corrections for iterations 1-3 (not 1-2)
    if #new_corrections <= 3 then
        for i, c in ipairs(new_corrections) do
            table.insert(revision_parts, string.format("Correction #%d:\n%s", i, c))
        end
    else
        -- Summarize ALL earlier corrections into a single accumulated paragraph
        local accumulated = {}
        for i = 1, #new_corrections - 1 do
            table.insert(accumulated, parsers.summarize_correction(new_corrections[i]))
        end
        table.insert(revision_parts, "Accumulated reviewer notes (iterations 1-" .. (#new_corrections - 1) .. "):\n" .. table.concat(accumulated, ". ") .. ".")
        -- Keep only the latest correction in full
        table.insert(revision_parts, string.format("Correction #%d (latest):\n%s", #new_corrections, new_corrections[#new_corrections]))
    end
    return self._intent_base
        .. "\n\n<REVISION iteration=\"" .. self.iteration .. "\">\n"
        .. "Previous attempt failed. Reviewer notes:\n"
        .. table.concat(revision_parts, "\n\n") .. "\n"
        .. "Adjust PAYLOAD accordingly. Keep GOAL and SUCCESS_CRITERIA.\n"
        .. "</REVISION>"
end


function M:get_accumulated_result()
    if #self.execution_results == 0 then
        return self.last_result or ''
    end
    return table.concat(self.execution_results, '\n\n--- ITERATION BOUNDARY ---\n\n')
end
-- [MSV2:usage-accounting] runner reports real token usage when server provides it
-- [MSV3:budget-v2] count only UNCACHED prompt + completion; real usage disables heuristic
function M:account_usage(prompt_tokens, completion_tokens, cached_tokens)
  self._real_usage = true
  local p = tonumber(prompt_tokens) or 0
  local c = tonumber(completion_tokens) or 0
  local k = tonumber(cached_tokens) or 0
  if k > p then k = p end
  self.total_tokens_used = (self.total_tokens_used or 0) + (p - k) + c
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
    self._ctx_snapshot = {} -- [MSV4:diff-revision]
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
-- [MSV6:episode-budget] unified budget check for ro/mixed episodes (tokens + wall clock)
function M:_episode_budget_exhausted()
    local budget = self:calculate_token_budget()
    if (self.total_tokens_used or 0) > budget then return true, "token budget" end
    local pol = self.episode_policy or (self.readonly_profile and self.readonly_profile.policy) or {}
    local lim = self.ctx and self.ctx.config and self.ctx.config.LIMITS
    local max_sec = pol.max_seconds or (lim and lim.MS_EPISODE_MAX_SECONDS) or 300
    if self._episode_started and (os.time() - self._episode_started) > max_sec then return true, "time budget" end
    return false
end
function M:start_readonly(task, tool_name, payload, profile)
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
function M:feed_readonly_result(result, observation)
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
function M:build_next_action_prompt()
    local obs = self.observations[#self.observations] or self.last_result or ""
    if #obs > 6000 then obs = obs:sub(1, 6000) .. "\n...[truncated]" end
    local max_steps = (self.readonly_profile.policy and self.readonly_profile.policy.max_steps) or 1
    -- [MSV3:multi-tool] allow switching among read-only siblings of the same MCP server
    local tools_block, format_rule
    if self.episode_tools and #self.episode_tools > 1 then
      tools_block = "Allowed tools:\n" .. table.concat(self.episode_tools, "\n")
      format_rule = "Otherwise output ONLY one line: tool_name:{json payload} using an allowed tool."
    else
      tools_block = "Tool: " .. tostring(self.intent.TOOL)
      format_rule = "Otherwise output ONLY a new JSON payload for the SAME tool to gather the missing data."
    end
    return string.format([[
[NEXT ACTION - EPISODE]
Goal: %s
%s
Steps used: %d / %d
Latest observation:
<observation>
%s
</observation>
If the goal is satisfied, output exactly: DONE
%s
No explanations, no markers.]],
        self.intent.GOAL, tools_block, self.readonly_steps, max_steps, obs, format_rule)
end
function M:feed_next_action(content)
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
function M:_capture_fs()
    self._fs_before = {}
    local fs = self.ctx and self.ctx.file_states
    if type(fs) == "table" then for k, v in pairs(fs) do self._fs_before[k] = v end end
end
-- [MSV6:crystal-v2] mutation domain for the crystallized header
function M:_mutation_domain()
    local rp = self.readonly_profile
    if rp and rp.mutation_domain then return rp.mutation_domain end
    local mf = registry.get_manifest(self.intent and self.intent.TOOL or "")
    local ms = mf and mf.ms
    if ms and ms.mutation_domain then return ms.mutation_domain end
    return "unknown"
end
-- Deterministic crystallization: knowledge, not raw dump.
function M:get_crystallized()
    local last = self.last_result or ""
    if #last > 4000 then last = last:sub(1, 4000) .. "\n...[truncated]" end
    local fails = 0
    for _, c in pairs(self.tool_failures or {}) do fails = fails + c end
    local parts = {
        string.format("ok=%s tool=%s domain=%s target=%s steps=%d failed_attempts=%d",
            tostring(self.state == states.STATES.APPROVED), self.intent and self.intent.TOOL or "?", self:_mutation_domain(),
            (self.file_path ~= "" and self.file_path) or "-", (self.readonly_steps or self.iteration or 0), fails), -- [MSV4:mixed-episode]
    }
    if #self.observations > 0 then
        local obs = self.observations[#self.observations]
        if #obs > 2000 then obs = obs:sub(1, 2000) .. "...[truncated]" end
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
function M:attach_observation(observation)
    if observation and observation ~= "" then
        self.last_result = (self.last_result or "") .. "\n<observation>\n" .. observation .. "\n</observation>"
        table.insert(self.observations, observation)
    end
end
return M