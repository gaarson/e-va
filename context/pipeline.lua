-- context/pipeline.lua
-- Compaction pipeline stages, extracted verbatim from context/manager.lua.
-- History is ALWAYS accessed through the live table returned by
-- context.messages.get_history (never copied into a local).

local utils  = require("utils")
local logger = require("logger")
local limits = require("context.limits")

-- Lazy accessor: context/messages.lua owns get_history. Resolved on first use so
-- this module can be loaded independently of the messages module's load order.
local _messages
local function messages()
    if not _messages then _messages = require("context.messages") end
    return _messages
end

-- ============================================================================
-- STEP 1: DEDUPLICATE FILE CONTEXTS
-- ============================================================================

--- Remove <file_context> blocks from older messages when a newer one exists for the same path.
local function _dedup_file_contexts(ctx, agent_name)
    local history = messages().get_history(ctx, agent_name)
    if #history < 2 then return end

    -- Find latest occurrence index for each file_context path
    local latest_occurrence = {}
    for i = 1, #history do
        local msg = history[i]
        if msg and msg.content then
            for path in msg.content:gmatch('<file_context%s+path="([^"]+)"') do
                latest_occurrence[path] = i
            end
        end
    end

    -- Remove stale file_context blocks from older messages
    -- Index 1 is the task definition message; never mutate it.
    local removed = 0
    for i = 2, #history do
        local msg = history[i]
        if msg and msg.content and #msg.content > 100 then
            local original = msg.content
            local new_content = msg.content
            for path, latest_idx in pairs(latest_occurrence) do
                if latest_idx > i then
                    local escaped_path = path:gsub("([%.%+%-%*%[%]%(%)%$%^])", "%%%1")
                    new_content = new_content:gsub('<file_context%s+path="' .. escaped_path .. '">.-</file_context>', '')
                end
            end
            new_content = new_content:gsub("\n\n\n+", "\n\n")
            if new_content ~= original then
                msg.content = utils.trim(new_content)
                removed = removed + 1
            end
        end
    end
    if removed > 0 then
        logger.info(string.format("[MANAGER] Dedup file contexts: cleaned %d message(s) for '%s'", removed, agent_name))
    end
end

-- ============================================================================
-- STEP 3: SLIDING WINDOW
-- ============================================================================

--- Drop oldest messages beyond the max_messages limit (keep system prompt at index 1).
local function _sliding_window(ctx, agent_name)
    local history = messages().get_history(ctx, agent_name)
    local max_msgs = limits.max_messages(ctx)
    if #history <= max_msgs then return end

    -- Keep first message (system prompt) and drop from the front
    local excess = #history - max_msgs
    for i = 1, excess do
        table.remove(history, 2) -- remove index 2 (first non-system message)
    end
    logger.info(string.format("[MANAGER] Sliding window: dropped %d oldest message(s) for '%s'", excess, agent_name))
end

-- ============================================================================
-- STEP 4: TOKEN BUDGET CHECK
-- ============================================================================

--- If total estimated tokens exceed budget, summarize the oldest messages.
local function _token_budget_check(ctx, agent_name)
    local history = messages().get_history(ctx, agent_name)
    if #history < 10 then return end -- don't summarize very short histories

    local max_tokens = limits.max_tokens(ctx)
    local total_chars = 0
    for i = 1, #history do
        local msg = history[i]
        if msg and msg.content then
            total_chars = total_chars + #msg.content
        end
    end

    -- Rough estimate: chars / 4 ≈ tokens
    local estimated_tokens = math.floor(total_chars / 4)
    if estimated_tokens <= max_tokens then return end

    -- Summarize the oldest half (excluding system prompt at index 1)
    local summarize_from = 2
    local summarize_to = math.max(2, math.floor(#history / 2))
    if summarize_to <= summarize_from then return end

    local summary_parts = {}
    for i = summarize_from, summarize_to do
        local msg = history[i]
        if msg and msg.content then
            -- Keep first 200 chars of each message as a digest
            local snippet = msg.content:sub(1, 200)
            table.insert(summary_parts, string.format("[%s]: %s", msg.role, snippet))
        end
    end

    local summary_text = "[SUMMARY OF EARLIER CONVERSATION]\n" .. table.concat(summary_parts, "\n")
    -- Replace summarized messages with a single summary message
    for i = summarize_to, summarize_from, -1 do
        table.remove(history, i)
    end
    table.insert(history, summarize_from, { role = "user", content = summary_text })

    logger.info(string.format("[MANAGER] Token budget: summarized messages %d-%d into digest for '%s'",
        summarize_from, summarize_to, agent_name))
end

-- ============================================================================
-- PUBLIC PIPELINE
-- ============================================================================

local M = {}

--- Explicit compaction epoch: dedup file contexts, sliding window, token budget.
function M.compact(ctx, agent_name)
    _dedup_file_contexts(ctx, agent_name)
    _sliding_window(ctx, agent_name)
    _token_budget_check(ctx, agent_name)
end

-- Exposed for tests / direct stage invocation.
M.dedup_file_contexts = _dedup_file_contexts
M.sliding_window      = _sliding_window
M.token_budget_check  = _token_budget_check

return M