local M = {}
function M.trim(s)
    if not s then return "" end
    return (s:gsub("^%s*(.-)%s*$", "%1"))
end
function M.normalize_path(root, raw_path)
    if not raw_path then return "" end
    local p = M.trim(raw_path)
    p = p:gsub("^path%s*[:=]%s*", ""):gsub("^file%s*[:=]%s*", ""):gsub("['\"]", "")
    p = M.trim(p)
    p = p:gsub("^%./", "")
    if p == "." then return "" end
    local escaped_root = root:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
    if p:find("^" .. escaped_root) then
        p = p:sub(#root + 2)
    end
    return p:gsub("^/", "")
end
function M.shell_quote(str)
    if not str or str == "" then return "''" end
    return "'" .. str:gsub("'", "'\''") .. "'"
end
-- [MSV4:utf8-truncate] byte-safe UTF-8 truncation (shared)
function M.utf8_safe_truncate(s, max_len)
    if not s or #s <= max_len then return s end
    local cut = max_len
    -- Walk back past continuation bytes to find the start of the character
    while cut > 1 do
        local b = string.byte(s, cut)
        if b and b >= 0x80 and b < 0xC0 then cut = cut - 1 else break end
    end
    -- Now 'cut' points to either an ASCII byte or a lead byte
    local b = string.byte(s, cut)
    if b and b >= 0xC0 then
        local clen = b >= 0xF0 and 4 or (b >= 0xE0 and 3 or 2)
        if cut + clen - 1 > max_len then
            cut = cut - 1 -- character doesn't fit, exclude it
        else
            cut = cut + clen - 1 -- character fits, include the full character
        end
    end
    return s:sub(1, cut)
end
return M