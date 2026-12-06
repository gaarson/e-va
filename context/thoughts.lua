-- context/thoughts.lua
-- Thoughts and search history, extracted verbatim from context/manager.lua.

local M = {}

-- ============================================================================
-- THOUGHTS
-- ============================================================================

function M.add_thought(ctx, turn, thought_text, agent_name) -- [MSV5:reasoning-echo]
    ctx.thoughts = ctx.thoughts or {}
    -- Clean: strip markdown formatting for storage
    local clean = thought_text:gsub("```[^\n]*\n", ""):gsub("```", "")
    table.insert(ctx.thoughts, { turn = turn, content = clean, agent = agent_name }) -- [MSV5:reasoning-echo]
    -- Keep last 50 thoughts
    while #ctx.thoughts > 50 do
        table.remove(ctx.thoughts, 1)
    end
end

function M.get_thoughts_digest(ctx)
    local thoughts = ctx.thoughts or {}
    if #thoughts == 0 then return "" end
    -- Return last 5 thoughts as a digest
    local start_idx = math.max(1, #thoughts - 4)
    local parts = {}
    for i = start_idx, #thoughts do
        local t = thoughts[i]
        if t and t.content then
            table.insert(parts, string.format("Turn %d: %s", t.turn or "?", t.content:sub(1, 300)))
        end
    end
    return table.concat(parts, "\n")
end

-- ============================================================================
-- SEARCH HISTORY
-- ============================================================================

function M.has_searched(ctx, query)
    return ctx.search_history[query] ~= nil
end

function M.add_search_result(ctx, query, result)
    if ctx.search_history[query] == nil then
        ctx.search_history_order = ctx.search_history_order or {}
        table.insert(ctx.search_history_order, query)
    end
    ctx.search_history[query] = result
end

return M