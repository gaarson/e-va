local patcher_core = require("patcher_core")
local diff = require("patcher.diff")
local matcher = require("patcher.matcher")
local M = {}
function M.apply_patch(original_content, llm_response, filename)
    -- [MSV12:diff-path] Optional trailing parameter. When a caller knows the real
    -- path it forwards it so the diff headers read '--- <path>' instead of the
    -- anonymous '--- file'. Absent it, behaviour is exactly as before.
    if not original_content then return false, "No content provided" end
    local start_time = os.clock()
    local TIMEOUT_SECONDS = 5
    -- [MSV12:crlf] Measure the DOMINANT line ending BEFORE normalizing. Previously every patch
    -- rewrote a Windows-authored file wholesale: normalization flattened all CRLF to bare LF and
    -- nothing restored them, so a single-line edit produced a massive spurious VCS diff. A file
    -- counts as CRLF only when CRLF pairs are the majority of its newlines, so a file with zero
    -- CRLF pairs gets preserve_crlf = false and LF-only files are completely unaffected.
    local crlf_pairs = select(2, original_content:gsub("\r\n", ""))
    local lf_total = select(2, original_content:gsub("\n", ""))
    local preserve_crlf = (crlf_pairs > 0) and (crlf_pairs * 2 >= lf_total)
    -- Normalization stays as-is: all matching, block parsing and diffing remain LF-based.
    local content = original_content:gsub("\r\n", "\n"):gsub("\r", "\n")
    -- [MSV11:trailing-nl] diff.to_lines drops the final empty element, so the trailing
    -- newline must be captured here and re-appended on success, otherwise every patch
    -- silently deletes the file's last newline.
    local had_trailing_nl = content:sub(-1) == "\n"
    local response = llm_response and llm_response:gsub("\r\n", "\n"):gsub("\r", "\n") or ""
    local changes_count = 0
    local errors = {}
    local original_lines = diff.to_lines(content)
    local file_lines = diff.to_lines(content)
    local response_lines = diff.to_lines(response)
    local state = matcher.STATE_OUTSIDE
    local search_lines = {}
    local replace_lines = {}
    local blocks = {}
    for i = 1, #response_lines do
        local line = response_lines[i]
        local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
        if state == matcher.STATE_OUTSIDE then
            if trimmed == "<<<<<<< SEARCH" then
                state = matcher.STATE_IN_SEARCH
                search_lines = {}
                replace_lines = {}
            end
        elseif state == matcher.STATE_IN_SEARCH then
            if trimmed == "=======" then
                state = matcher.STATE_IN_REPLACE
            else
                table.insert(search_lines, line)
            end
        elseif state == matcher.STATE_IN_REPLACE then
            if trimmed == ">>>>>>> REPLACE" then
                table.insert(blocks, { search_lines = search_lines, replace_lines = replace_lines })
                state = matcher.STATE_OUTSIDE
            else
                table.insert(replace_lines, line)
            end
        end
    end
    if state == matcher.STATE_IN_REPLACE and #search_lines > 0 then
        table.insert(blocks, { search_lines = search_lines, replace_lines = replace_lines })
    end
    for _, block in ipairs(blocks) do
        local s_lines = matcher.strip_all_empty(block.search_lines)
        -- [MS-BLANK-REPLACE] r_lines is the STRIPPED form: correct for locating
        -- the span and for the identity check below, WRONG as the payload.
        -- r_raw is the byte-faithful block, blank lines included, and is what
        -- every splice path inserts.
        --
        -- KNOWN LIMITATION (pre-existing, deliberately not widened here): the
        -- identity check compares the STRIPPED forms, so a REPLACE that differs
        -- from SEARCH only by added blank lines is still reported as "EXACTLY
        -- identical". Tightening it to raw comparison would let whitespace-only
        -- edits through, which collides with the existing identical-block
        -- rejection guards; that trade-off is out of scope for this fix.
        local r_lines = matcher.strip_all_empty(block.replace_lines)
        local r_raw = matcher.clone_lines(block.replace_lines)
        local has_content = false
        for _, l in ipairs(s_lines) do
            if l and l:match("%S") then has_content = true; break end
        end
        if not has_content then
            table.insert(errors, "FAILED BLOCK: SEARCH block is empty or whitespace-only.")
        else
            local s_str = table.concat(s_lines, "\n")
            local r_str = table.concat(r_lines, "\n")
            if s_str == r_str then
                table.insert(errors, "FAILED BLOCK: SEARCH and REPLACE blocks are EXACTLY identical. No changes needed.")
            else
                -- Try C extension first, fall back to pure Lua
                local s_line, e_line, err_msg
                if type(patcher_core.find_unique_fuzzy_block) == "function" then
                    s_line, e_line, err_msg = patcher_core.find_unique_fuzzy_block(file_lines, s_lines)
                end
                if s_line and e_line then
                    local new_file_lines = {}
                    for k = 1, s_line - 1 do
                        new_file_lines[#new_file_lines + 1] = file_lines[k]
                    end
                    for k = 1, #r_raw do
                        new_file_lines[#new_file_lines + 1] = r_raw[k]
                    end
                    for k = e_line + 1, #file_lines do
                        new_file_lines[#new_file_lines + 1] = file_lines[k]
                    end
                    file_lines = new_file_lines
                    changes_count = changes_count + 1
                elseif err_msg and err_msg:match("^AMBIGUOUS") then
                    local snippet = s_str:sub(1, 100):gsub("\n", " ")
                    if #snippet > 50 then snippet = snippet:sub(1, 50) .. "..." end
                    table.insert(errors, string.format("FAILED BLOCK: '%s' -> AMBIGUOUS MATCH: Found multiple occurrences. Add more context lines to make the match unique.", snippet))
                else
                    local matches = matcher.find_all_matches_skip_empty(file_lines, s_lines)
                    if #matches > 1 then
                        local snippet = s_str:sub(1, 100):gsub("\n", " ")
                        if #snippet > 50 then snippet = snippet:sub(1, 50) .. "..." end
                        table.insert(errors, string.format("FAILED BLOCK: '%s' -> AMBIGUOUS MATCH: Found multiple occurrences. Add more context lines to make the match unique.", snippet))
                    elseif #matches == 1 then
                        for m = #matches, 1, -1 do
                            local mi = matches[m]
                            local fidx = mi
                            local sidx = 1
                            local span_end = mi
                            while sidx <= #s_lines and fidx <= #file_lines do
                                if file_lines[fidx]:match("^%s*$") then
                                    span_end = fidx
                                    fidx = fidx + 1
                                elseif diff.fuzzy_line_eq(file_lines[fidx], s_lines[sidx]) then
                                    sidx = sidx + 1
                                    span_end = fidx
                                    fidx = fidx + 1
                                else
                                    break
                                end
                            end
                            if sidx > #s_lines then
                                local cnt = span_end - mi + 1
                                for _ = 1, cnt do table.remove(file_lines, mi) end
                                for ri = #r_raw, 1, -1 do table.insert(file_lines, mi, r_raw[ri]) end
                                changes_count = changes_count + 1
                            end
                        end
                    else
                        local norm_s_lines = {}
                        for _, sl in ipairs(s_lines) do
                            if sl then
                                table.insert(norm_s_lines, (sl:gsub("^%s+", ""):gsub("%s+$", "")))
                            end
                        end
                        local norm_matches = matcher.find_all_matches_skip_empty(file_lines, norm_s_lines)
                        if #norm_matches > 1 then
                            local snippet = s_str:sub(1, 100):gsub("\n", " ")
                            if #snippet > 50 then snippet = snippet:sub(1, 50) .. "..." end
                            table.insert(errors, string.format("FAILED BLOCK: '%s' -> AMBIGUOUS MATCH: Found multiple occurrences. Add more context lines to make the match unique.", snippet))
                        elseif #norm_matches == 1 then
                            for m = #norm_matches, 1, -1 do
                                local mi = norm_matches[m]
                                local fidx = mi
                                local sidx = 1
                                local span_end = mi
                                while sidx <= #norm_s_lines and fidx <= #file_lines do
                                    if file_lines[fidx]:match("^%s*$") then
                                        span_end = fidx
                                        fidx = fidx + 1
                                    else
                                        local file_norm = file_lines[fidx]:gsub("^%s+", ""):gsub("%s+$", "")
                                        if file_norm == norm_s_lines[sidx] then
                                            sidx = sidx + 1
                                            span_end = fidx
                                            fidx = fidx + 1
                                        end
                                    end
                                end
                                if sidx > #norm_s_lines then
                                    local cnt = span_end - mi + 1
                                    for _ = 1, cnt do table.remove(file_lines, mi) end
                                    for ri = #r_raw, 1, -1 do table.insert(file_lines, mi, r_raw[ri]) end
                                    changes_count = changes_count + 1
                                end
                            end
                        else
                            local snippet = s_str:sub(1, 100):gsub("\n", " ")
                            if #snippet > 50 then snippet = snippet:sub(1, 50) .. "..." end
            local reason = err_msg or "Block not found in file"
                            table.insert(errors, string.format("FAILED BLOCK: '%s' -> %s", snippet, reason))
                        end
                    end
                end
            end
        end
    end
    -- [MSV11:atomic-patch] Errors are checked FIRST. Previously any single successful
    -- block returned ok=true and the whole errors array was discarded, so callers wrote a
    -- HALF-PATCHED file to disk labelled [SUCCESS]. Callers only write when ok is true,
    -- so aborting here makes the write atomic.
    if #errors > 0 then
        return false, "Patch Failed:\n" .. table.concat(errors, "\n")
            .. string.format("\nATOMIC ABORT: %d of %d block(s) would have applied, but %d block(s) failed. NOTHING was written to disk.",
                changes_count, #blocks, #errors)
    end
    if changes_count > 0 then
        -- [MS-DIFF-LABELS] Distinct old/new labels using the universal git
        -- convention ('a/<path>' -> 'b/<path>'). Previously both headers carried
        -- the same path, so the reviewer saw '--- path' over '+++ path' and had
        -- to infer the direction from the +/- glyphs alone.
        --
        -- Caller-side fix, deliberately: patcher/diff.lua is the single source of
        -- truth for diff generation and is heavily property-tested, so the engine
        -- gained only an OPTIONAL extra parameter (3-arg callers are unchanged).
        local label = filename or "file"
        local diff_str = diff.generate_unified_diff(original_lines, file_lines,
            "a/" .. label, "b/" .. label)
        -- [MSV12:crlf] Restore the original dominant ending on the way out. Safe because
        -- 'content' was fully normalized above, so no stray \r exists in file_lines and this
        -- gsub cannot double up into \r\r\n. The diff is computed from normalized lines on both
        -- sides, so it stays internally consistent and needs no adjustment.
        local out = table.concat(file_lines, "\n") .. (had_trailing_nl and "\n" or "")
        if preserve_crlf then
            out = out:gsub("\n", "\r\n")
        end
        return true, out, changes_count, diff_str
    else
        return false, "No valid SEARCH/REPLACE blocks found. Ensure format:\n<<<<<<< SEARCH\n...\n=======\n...\n>>>>>>> REPLACE"
    end
end

return M