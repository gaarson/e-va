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
-- [DIFF-AWARE-TRUNCATE] Head-truncating a result that contains a unified diff cuts the hunk
-- mid-line, and from the cut the reader cannot tell "the diff is simply large" from "the patch
-- only partly applied". This helper keeps every unified-diff section byte-intact and spends the
-- budget on the surrounding prose instead.
--
-- Semantics:
--   * content within the cap            -> returned unchanged
--   * content with no diff section      -> plain utf8-safe head truncation (unchanged behaviour)
--   * content with a diff section       -> the diff is preserved in full; the non-diff text is
--                                          shortened so the total stays as close to the cap as
--                                          possible. If the diff alone exceeds the cap it is still
--                                          emitted in full, with an explicit notice, because a
--                                          partial diff is worse than a long one.
--
-- A "diff section" starts at a line equal to '--- UNIFIED DIFF ---' and runs to the end of the
-- content (the diff is always the trailing section of a tool result).
local DIFF_HEADER = "--- UNIFIED DIFF ---"
function M.split_off_diff(s)
    if type(s) ~= "string" then return s, nil end
    local start = s:find("\n" .. DIFF_HEADER .. "\n", 1, true)
    if not start then
        if s:sub(1, #DIFF_HEADER) == DIFF_HEADER then
            return "", s:sub(#DIFF_HEADER + 1)
        end
        return s, nil
    end
    -- start points at the '\n' preceding the header; the diff begins right after it
    local diff_start = start + 1
    return s:sub(1, start - 1), s:sub(diff_start)
end
local ABSOLUTE_DIFF_CEILING = 24000
-- Absolute ceiling for a single diff section. Without it a huge diff would be injected into
-- the context in full, overflowing the very window that has to read it. Above this size the
-- diff is cut at a HUNK boundary (never mid-hunk, never mid-line) and the cut is announced.
local function cap_diff(diff, ceiling)
    if #diff <= ceiling then return diff, false end
    local cut = 0
    local pos = 1
    while true do
        local nl = diff:find("\n", pos, true)
        local line_end = (nl or (#diff + 1)) - 1
        if line_end > ceiling then break end
        if diff:sub(pos, pos + 1) == "@@" then cut = (nl or (#diff + 1)) + 1 end
        if not nl then break end
        pos = nl + 1
    end
    if cut == 0 then
        local nl = diff:sub(1, ceiling):match("^(.*\n)")
        cut = nl and (#nl + 1) or ceiling
    end
    local kept = diff:sub(1, cut - 1)
    return kept .. string.format(
        "\n...[DIFF CUT BY POLICY: %d of %d chars shown. The diff exceeded the %d char absolute "
        .. "ceiling, so it was cut at a hunk boundary and the remaining hunks are NOT shown. "
        .. "Read the file directly to verify the final state.]",
        #kept, #diff, ceiling), true
end
function M.preserve_diff_truncate(s, max_len)
    if type(s) ~= "string" or #s <= max_len then return s end
    local head, diff = M.split_off_diff(s)
    if not diff then
        return M.utf8_safe_truncate(s, max_len) .. "\n...[truncated]"
    end
    -- Diff wins the budget. Trim the prose, never the diff.
    local notice = "\n...[surrounding text truncated to protect the diff below]"
    local head_budget = max_len - #diff - #notice
    if head_budget < 0 then head_budget = 0 end
    local out
    if #head > head_budget then
        out = M.utf8_safe_truncate(head, head_budget) .. notice
    else
        out = head
    end
    local capped, was_cut = cap_diff(diff, ABSOLUTE_DIFF_CEILING)
    if not was_cut and #out + #capped > max_len then
        out = out .. string.format(
            "\n...[NOTE: the diff below is LONGER than the %d char budget and is shown IN FULL on purpose. "
            .. "A complete diff is more trustworthy than a cut one.]", max_len)
    end
    -- Guarantee exactly one newline between the prose and the diff header. split_off_diff
    -- strips the newline that preceded the header, and both notices above end with a bracket,
    -- so without this the header would be glued straight onto the notice text.
    if out ~= "" and out:sub(-1) ~= "\n" then out = out .. "\n" end
    return out .. capped
end
return M