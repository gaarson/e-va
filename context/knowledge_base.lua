-- context/knowledge_base.lua
-- Knowledge base / file state / tool-output ring buffer, extracted verbatim
-- from context/manager.lua. All ctx field names are preserved exactly.

local limits = require("context.limits")

local M = {}

-- ============================================================================
-- KNOWLEDGE BASE / FILE MANAGEMENT
-- ============================================================================

function M.add_file(ctx, path, content)
    ctx.knowledge_base[path] = content
    ctx.file_states[path] = "READ"
    -- Track access for ranking
    ctx.global_access_counter = (ctx.global_access_counter or 0) + 1
    ctx.file_access_rank[path] = ctx.global_access_counter
end

function M.pin_file(ctx, path)
    if not ctx.knowledge_base[path] then return false end
    ctx.pinned_files[path] = true
    return true
end

function M.unpin_file(ctx, path)
    if not ctx.pinned_files[path] then return false end
    ctx.pinned_files[path] = nil
    return true
end

function M.remove_file(ctx, path)
    local existed = ctx.knowledge_base[path] ~= nil
    ctx.knowledge_base[path] = nil
    ctx.pinned_files[path] = nil
    ctx.file_states[path] = nil
    ctx.file_access_rank[path] = nil
    return existed
end

function M.touch_file(ctx, path)
    -- No-op in new system: file_states is set on add_file.
end

-- ============================================================================
-- TOOL OUTPUTS (RING BUFFER)
-- ============================================================================

function M.add_tool_output(ctx, tool_name, output)
    ctx.recent_tool_outputs = ctx.recent_tool_outputs or {}
    local cap = limits.tool_output_cap(ctx)
    -- Truncate individual output if too large
    if #output > cap then
        output = output:sub(1, cap) .. "\n... [truncated]"
    end
    table.insert(ctx.recent_tool_outputs, { tool = tool_name, output = output, ts = os.time() })
    -- Keep last 20 outputs max
    local max_outputs = 20
    while #ctx.recent_tool_outputs > max_outputs do
        table.remove(ctx.recent_tool_outputs, 1)
    end
end

-- ============================================================================
-- TURN TRACKING
-- ============================================================================

function M.track_requested_file(ctx, path)
    ctx.turn_requested_files[path] = true
end

function M.clear_turn_requested_files(ctx)
    ctx.turn_requested_files = {}
end

return M