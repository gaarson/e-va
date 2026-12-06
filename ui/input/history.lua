-- ui/input/history.lua
-- ============================================================================
-- INPUT HISTORY
-- ============================================================================
local strings = require('utils.strings')

local M = {
    items = {},
    cap = 50,
}
function M.save(text)
    if not text or strings.trim(text) == '' then return end
    local last = M.items[#M.items]
    if last ~= text then
        table.insert(M.items, text)
        while #M.items > M.cap do
            table.remove(M.items, 1)
        end
    end
end
function M.clear()
    M.items = {}
end

return M