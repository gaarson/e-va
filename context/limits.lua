-- context/limits.lua
-- Effective limit accessors resolved from flow_config (extracted verbatim
-- from context/manager.lua). Identical fallback defaults and precedence chains.

local M = {}

--- Get the effective max history messages from flow_config.
function M.max_messages(ctx)
    local fc = ctx.flow_config or {}
    if fc.max_messages then return fc.max_messages end
    if fc.storage and fc.storage.max_history_messages then return fc.storage.max_history_messages end
    return 200
end

--- Get the effective max tool output bytes from flow_config.
function M.tool_output_cap(ctx)
    local fc = ctx.flow_config or {}
    if fc.tool_output_cap then return fc.tool_output_cap end
    if fc.compression and fc.compression.max_tool_output_bytes then return fc.compression.max_tool_output_bytes end
    return 4096
end

--- Get the effective max history tokens from flow_config.
function M.max_tokens(ctx)
    local fc = ctx.flow_config or {}
    if fc.max_tokens then return fc.max_tokens end
    if fc.storage and fc.storage.max_history_tokens then return fc.storage.max_history_tokens end
    return 160000
end

return M