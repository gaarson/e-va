-- ui/input/utf8.lua
-- ============================================================================
-- UTF-8 HELPERS
-- ============================================================================
local M = {}
function M.char_len_at(s, pos)
    if pos > #s then return 0 end
    local c = s:byte(pos)
    if c < 0x80 then return 1
    elseif c < 0xE0 then return 2
    elseif c < 0xF0 then return 3
    else return 4 end
end
function M.char_count(s)
    local count, i = 0, 1
    while i <= #s do
        count = count + 1
        i = i + M.char_len_at(s, i)
    end
    return count
end
function M.visible_len(s)
    return M.char_count(s)
end
function M.byte_pos_of_char(s, char_idx)
    local bpos, cidx = 1, 1
    while cidx < char_idx and bpos <= #s do
        bpos = bpos + M.char_len_at(s, bpos)
        cidx = cidx + 1
    end
    return bpos
end
function M.remove_char_at(s, char_idx)
    local bpos = M.byte_pos_of_char(s, char_idx)
    local clen = M.char_len_at(s, bpos)
    if clen == 0 then return s end
    return s:sub(1, bpos - 1) .. s:sub(bpos + clen)
end
function M.insert_char_at(s, char_idx, char_bytes)
    local bpos = M.byte_pos_of_char(s, char_idx)
    return s:sub(1, bpos - 1) .. char_bytes .. s:sub(bpos)
end

return M