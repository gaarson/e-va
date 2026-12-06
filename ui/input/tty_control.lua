-- ui/input/tty_control.lua
-- ============================================================================
-- TTY CONTROL
-- ============================================================================
local tty = require('ui.tty')

local M = {}

function M.raw_enable()
    os.execute('stty raw -echo -icanon min 1 time 0 2>/dev/null')
end
function M.raw_restore()
    os.execute('stty sane 2>/dev/null')
end
--- Drains any pending bytes from the stdin buffer.
-- In non-TTY mode this is a no-op. In TTY mode, temporarily sets
-- the terminal to non-blocking mode, reads and discards all pending
-- bytes, then restores the terminal settings.
function M.flush_input()
    if not tty.is_tty then return end
    pcall(function()
        os.execute('stty raw -echo -icanon min 0 time 0 2>/dev/null')
        -- Drain stdin via shell to bypass Lua stdio buffer caching
        os.execute('while IFS= read -r -n1 -t 0.05 ch; do :; done 2>/dev/null')
        -- Also drain any bytes cached in Lua's internal stdio buffer
        while true do
            local ch = io.read(1)
            if ch == nil then break end
        end
        os.execute('stty sane 2>/dev/null')
    end)
end
function M.get_term_size()
    local f = io.popen('stty size 2>/dev/null')
    if f then
        local sz = f:read('*l')
        f:close()
        if sz then
            local rows, cols = sz:match('(%d+)%s+(%d+)')
            if rows and cols and tonumber(cols) > 0 and tonumber(rows) > 0 then
                return tonumber(cols), tonumber(rows)
            end
        end
    end
    return 80, 24
end

return M