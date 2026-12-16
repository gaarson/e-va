local M = {}
function M.fuzzy_line_eq(a, b)
    if not a or not b then return false end
    return a:gsub("^%s+", ""):gsub("%s+$", "") == b:gsub("^%s+", ""):gsub("%s+$", "")
end
-- [MSV12:lcs-diff] Alignment constants. CTX is the number of context lines emitted on each
-- side of a change; two change groups are merged into one hunk whenever the run of unchanged
-- lines between them is shorter than 2*CTX, because their context windows would otherwise
-- overlap and print the same line twice.
local CTX = 3
-- Hard cell budget for the LCS dynamic-programming table. Beyond this the middle region is
-- degraded to a single delete-run plus a single insert-run: still a faithful diff, just less
-- pretty, and worst-case memory/time stay bounded.
local MAX_DP_CELLS = 4000000
-- [MSV12:lcs-diff] Classic longest-common-subsequence DP over flat numeric arrays indexed as
-- i*(n+1)+j, then backtracked into an ordered op list of 'eq' / 'del' / 'ins' entries. Every
-- entry is anchored: an 'eq' is only ever produced for a verified byte-identical pairing, so
-- no pointer can advance without proof. This replaces the old greedy scan that accepted
-- COINCIDENTAL fuzzy matches inside a 3-line lookahead window and turned untouched boilerplate
-- ('}', '', '/**', 'end') into phantom churn.
local function lcs_ops(old_mid, new_mid)
    local m = #old_mid
    local n = #new_mid
    local width = n + 1
    local dp = {}
    -- Seed the zero row and zero column so EVERY cell read below is a number. Without this the
    -- first unequal comparison dereferences dp[1] / dp[base] as nil and Lua raises
    -- "attempt to compare nil with number".
    for j = 0, n do
        dp[j] = 0
    end
    for i = 0, m do
        dp[i * width] = 0
    end
    for i = 1, m do
        local base = i * width
        local prev = base - width
        local oi = old_mid[i]
        for j = 1, n do
            if oi == new_mid[j] then
                dp[base + j] = dp[prev + j - 1] + 1
            else
                local up = dp[prev + j]
                local left = dp[base + j - 1]
                dp[base + j] = (up >= left) and up or left
            end
        end
    end
    local rev = {}
    local i, j = m, n
    while i > 0 and j > 0 do
        if old_mid[i] == new_mid[j] then
            rev[#rev + 1] = { op = "eq", o = i, nw = j }
            i = i - 1
            j = j - 1
        elseif dp[(i - 1) * width + j] >= dp[i * width + (j - 1)] then
            rev[#rev + 1] = { op = "del", o = i }
            i = i - 1
        else
            rev[#rev + 1] = { op = "ins", nw = j }
            j = j - 1
        end
    end
    while i > 0 do
        rev[#rev + 1] = { op = "del", o = i }
        i = i - 1
    end
    while j > 0 do
        rev[#rev + 1] = { op = "ins", nw = j }
        j = j - 1
    end
    local ops = {}
    for k = #rev, 1, -1 do
        ops[#ops + 1] = rev[k]
    end
    return ops
end
-- [MSV12:lcs-reduce] Exact fast path that avoids the DP table entirely.
-- An element whose value does not occur anywhere in the opposite sequence can never
-- participate in a common subsequence, so deleting such elements from BOTH sides
-- preserves the LCS exactly. If, after that reduction, the two remaining sequences are
-- byte-identical, the edit script is fully determined: the surviving lines pair up in
-- order as 'eq', and everything dropped is a 'del' / 'ins'. No dynamic programming, no
-- approximation -- just a provably optimal script computed in linear time.
-- Returns nil when the reduction does not settle the region, so the caller falls back
-- to the general DP.
local function reduce_identity_ops(old_mid, new_mid)
    local m, n = #old_mid, #new_mid
    -- Membership sets are keyed by the OPPOSITE sequence: 'occurs_in_new' answers "does this
    -- old line appear anywhere in the new file?". Building a set from the same sequence it is
    -- queried against would make every lookup trivially true and silently disable the reduction.
    local occurs_in_new, occurs_in_old = {}, {}
    for j = 1, n do occurs_in_new[new_mid[j]] = true end
    for i = 1, m do occurs_in_old[old_mid[i]] = true end
    local ko, kn = {}, {}
    for i = 1, m do
        if occurs_in_new[old_mid[i]] then ko[#ko + 1] = i end
    end
    for j = 1, n do
        if occurs_in_old[new_mid[j]] then kn[#kn + 1] = j end
    end
    if #ko ~= #kn then return nil end
    for t = 1, #ko do
        if old_mid[ko[t]] ~= new_mid[kn[t]] then return nil end
    end
    local ops = {}
    local prev_o, prev_n = 0, 0
    for t = 1, #ko do
        local o, nw = ko[t], kn[t]
        for x = prev_o + 1, o - 1 do
            ops[#ops + 1] = { op = "del", o = x }
        end
        for y = prev_n + 1, nw - 1 do
            ops[#ops + 1] = { op = "ins", nw = y }
        end
        ops[#ops + 1] = { op = "eq", o = o, nw = nw }
        prev_o, prev_n = o, nw
    end
    for x = prev_o + 1, m do
        ops[#ops + 1] = { op = "del", o = x }
    end
    for y = prev_n + 1, n do
        ops[#ops + 1] = { op = "ins", nw = y }
    end
    return ops
end
-- [MS-DIFF-LABELS] `new_filename` is OPTIONAL and defaults to `filename`, so
-- every existing 3-argument caller produces byte-identical output.
--
-- WHY IT EXISTS: the engine stamped BOTH header lines with one label, so a
-- reviewer reading '--- path' / '+++ path' could not tell which side was before
-- and which was after. Callers that know both sides can now say so directly,
-- instead of each reimplementing positional header surgery on the rendered
-- string (which is fragile: a deleted line beginning '-- ' renders as '--- ...'
-- and is indistinguishable from a header).
function M.generate_unified_diff(old_lines, new_lines, filename, new_filename)
    filename = filename or "file"
    new_filename = new_filename or filename
    local old_len = #old_lines
    local new_len = #new_lines
    -- [MSV11:strict-diff] Byte-truthfulness gate. Fuzzy comparison is deliberately NOT used to
    -- decide whether the files are identical: an indentation-only change ('  return 1' ->
    -- '    return 1') would be collapsed and the reviewer would become structurally blind.
    -- strict_same is a pure byte comparison.
    local strict_same = (old_len == new_len)
    if strict_same then
        for idx = 1, old_len do
            if old_lines[idx] ~= new_lines[idx] then
                strict_same = false
                break
            end
        end
    end
    if strict_same then return "" end
    -- [MSV12:lcs-diff] Common prefix / suffix trim using EXACT equality (never fuzzy). Exact
    -- trimming is conservative on purpose: it guarantees a whitespace-only change survives as a
    -- real -/+ pair instead of being aligned away.
    local max_trim = math.min(old_len, new_len)
    local p = 0
    while p < max_trim and old_lines[p + 1] == new_lines[p + 1] do
        p = p + 1
    end
    local s = 0
    while s < (max_trim - p) and old_lines[old_len - s] == new_lines[new_len - s] do
        s = s + 1
    end
    local old_mid_from = p + 1
    local old_mid_to = old_len - s
    local new_mid_from = p + 1
    local new_mid_to = new_len - s
    local m = old_mid_to - old_mid_from + 1
    local n = new_mid_to - new_mid_from + 1
    if m < 0 then m = 0 end
    if n < 0 then n = 0 end
    -- Ordered op list over the WHOLE file: trimmed prefix as implicit 'eq', the middles via LCS
    -- (or a degraded whole-block replace when the cell budget is blown), trimmed suffix as
    -- implicit 'eq'.
    local ops = {}
    for k = 1, p do
        ops[#ops + 1] = { op = "eq", o = k, nw = k }
    end
    -- [MSV12:budget-order] The exact linear-time reduction MUST be attempted before the DP cell
    -- budget is consulted. reduce_identity_ops is provably exact and costs O(m+n); gating it
    -- behind 'm * n <= MAX_DP_CELLS' threw large files straight into the crude delete-all /
    -- insert-all path even when the reduction would have settled the region perfectly, reporting
    -- untouched boilerplate as both '-' and '+'. Building old_mid/new_mid is O(m+n) memory, not
    -- O(m*n), so hoisting them out of the conditional is safe. Order of preference: exact
    -- reduction -> DP table (only if the budget allows) -> degraded whole-block replace.
    local old_mid = {}
    for k = old_mid_from, old_mid_to do
        old_mid[#old_mid + 1] = old_lines[k]
    end
    local new_mid = {}
    for k = new_mid_from, new_mid_to do
        new_mid[#new_mid + 1] = new_lines[k]
    end
    local sub = reduce_identity_ops(old_mid, new_mid)
    if not sub and m * n <= MAX_DP_CELLS then
        sub = lcs_ops(old_mid, new_mid)
    end
    if sub then
        for _, e in ipairs(sub) do
            if e.op == "eq" then
                ops[#ops + 1] = { op = "eq", o = old_mid_from + e.o - 1, nw = new_mid_from + e.nw - 1 }
            elseif e.op == "del" then
                ops[#ops + 1] = { op = "del", o = old_mid_from + e.o - 1 }
            else
                ops[#ops + 1] = { op = "ins", nw = new_mid_from + e.nw - 1 }
            end
        end
    else
        for k = old_mid_from, old_mid_to do
            ops[#ops + 1] = { op = "del", o = k }
        end
        for k = new_mid_from, new_mid_to do
            ops[#ops + 1] = { op = "ins", nw = k }
        end
    end
    for k = old_len - s + 1, old_len do
        ops[#ops + 1] = { op = "eq", o = k, nw = k - old_len + new_len }
    end
    -- Resolve absolute coordinates and classify each op.
    local total = #ops
    local kinds = {}
    local oc, nc = 1, 1
    for k = 1, total do
        local e = ops[k]
        local kind, o_idx, n_idx
        if e.op == "eq" then
            kind = 0
            o_idx = e.o
            n_idx = e.nw
        elseif e.op == "del" then
            kind = 1
            o_idx = e.o
        else
            kind = 2
            n_idx = e.nw
        end
        kinds[k] = { kind = kind, o = o_idx, n = n_idx, pre_o = oc, pre_n = nc }
        if kind ~= 2 then oc = oc + 1 end
        if kind ~= 1 then nc = nc + 1 end
    end
    -- Maximal runs of non-'eq' ops.
    local groups = {}
    local idx = 1
    while idx <= total do
        if kinds[idx].kind ~= 0 then
            local g = { first = idx, last = idx }
            while idx <= total and kinds[idx].kind ~= 0 do
                idx = idx + 1
            end
            g.last = idx - 1
            groups[#groups + 1] = g
        else
            idx = idx + 1
        end
    end
    -- [MSV12:hunk-split] One hunk per change group, with CLAMPED context. Merging nearby groups
    -- into a single hunk hides the boundary between them; splitting them unconditionally would
    -- print the same unchanged line twice whenever two changes sit close together. The resolution
    -- is to keep every group separate and shrink each context window so that no two hunks ever
    -- claim the same line: a hunk's leading context starts strictly after the previous hunk's last
    -- emitted line, and its trailing context stops before the next group's first line. Hunks are
    -- therefore disjoint, which is exactly what lets a faithful replay of the diff reproduce the
    -- new file byte for byte.
    local spans = {}
    for _, g in ipairs(groups) do
        local old_start, old_end = nil, nil
        local new_start, new_end = nil, nil
        local del_count, ins_count, eq_count = 0, 0, 0
        for k = g.first, g.last do
            local kk = kinds[k]
            if kk.kind == 0 then
                eq_count = eq_count + 1
                if not old_start or kk.o < old_start then old_start = kk.o end
                if not old_end or kk.o > old_end then old_end = kk.o end
                if not new_start or kk.n < new_start then new_start = kk.n end
                if not new_end or kk.n > new_end then new_end = kk.n end
            elseif kk.kind == 1 then
                del_count = del_count + 1
                if not old_start or kk.o < old_start then old_start = kk.o end
                if not old_end or kk.o > old_end then old_end = kk.o end
            else
                ins_count = ins_count + 1
                if not new_start or kk.n < new_start then new_start = kk.n end
                if not new_end or kk.n > new_end then new_end = kk.n end
            end
        end
        -- Pure-insertion groups consume no old line: fall back to the insertion point.
        local head = kinds[g.first]
        if not old_start then old_start = head.pre_o end
        if not old_end then old_end = old_start - 1 end
        if not new_start then new_start = head.pre_n end
        if not new_end then new_end = new_start - 1 end
        spans[#spans + 1] = {
            first = g.first, last = g.last,
            old_start = old_start, old_end = old_end,
            new_start = new_start, new_end = new_end,
            del_count = del_count, ins_count = ins_count, eq_count = eq_count,
        }
    end
    local diff_lines = {}
    table.insert(diff_lines, "--- " .. filename)
    table.insert(diff_lines, "+++ " .. new_filename)
    local prev_trail = 0
    for si = 1, #spans do
        local sp = spans[si]
        local next_old_start = spans[si + 1] and spans[si + 1].old_start or (old_len + 1)
        local lead = sp.old_start - CTX
        if lead < 1 then lead = 1 end
        local floor = prev_trail + 1
        if lead < floor then lead = floor end
        if lead > sp.old_start then lead = sp.old_start end
        local trail = sp.old_end + CTX
        if trail > old_len then trail = old_len end
        if trail > next_old_start - 1 then trail = next_old_start - 1 end
        if trail < sp.old_end then trail = sp.old_end end
        local ctx_before = sp.old_start - lead
        local ctx_after = trail - sp.old_end
        if ctx_after < 0 then ctx_after = 0 end
        -- Both counts MUST include the trailing context, otherwise the header understates the
        -- hunk by ctx_after lines on each side.
        local old_count = ctx_before + sp.del_count + sp.eq_count + ctx_after
        local new_count = ctx_before + sp.ins_count + sp.eq_count + ctx_after
        table.insert(diff_lines, string.format("@@ -%d,%d +%d,%d @@", lead, old_count, sp.new_start - ctx_before, new_count))
        for k = lead, sp.old_start - 1 do
            table.insert(diff_lines, " " .. old_lines[k])
        end
        -- Conventional ordering: every deletion first, then every insertion. A group is by
        -- construction a maximal run of non-'eq' ops, so this changes only the PRINT ORDER of
        -- the change itself -- never which lines are classified as deleted or inserted. The
        -- backtrack walks the DP table backwards and pushes 'del' before 'ins', which reversal
        -- flips, so without this pass a substitution rendered as "+new" above "-old".
        for k = sp.first, sp.last do
            local kk = kinds[k]
            if kk.kind == 1 then
                table.insert(diff_lines, "-" .. old_lines[kk.o])
            end
        end
        for k = sp.first, sp.last do
            local kk = kinds[k]
            if kk.kind == 2 then
                table.insert(diff_lines, "+" .. new_lines[kk.n])
            end
        end
        for k = sp.old_end + 1, trail do
            table.insert(diff_lines, " " .. old_lines[k])
        end
        prev_trail = trail
    end
    -- [MSV11:strict-diff] Safety net: if assembly produced nothing beyond the two header lines
    -- while the bytes demonstrably differ, emit a single whole-file hunk. The diff MUST be
    -- non-empty whenever the bytes differ -- reviewer blindness on whitespace-only edits is a
    -- previously-fixed regression and must not come back.
    if #diff_lines <= 2 then
        if strict_same then return "" end
        table.insert(diff_lines, string.format("@@ -1,%d +1,%d @@", old_len, new_len))
        for k = 1, old_len do
            table.insert(diff_lines, "-" .. old_lines[k])
        end
        for k = 1, new_len do
            table.insert(diff_lines, "+" .. new_lines[k])
        end
    end
    return table.concat(diff_lines, "\n")
end
function M.to_lines(str)
    local t = {}
    local clean = str:gsub("\r\n", "\n"):gsub("\r", "\n")
    for line in clean:gmatch("([^\n]*)\n?") do
        table.insert(t, line)
    end
    if #t > 0 and t[#t] == "" then
        table.remove(t)
    end
    return t
end
return M