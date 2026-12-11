-- context/manager.lua
-- Unified context manager facade.
-- All implementations live in the submodules below; this file only wires them
-- together and keeps the small MS-state helpers inline. The exported key set is
-- IDENTICAL to the pre-refactor monolith (tools/optimize_context.lua,
-- context/feedback.lua, context/handoff.lua, context/command_flow.lua,
-- context_flow.lua and the test suite all depend on this surface).

local utils = require("utils")
local logger = require("logger")
local config_mod = require("context.config")
local tokenizer = require("context.tokenizer")

local limits   = require("context.limits")
local pipeline = require("context.pipeline")
local messages = require("context.messages")
local kb       = require("context.knowledge_base")
local commands = require("context.commands")
local thoughts = require("context.thoughts")

local M = {}

-- ============================================================================
-- RE-EXPORTS (by reference — same function objects as before)
-- ============================================================================
M.add_message   = messages.add_message
M.get_history   = messages.get_history
M.compact       = pipeline.compact

M.deduplicate_consecutive_messages = messages.deduplicate_consecutive_messages
M.drop_last_message                = messages.drop_last_message
M.replace_last_assistant_message   = messages.replace_last_assistant_message
M.summarize_history                = messages.summarize_history

M.add_file                 = kb.add_file
M.pin_file                 = kb.pin_file
M.unpin_file               = kb.unpin_file
M.remove_file              = kb.remove_file
M.touch_file               = kb.touch_file
M.add_tool_output          = kb.add_tool_output
M.track_requested_file     = kb.track_requested_file
M.clear_turn_requested_files = kb.clear_turn_requested_files

M.is_duplicate_command  = commands.is_duplicate_command
M.add_executed_command  = commands.add_executed_command

M.add_thought        = thoughts.add_thought
M.get_thoughts_digest = thoughts.get_thoughts_digest
M.has_searched       = thoughts.has_searched
M.add_search_result  = thoughts.add_search_result

-- ============================================================================
-- NO-OPS (kept for API compatibility)
-- ============================================================================

--- No-op: pruning is now handled by the pipeline in add_message.
function M.prune_history(ctx, agent_name)
    -- Pipeline runs on every add_message; no separate prune needed.
end

--- No-op: zone-based compression removed.
function M.compress_history(ctx, agent_name)
    -- Replaced by _token_budget_check in the pipeline.
end

--- No-op: proactive squash removed (decision #7).
function M.squash_last_mutation(ctx, agent_name)
    return false
end

-- ============================================================================
-- SQUASH (DEPRECATED — always false in new system)
-- ============================================================================

function M.should_squash(ctx, agent_name)
    return false
end

-- ============================================================================
-- MS STATE (circuit breaker + scoped short-form dedup)
-- ============================================================================

-- [MSV2:cb-feedback] MS episode outcome -> circuit breaker state (consecutive, reset on success)
function M.record_ms_outcome(ctx, tool_name, ok, fail_streak)
    local cb = ctx.config and ctx.config.CIRCUIT_BREAKER
    if not cb or not cb.enabled or not tool_name then return end
    ctx.circuit_breaker_state = ctx.circuit_breaker_state or {}
    local e = ctx.circuit_breaker_state[tool_name] or { failures = 0, triggered_turn = nil }
    if ok then
        e.failures = 0
        e.triggered_turn = nil
    else
        e.failures = (e.failures or 0) + (fail_streak or 1)
        if e.failures >= cb.threshold then
            e.triggered_turn = ctx.current_turn or 0
        end
    end
    ctx.circuit_breaker_state[tool_name] = e
end

-- [MSV2:scoped-dedup] MS short-form markers live separately and are cleared per plan step
function M.add_ms_executed(ctx, key)
    ctx.ms_executed = ctx.ms_executed or {}
    if key and key ~= "" then ctx.ms_executed[key] = true end
end

function M.is_ms_executed(ctx, key)
    return (ctx.ms_executed or {})[key] == true
end

-- [MSV6:dedup-invalidation] a fresh mutation re-opens the short-form for this target
function M.mark_file_mutated(ctx, path)
    if not path or path == "" then return end
    ctx.ms_executed = ctx.ms_executed or {}
    local suffix = ":" .. path
    for key in pairs(ctx.ms_executed) do
        if key:sub(-#suffix) == suffix then ctx.ms_executed[key] = nil end
    end
end

function M.clear_ms_executed(ctx)
    ctx.ms_executed = {}
end

-- ============================================================================
-- OPTIMIZE CONTEXT (replaces orchestrator.lua)
-- ============================================================================
--- Process optimization instructions (parsed JSON table).
function M.optimize_context(ctx, instructions)
    if type(instructions) ~= "table" then return end
    local results = {}
    -- Single file operations
    if instructions.remove_file then
        M.remove_file(ctx, instructions.remove_file)
        table.insert(results, "Removed: " .. instructions.remove_file)
    end
    if instructions.pin_file then
        M.pin_file(ctx, instructions.pin_file)
        table.insert(results, "Pinned: " .. instructions.pin_file)
    end
    if instructions.unpin_file then
        M.unpin_file(ctx, instructions.unpin_file)
        table.insert(results, "Unpinned: " .. instructions.unpin_file)
    end
    -- Batch file operations
    if type(instructions.remove_files) == "table" then
        for _, path in ipairs(instructions.remove_files) do
            M.remove_file(ctx, path)
            table.insert(results, "Removed: " .. path)
        end
    end
    if type(instructions.pin_files) == "table" then
        for _, path in ipairs(instructions.pin_files) do
            M.pin_file(ctx, path)
            table.insert(results, "Pinned: " .. path)
        end
    end
    if type(instructions.unpin_files) == "table" then
        for _, path in ipairs(instructions.unpin_files) do
            M.unpin_file(ctx, path)
            table.insert(results, "Unpinned: " .. path)
        end
    end
    -- Update summary
    if instructions.update_summary then
        ctx.task_summary = utils.trim(instructions.update_summary)
        table.insert(results, "Summary updated.")
    end
    -- [MSV2:explicit-compact] optimize_context:{"compact":true}
    if instructions.compact then
        local agent_name = instructions.agent_name
        if agent_name then M.compact(ctx, agent_name) else
            for a, _ in pairs(ctx.history) do M.compact(ctx, a) end
        end
        table.insert(results, "History compacted (epoch).")
    end
    -- Summarize history (deterministic, no LLM)
    if type(instructions.summarize_history) == "table" then
        local sh = instructions.summarize_history
        local agent_name = sh.agent_name or sh[1]
        local keep_count = sh.keep_count or sh[2] or 10
        if agent_name then
            M.summarize_history(ctx, agent_name, keep_count)
            table.insert(results, string.format("History summarized for '%s' (kept %d).", agent_name, keep_count))
        end
    end
    return #results > 0 and table.concat(results, "\n") or "No operations performed."
end

return M