local registry = require("tool_registry")
local logger = require("logger")
local states = require("multi_stage_executor.states")
local parsers = require("multi_stage_executor.parsers")
local markers = require("protocol.markers") -- [AUDIT A1]

-- ============================================================================
-- [MSV2:result-extract] Execution-result ingestion + revision bookkeeping,
-- extracted verbatim from multi_stage_executor/executor.lua.
-- PURE STRUCTURAL REFACTOR: behavior is byte-identical to the original.
-- `host` is the executor instance; cross-module calls go through host methods.
-- ============================================================================

local M = {}

-- Type-dispatch + [SIGNAL]/[OUTPUT] assembly from the old feed_execution_result.
-- Returns output_str, signal_str and the enriched_result string ("<empty output>"
-- when nothing was produced).
function M.normalize_output(output)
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

    return output_str, signal_str, enriched_result
end

-- Runs the manifest enrich_result hook ([MSV5:hook-hardening]) and classifies the
-- outcome. Returns has_failure and the (possibly enriched) result string.
function M.detect_failure(host, tool_name, output_str, signal_str, classify_input, enriched_result)
    local self = host -- local alias keeps the extracted body byte-identical
    local tool = registry.tools[tool_name]
    if tool and tool.manifest and tool.manifest.enrich_result then
        local eok, eout = pcall(tool.manifest.enrich_result, enriched_result, self.ctx, self.payload, self.intent, self.file_path) -- [MSV5:hook-hardening]
        if eok and type(eout) == "string" then enriched_result = eout
        else logger.warn(string.format("[MULTI-STAGE] enrich_result hook failed for '%s': %s", tool_name, tostring(eout))) end
    end

    -- [MSV2:classify-v2] classify receives the FULL result table; signal ERROR counts as failure.
    local signal_failure = signal_str:find('FAILURE') ~= nil or signal_str:find('ERROR') ~= nil
    local has_failure
    if tool and tool.manifest and tool.manifest.classify then
        local ok = registry.classify_result(tool_name, classify_input) -- [MSV5:hook-hardening]
        has_failure = signal_failure or (not ok)
    else
        -- [AUDIT A1] Explicit per-key find() form, NOT markers.detect(): these checks are
        -- OR-ed, so the boolean outcome is order-independent and the conversion is provably
        -- behaviour-preserving. Each markers.find() is a plain substring search, exactly
        -- equivalent to the Lua patterns it replaces ('%[ERROR%]' == literal '[ERROR]').
        has_failure = signal_failure
            or markers.find(output_str, "PATCH_FAILED")
            or markers.find(output_str, "ERROR")
            or markers.find(output_str, "DISK_ERROR")
            or markers.find(output_str, "MCP_EXECUTION_ERROR")
            or markers.find(output_str, "MCP_IPC_ERROR")
    end

    return has_failure, enriched_result
end

function M.feed_execution_result(host, output)
    local self = host -- local alias keeps the extracted body byte-identical
    if self.state ~= states.STATES.COMMAND_READY then
        return { stage = "error", message = "Not in COMMAND_READY state." }
    end

    local output_str, signal_str, enriched_result = M.normalize_output(output)

    local tool_name = self.intent and self.intent.TOOL or ""
    -- [MSV2:classify-v2] classify receives the FULL result table; signal ERROR counts as failure.
    local classify_input = (type(output) == "table") and output or { output = output_str, signal = signal_str }
    local has_failure = M.detect_failure(self, tool_name, output_str, signal_str, classify_input, enriched_result)

    self.last_result = enriched_result
    table.insert(self.execution_results, enriched_result)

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

function M.merge_correction(host, correction)
    local self = host -- local alias keeps the extracted body byte-identical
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

function M.get_accumulated_result(host)
    local self = host -- local alias keeps the extracted body byte-identical
    if #self.execution_results == 0 then
        return self.last_result or ''
    end
    return table.concat(self.execution_results, '\n\n--- ITERATION BOUNDARY ---\n\n')
end
-- [MSV11:final-result] Latest attempt ONLY. get_accumulated_result concatenates every
-- iteration (including failed ones) separated by '--- ITERATION BOUNDARY ---', which is what
-- the error/warning path in agent/finalize.lua needs. On the SUCCESS path that blob leaks
-- broken intermediate diffs into the main agent's context even when the final file is valid,
-- so the success path uses this instead. get_accumulated_result stays untouched on purpose.
function M.get_final_result(host)
    local self = host -- local alias keeps the extracted body byte-identical
    return self.last_result or ''
end
return M