-- ui/input/tty_control.lua
-- ============================================================================
-- TTY CONTROL
-- ============================================================================
local tty = require('ui.tty')

local M = {}
-- Terminal settings captured before entering raw mode, so they can be
-- replayed verbatim on restore instead of being reset to stty defaults.
M.saved_settings = nil
--- Wraps a saved stty string in single quotes so the shell passes it literally.
-- Embedded single quotes are escaped using the '\'' idiom.
local function quote(s)
    return "'" .. (s:gsub("'", "'\\''")) .. "'"
end
function M.raw_enable()
    -- Capture the user's current settings before we clobber them.
    local f = io.popen('stty -g 2>/dev/null')
    if f then
        local sz = f:read('*l')
        f:close()
        if sz and sz:match('%S') then
            M.saved_settings = sz:gsub('%s+$', '')
        end
    end
    os.execute('stty raw -echo -icanon min 1 time 0 2>/dev/null')
end
function M.raw_restore()
    if M.saved_settings then
        os.execute('stty ' .. quote(M.saved_settings) .. ' 2>/dev/null')
    else
        os.execute('stty sane 2>/dev/null')
    end
    M.saved_settings = nil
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