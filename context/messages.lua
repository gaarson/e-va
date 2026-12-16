-- context/messages.lua
-- Message-history operations, extracted verbatim from context/manager.lua.
-- History is ALWAYS accessed through the live table (never copied into a local).

local utils  = require("utils")
local logger = require("logger")
local limits = require("context.limits")
local markers = require("protocol.markers") -- [AUDIT A1]

-- Lazy accessors: pipeline.compact calls back into this module, so it must be
-- resolved on first use to break the load-order cycle.
local _pipeline, _messages
local function pipeline()
    if not _pipeline then _pipeline = require("context.pipeline") end
    return _pipeline
end

-- ============================================================================
-- MESSAGE HISTORY (APPEND-ONLY + EPOCHAL COMPACTION)
-- ============================================================================
-- [MSV2:append-only] History is append-only between compaction epochs.
-- New tool outputs are truncated ONCE at insert time; old messages are never rewritten.
local M = {}

function M.add_message(ctx, agent_name, role, content, kind) -- [MSV4:msg-kind]
    ctx.history[agent_name] = ctx.history[agent_name] or {}
    local cap = limits.tool_output_cap(ctx)
    -- [DOCS-LEDGER] Documentation payloads are NEVER head-truncated. The cap exists to stop huge
    -- tool dumps from flooding history; slicing a <tool_docs> block mid-tag would leave the model
    -- with an unterminated, misleading instruction. Doc-only responses (kind='tool_docs', set by
    -- command_flow when tool_registry returns res.doc_only) are already size-bounded upstream by
    -- context_injection.tool_docs.max_doc_chars, so they pass through byte-complete.
    if kind ~= "tool_docs" and role == "user" and type(content) == "string" and #content > cap then
        local head = content:sub(1, 32)
        -- [AUDIT A1] Anchored prefix tests moved onto markers.match_head(). The 'or' chain,
        -- its short-circuit order and the enclosing role/kind/size guard are unchanged;
        -- match_head() is a literal anchored compare, equivalent to the '^%[...' patterns.
        if markers.match_head(head, "SHELL") or markers.match_head(head, "SEARCH")
            or markers.match_head(head, "FILE") or markers.match_head(head, "TOOL")
            or markers.match_head(head, "MCP") then
            content = content:sub(1, cap) .. "\n... [truncated]"
        end
    end
    table.insert(ctx.history[agent_name], { role = role, content = content, kind = kind }) -- [MSV4:msg-kind]
    -- Emergency valve ONLY: 2x configured limits. Normal path never rewrites history.
    local h = ctx.history[agent_name]
    local max_msgs = limits.max_messages(ctx)
    local max_tokens = limits.max_tokens(ctx)
    local total_chars = 0
    for _, m in ipairs(h) do total_chars = total_chars + #(m.content or "") end
    if #h > max_msgs * 3 or math.floor(total_chars / 4) > max_tokens * 3 then
        logger.warn(string.format("[MANAGER] Hard cap exceeded for '%s' -> epoch compaction", agent_name))
        pipeline().compact(ctx, agent_name)
    end
end

function M.get_history(ctx, agent_name)
    return ctx.history[agent_name] or {}
end

--- Deduplicate consecutive identical messages (role + content).
function M.deduplicate_consecutive_messages(ctx, agent_name)
    local history = M.get_history(ctx, agent_name)
    if #history < 2 then return 0 end
    local write_idx = 1
    history[1] = history[1]
    for i = 2, #history do
        if history[i].role ~= history[write_idx].role or history[i].content ~= history[write_idx].content then
            write_idx = write_idx + 1
            history[write_idx] = history[i]
        end
    end
    local removed = #history - write_idx
    for i = #history, write_idx + 1, -1 do
        history[i] = nil
    end
    if removed > 0 then
        logger.info(string.format("[MANAGER] Dedup consecutive: removed %d for '%s'", removed, agent_name))
    end
    return removed
end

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
-- MESSAGE MANIPULATION
-- ============================================================================

function M.drop_last_message(ctx, agent_name)
    local history = M.get_history(ctx, agent_name)
    if #history == 0 then return false end
    table.remove(history)
    return true
end

function M.replace_last_assistant_message(ctx, agent_name, new_content)
    local history = M.get_history(ctx, agent_name)
    for i = #history, 1, -1 do
        if history[i].role == "assistant" then
            history[i].content = new_content
            return true
        end
    end
    return false
end

-- ============================================================================
-- SUMMARIZE HISTORY (explicit call)
-- ============================================================================

function M.summarize_history(ctx, agent_name, keep_count)
    local history = M.get_history(ctx, agent_name)
    if not keep_count or keep_count < 1 then keep_count = 3 end
    if #history <= keep_count then return "Nothing to summarize." end
    -- Summarize all but the last keep_count messages
    local summarize_to = #history - keep_count
    if summarize_to < 2 then return "Nothing to summarize." end

    local summary_parts = {}
    for i = 2, summarize_to do
        local msg = history[i]
        if msg and msg.content then
            table.insert(summary_parts, string.format("[%s]: %s", msg.role, msg.content:sub(1, 200)))
        end
    end
    local summary_text = "[SUMMARY]\n" .. table.concat(summary_parts, "\n")
    -- Remove summarized messages (preserve system prompt at index 1) and insert summary at position 2
    for i = summarize_to, 2, -1 do
        table.remove(history, i)
    end
    table.insert(history, 2, { role = "user", content = summary_text })

    logger.info(string.format("[MANAGER] Summarized %d messages for '%s'", summarize_to, agent_name))
    return string.format("Summarized %d messages into digest.", summarize_to)
end

return M
