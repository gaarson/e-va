local patcher = require("patcher")
local diff = require("patcher.diff")

-- ============================================================================
-- Regression guards for the multi-stage patch pipeline defects:
--   1. Silent partial application (half-patched file written and labelled SUCCESS)
--   2. Trailing newline destroyed by every successful patch
--   3. Empty unified diff for whitespace-only changes (reviewer blindness)
-- ============================================================================

describe("patcher atomicity and fidelity", function()

    describe("ATOMIC ABORT", function()
        it("must reject the whole patch when one block fails to match", function()
            local original = "aaa\nbbb\nccc\nddd"
            local patch = table.concat({
                "<<<<<<< SEARCH",
                "bbb",
                "=======",
                "BBB",
                ">>>>>>> REPLACE",
                "<<<<<<< SEARCH",
                "zzz",
                "=======",
                "yyy",
                ">>>>>>> REPLACE",
            }, "\n")

            local ok, result = patcher.apply_patch(original, patch)

            assert.is_false(ok)
            assert.are_equal("string", type(result))
            assert.is_truthy(result:find("zzz", 1, true))
            assert.is_truthy(result:find("FAILED BLOCK", 1, true))
            assert.is_truthy(result:find("ATOMIC ABORT", 1, true))
            assert.is_nil(result:find("BBB", 1, true))
        end)

        it("must not return patched content on failure", function()
            local original = "aaa\nbbb\nccc\nddd"
            local patch = table.concat({
                "<<<<<<< SEARCH",
                "bbb",
                "=======",
                "BBB",
                ">>>>>>> REPLACE",
                "<<<<<<< SEARCH",
                "zzz",
                "=======",
                "yyy",
                ">>>>>>> REPLACE",
            }, "\n")

            local ok, result = patcher.apply_patch(original, patch)

            assert.is_false(ok)
            assert.is_not_true(result == "aaa\nBBB\nccc\nddd")
        end)
    end)

    describe("ALL BLOCKS SUCCEED", function()
        it("still returns true with the fully patched content", function()
            local original = "aaa\nbbb\nccc\nddd"
            local patch = table.concat({
                "<<<<<<< SEARCH",
                "aaa",
                "=======",
                "AAA",
                ">>>>>>> REPLACE",
                "<<<<<<< SEARCH",
                "ccc",
                "=======",
                "CCC",
                ">>>>>>> REPLACE",
            }, "\n")

            local ok, result, changes = patcher.apply_patch(original, patch)

            assert.is_true(ok)
            assert.are_equal("AAA\nbbb\nCCC\nddd", result)
            assert.are_equal(2, changes)
        end)
    end)

    describe("TRAILING NEWLINE", function()
        it("is preserved when the original file ended with a newline", function()
            local original = "local M = {}\nlocal x = 1\nreturn M\n"
            local patch = table.concat({
                "<<<<<<< SEARCH",
                "local x = 1",
                "=======",
                "local x = 2",
                ">>>>>>> REPLACE",
            }, "\n")

            local ok, result = patcher.apply_patch(original, patch)

            assert.is_true(ok)
            assert.are_equal("local M = {}\nlocal x = 2\nreturn M\n", result)
            assert.is_true(result:sub(-1) == "\n")
        end)

        it("stays absent when the original file had no trailing newline", function()
            local original = "a\nb"
            local patch = table.concat({
                "<<<<<<< SEARCH",
                "a",
                "=======",
                "A",
                ">>>>>>> REPLACE",
            }, "\n")

            local ok, result = patcher.apply_patch(original, patch)

            assert.is_true(ok)
            assert.are_equal("A\nb", result)
            assert.is_false(result:sub(-1) == "\n")
        end)
    end)

    describe("EMPTY FILE SAFETY", function()
        it("must not crash on an empty original file", function()
            local patch = table.concat({
                "<<<<<<< SEARCH",
                "anything",
                "=======",
                "something",
                ">>>>>>> REPLACE",
            }, "\n")

            local ok, result = patcher.apply_patch("", patch)

            assert.is_false(ok)
            assert.are_equal("string", type(result))
        end)

        it("must not crash when the patch body is empty", function()
            local ok, result = patcher.apply_patch("a\nb\n", "")

            assert.is_false(ok)
            assert.are_equal("string", type(result))
        end)
    end)

    describe("DIFF FIDELITY", function()
        it("produces a non-empty diff for a whitespace-only change", function()
            local original = "function f()\n  return 1\nend\n"
            local patch = table.concat({
                "<<<<<<< SEARCH",
                "  return 1",
                "=======",
                "    return 1",
                ">>>>>>> REPLACE",
            }, "\n")

            local ok, _, _, diff_str = patcher.apply_patch(original, patch)

            assert.is_true(ok)
            assert.is_truthy(diff_str)
            assert.is_truthy(#diff_str > 0)
        end)

        it("returns an empty diff when the bytes are identical", function()
            assert.are_equal("", diff.generate_unified_diff({ "a", "b" }, { "a", "b" }))
        end)

        it("detects an indentation-only difference", function()
            local diff_str = diff.generate_unified_diff({ "  return 1" }, { "    return 1" })

            assert.is_truthy(diff_str)
            assert.is_truthy(#diff_str > 0)
        end)

        it("keeps fuzzy whitespace tolerance for line alignment", function()
            local original = "local M = {}\nlocal x = 1\nreturn M\n"
            local patch = table.concat({
                "<<<<<<< SEARCH",
                "local x = 1",
                "=======",
                "    local x = 1",
                ">>>>>>> REPLACE",
            }, "\n")

            local ok = patcher.apply_patch(original, patch)

            assert.is_true(ok)
        end)
    end)
end)

-- ============================================================================
-- [MSV12:diff-fidelity] Regression guards for the diff RENDERER itself.
-- The previous aligner advanced its pointers on COINCIDENTAL fuzzy matches found
-- inside a 3-line lookahead window, so untouched boilerplate ('}', '', '/**',
-- 'end') was printed as both '-' and '+'. That made the reviewer structurally
-- unable to see what changed. These tests pin the properties that make the
-- renderer trustworthy: no phantom churn, exact reconstruction of the new file,
-- one hunk per distant edit, and no loss of whitespace-only visibility.
-- ============================================================================
describe("DIFF ALIGNMENT FIDELITY", function()

    -- Splits a diff into lines. generate_unified_diff ALWAYS emits the '--- '/'+++ ' pair
    -- first, so they are dropped unconditionally rather than sniffed: a deleted line whose
    -- content begins with '-- ' renders as '--- ...' and would be indistinguishable from a
    -- header if we guessed.
    local function body_lines(diff_str)
        local out = {}
        for line in (diff_str .. "\n"):gmatch("([^\n]*)\n") do
            out[#out + 1] = line
        end
        if #out >= 2 and out[1]:sub(1, 4) == "--- " and out[2]:sub(1, 4) == "+++ " then
            -- NB: table.remove(t) with no index drops the LAST element. These are the FIRST
            -- two, so the index must be explicit.
            table.remove(out, 1)
            table.remove(out, 1)
        end
        return out
    end

    -- Replays a unified diff against old_lines and rebuilds the new file.
    -- A unified diff is PARTIAL: it only prints hunks, so the unchanged runs BETWEEN hunks
    -- are absent from the body and must be copied from old_lines using each '@@ -a,b +c,d @@'
    -- header's old-side start. Replay rules:
    --   hunk header -> copy old_lines[ptr .. a-1], then ptr = a
    --   ' '         -> keep old_lines[ptr], ptr++
    --   '-'         -> drop old_lines[ptr], ptr++
    --   '+'         -> insert the remainder
    -- Anything left over after the last hunk is copied verbatim. Any other tag is a hard
    -- error: the renderer must never invent a category.
    local function rebuild(old_lines, diff_str)
        local out = {}
        local ptr = 1
        local function copy_gap(until_index)
            while ptr < until_index do
                out[#out + 1] = old_lines[ptr]
                ptr = ptr + 1
            end
        end
        for _, line in ipairs(body_lines(diff_str)) do
            if line ~= "" then
                local tag = line:sub(1, 1)
                local body = line:sub(2)
                if tag == "@" then
                    -- Header grammar is exactly '@@ -<old_start>,<old_count> +<new_start>,<new_count> @@'.
                    local old_start, old_count = line:match("^@@ %-(%d+),(%d+) %+")
                    assert.is_truthy(old_start, "hunk header must carry an old-side start: " .. line)
                    old_start = tonumber(old_start)
                    old_count = tonumber(old_count)
                    copy_gap(old_start)
                elseif tag == "-" then
                    ptr = ptr + 1
                elseif tag == "+" then
                    out[#out + 1] = body
                elseif tag == " " then
                    out[#out + 1] = old_lines[ptr]
                    ptr = ptr + 1
                else
                    error("unexpected diff line tag: " .. tostring(tag))
                end
            end
        end
        copy_gap(#old_lines + 1)
        return out
    end

    local function count_hunks(diff_str)
        local n = 0
        for _, line in ipairs(body_lines(diff_str)) do
            if line:sub(1, 3) == "@@ " then n = n + 1 end
        end
        return n
    end

    local function assert_reconstructs(old_lines, new_lines, label)
        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
        assert.are_equal("string", type(d))
        local rebuilt = rebuild(old_lines, d)
        assert.are_equal(#new_lines, #rebuilt, label .. ": rebuilt length")
        for i = 1, #new_lines do
            assert.are_equal(new_lines[i], rebuilt[i], label .. ": line " .. i)
        end
        return d
    end

    it("reports no phantom churn for a single changed line", function()
        local old_lines, new_lines = {}, {}
        for i = 1, 20 do
            old_lines[i] = string.format("unique_gamma_%02d", i)
            new_lines[i] = string.format("unique_gamma_%02d", i)
        end
        new_lines[10] = "unique_gamma_10_REWRITTEN"

        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")

        assert.is_truthy(d:find("-unique_gamma_10", 1, true))
        assert.is_truthy(d:find("+unique_gamma_10_REWRITTEN", 1, true))
        -- Lines 1-3 and 11-13 are legitimate context; everything else must be
        -- absent from the diff entirely, and certainly never tagged -/+.
        for _, probe in ipairs({ 1, 2, 3, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20 }) do
            local text = string.format("unique_gamma_%02d", probe)
            assert.is_nil(d:find("-" .. text, 1, true), text .. " must not be reported as deleted")
            assert.is_nil(d:find("+" .. text, 1, true), text .. " must not be reported as added")
        end
    end)

    it("reconstructs the new file exactly from the diff body", function()
        local old_lines, new_lines = {}, {}
        for i = 1, 30 do
            old_lines[i] = string.format("stable_line_%02d", i)
            new_lines[i] = string.format("stable_line_%02d", i)
        end
        new_lines[5] = "stable_line_05_EDITED"
        new_lines[22] = "stable_line_22_EDITED"
        assert_reconstructs(old_lines, new_lines, "two mid-file edits")
    end)

    it("reconstructs appends, deletions and empty-file edges exactly", function()
        local base = { "line 1", "line 2" }

        local appended = { "line 1", "line 2", "line 3", "line 4" }
        assert_reconstructs(base, appended, "append at end")

        local trimmed = { "line 1", "line 2" }
        assert_reconstructs({ "line 1", "line 2", "line 3", "line 4" }, trimmed, "remove trailing")

        assert_reconstructs({}, { "line 1", "line 2" }, "empty old file")
        assert_reconstructs({ "line 1", "line 2" }, {}, "empty new file")
    end)

    it("emits one hunk per distant edit", function()
        local old_lines, new_lines = {}, {}
        for i = 1, 40 do
            old_lines[i] = string.format("filler_%02d", i)
            new_lines[i] = string.format("filler_%02d", i)
        end
        new_lines[5] = "filler_05_FIRST"
        new_lines[30] = "filler_30_SECOND"

        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")

        assert.are_equal(2, count_hunks(d))
        assert.is_truthy(d:find("+filler_05_FIRST", 1, true))
        assert.is_truthy(d:find("+filler_30_SECOND", 1, true))
    end)

    it("keeps a whitespace-only change visible and reconstructable", function()
        local old_lines = { "  return 1" }
        local new_lines = { "    return 1" }

        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")

        assert.is_truthy(#d > 0)
        assert.is_truthy(d:find("-  return 1", 1, true))
        assert.is_truthy(d:find("+    return 1", 1, true))
        assert_reconstructs(old_lines, new_lines, "whitespace-only change")
    end)

    it("formats hunk headers without a trailing space", function()
        local d = diff.generate_unified_diff({ "a", "b", "c" }, { "a", "B", "c" }, "f.txt")
        assert.is_truthy(d:find("@@ ", 1, true))
        assert.is_nil(d:find("@@ \n", 1, true))
        assert.is_nil(d:find(" @@ ", 1, true))
    end)
end)
-- ============================================================================
-- [MSV12:budget-order] Regression guards for the DP CELL BUDGET GUARD.
-- The exact linear-time reduction (reduce_identity_ops) existed specifically to AVOID the
-- O(m*n) DP table, but the budget check short-circuited BEFORE it ever ran. Any file whose
-- middle region exceeded MAX_DP_CELLS (~2000x2000) was thrown straight into the crude
-- delete-all/insert-all path even when the reduction would have settled it perfectly, so an
-- untouched line such as 'line_2000 = value_2000' was reported as BOTH '-' and '+'. That is
-- the phantom-churn class the LCS rewrite eliminated, still alive behind the guard.
-- Measured before the fix: 4001 lines / 2 edits -> 8004 churn lines / 187685 bytes.
-- After: 6 churn lines / 291 bytes. The churn-count assertions below are the true guard.
-- ============================================================================
describe("LARGE FILE ALIGNMENT", function()
    -- Local alias: the file-level 'diff' local is shadowed by inner locals in some sibling
    -- describes, so bind it explicitly here to avoid capture confusion.
    local d_mod = require("patcher.diff")
    -- Builds a file of n unique lines, then applies the given edits.
    local function build(n, edits)
        local old_lines, new_lines = {}, {}
        for i = 1, n do
            old_lines[i] = string.format("line_%d = value_%d", i, i)
            new_lines[i] = old_lines[i]
        end
        for _, i in ipairs(edits) do
            new_lines[i] = new_lines[i] .. " --touched"
        end
        return old_lines, new_lines
    end
    -- Strips the unconditional '--- <name>' / '+++ <name>' header pair. generate_unified_diff
    -- ALWAYS emits it first, so it is dropped positionally rather than sniffed: a deleted line
    -- whose content begins with '-- ' renders as '--- ...' and would be indistinguishable from a
    -- header if we guessed. Without this, the header pair poisons every consumer below -- '--- x'
    -- reads as a deletion (silently dropping old line 1) and '+++ x' reads as an insertion.
    local function body_lines(diff_str)
        local out = {}
        for line in (diff_str .. "\n"):gmatch("([^\n]*)\n") do
            out[#out + 1] = line
        end
        if #out >= 2 and out[1]:sub(1, 4) == "--- " and out[2]:sub(1, 4) == "+++ " then
            -- NB: table.remove(t) with no index drops the LAST element; the index is explicit.
            table.remove(out, 1)
            table.remove(out, 1)
        end
        return out
    end
    -- Counts lines tagged '-' or '+' (churn) and hunk headers.
    local function churn_and_hunks(diff_str)
        local churn, hunks = 0, 0
        for _, line in ipairs(body_lines(diff_str)) do
            local tag = line:sub(1, 1)
            if tag == "-" or tag == "+" then churn = churn + 1 end
            if line:sub(1, 3) == "@@ " then hunks = hunks + 1 end
        end
        return churn, hunks
    end
    -- Replays a unified diff against old_lines and rebuilds the new file. Mirrors the replay
    -- rules used by the DIFF ALIGNMENT FIDELITY block: a hunk header copies the unchanged gap
    -- from old_lines up to its old-side start, ' ' keeps the current old line, '-' drops it,
    -- '+' inserts the remainder, and anything past the last hunk is copied verbatim.
    local function rebuild(old_lines, diff_str)
        local out = {}
        local ptr = 1
        local function copy_gap(until_index)
            while ptr < until_index do
                out[#out + 1] = old_lines[ptr]
                ptr = ptr + 1
            end
        end
        for _, line in ipairs(body_lines(diff_str)) do
            if line ~= "" then
                local tag = line:sub(1, 1)
                if tag == "@" then
                    local old_start = line:match("^@@ %-(%d+),(%d+) %+")
                    assert.is_truthy(old_start, "hunk header must carry an old-side start: " .. line)
                    copy_gap(tonumber(old_start))
                elseif tag == "-" then
                    ptr = ptr + 1
                elseif tag == "+" then
                    out[#out + 1] = line:sub(2)
                elseif tag == " " then
                    out[#out + 1] = old_lines[ptr]
                    ptr = ptr + 1
                else
                    error("unexpected diff line tag: " .. tostring(tag))
                end
            end
        end
        copy_gap(#old_lines + 1)
        return out
    end
    it("small edits in a large file produce a tiny diff with no phantom churn", function()
        local old_lines, new_lines = build(4001, { 1, 4001 })
        local d = d_mod.generate_unified_diff(old_lines, new_lines, "big.lua")
        assert.are_equal("string", type(d))
        assert.is_truthy(#d > 0)
        assert.is_truthy(d:find("+line_1 = value_1 --touched", 1, true))
        assert.is_truthy(d:find("+line_4001 = value_4001 --touched", 1, true))
        -- The critical assertion: an untouched middle line must appear NEITHER as '-' NOR '+'.
        -- Before the fix this whole file was 8004 churn lines.
        assert.is_nil(d:find("-line_2000 = value_2000", 1, true),
            "untouched middle line must not be reported as deleted")
        assert.is_nil(d:find("+line_2000 = value_2000", 1, true),
            "untouched middle line must not be reported as added")
        local churn, hunks = churn_and_hunks(d)
        assert.is_truthy(churn < 20,
            string.format("expected < 20 churn lines, got %d (budget guard bypassed the reduction?)", churn))
        assert.are_equal(2, hunks)
    end)
    it("produces no phantom churn at 20000-line scale", function()
        local old_lines, new_lines = build(20000, { 1, 20000 })
        local d = d_mod.generate_unified_diff(old_lines, new_lines, "big.lua")
        assert.is_nil(d:find("-line_10000 = value_10000", 1, true),
            "untouched middle line must not be reported as deleted")
        assert.is_nil(d:find("+line_10000 = value_10000", 1, true),
            "untouched middle line must not be reported as added")
        local churn = churn_and_hunks(d)
        assert.is_truthy(churn < 20,
            string.format("expected < 20 churn lines at 20000 lines, got %d", churn))
    end)
    it("terminates fast on irreducible boilerplate input", function()
        local boiler = { "", "}", "end", "})" }
        local old_lines, new_lines = {}, {}
        for i = 1, 50000 do
            old_lines[i] = boiler[(i % 4) + 1]
            new_lines[i] = old_lines[i]
        end
        new_lines[1] = "--touched"
        local start = os.clock()
        local d = d_mod.generate_unified_diff(old_lines, new_lines, "big.lua")
        local elapsed = os.clock() - start
        assert.are_equal("string", type(d))
        assert.is_truthy(#d > 0)
        -- Bound is 10s, not 2s, because this suite runs under luacov: its line hook inflates
        -- this case from 0.056s native to ~4.9s instrumented (~87x). The guard still catches the
        -- regression it exists for -- a quadratic worst case at 50000 lines would run for minutes
        -- natively and hours instrumented, nowhere near this ceiling.
        assert.is_truthy(elapsed < 10.0,
            string.format("boilerplate diff took %.2fs, should be under 10s", elapsed))
    end)
    it("degrades to a bounded whole-block replace when the region is irreducible", function()
        -- Genuinely exercises the crude fallback. Reversing the sequence keeps the membership
        -- sets identical (#ko == #kn) but breaks the ordering, so reduce_identity_ops returns
        -- nil; and 2100 * 2100 = 4.41M cells exceeds MAX_DP_CELLS, so the DP table is refused
        -- too. This is the only path left, and it must still terminate quickly.
        local old_lines, new_lines = {}, {}
        for i = 1, 2100 do
            old_lines[i] = string.format("uniq_%04d = %04d", i, i)
        end
        for i = 1, 2100 do
            new_lines[i] = old_lines[2101 - i]
        end
        local start = os.clock()
        local d = d_mod.generate_unified_diff(old_lines, new_lines, "big.lua")
        local elapsed = os.clock() - start
        assert.are_equal("string", type(d))
        assert.is_truthy(#d > 0)
        assert.is_truthy(elapsed < 2.0,
            string.format("irreducible 2100x2100 diff took %.2fs, should be under 2s", elapsed))
        -- Faithful even on the degraded path: every old line is accounted for as removed and
        -- every new line as added.
        local churn, _ = churn_and_hunks(d)
        assert.are_equal(#old_lines + #new_lines, churn)
    end)
    it("reconstructs a large file exactly from the diff body", function()
        local old_lines, new_lines = build(4001, { 1, 2000, 4001 })
        local d = d_mod.generate_unified_diff(old_lines, new_lines, "big.lua")
        local rebuilt = rebuild(old_lines, d)
        assert.are_equal(#new_lines, #rebuilt, "rebuilt length at scale")
        for i = 1, #new_lines do
            assert.are_equal(new_lines[i], rebuilt[i], "line " .. i .. " at scale")
        end
    end)
end)

-- ============================================================================
-- [MSV12:crlf] Regression guards for line-ending preservation.
-- Normalization flattened every CRLF to a bare LF and nothing restored them, so a
-- single-line edit to a Windows-authored file rewrote the WHOLE file's endings and
-- produced a massive spurious VCS diff. The fix measures the dominant ending before
-- normalizing and restores it on the way out. These tests pin both directions: CRLF
-- survives, and LF-only files stay byte-identical (the fix must not leak).
-- ============================================================================
describe("CRLF PRESERVATION", function()
    local function patch_of(search_text, replace_text)
        return table.concat({
            "<<<<<<< SEARCH",
            search_text,
            "=======",
            replace_text,
            ">>>>>>> REPLACE",
        }, "\n")
    end

    it("preserves CRLF endings through a single-line edit", function()
        local original = "local a = 1\r\nlocal b = 2\r\nlocal c = 3\r\n"

        local ok, result = patcher.apply_patch(original, patch_of("local b = 2", "local b = 22"))

        assert.is_true(ok)
        assert.are_equal("local a = 1\r\nlocal b = 22\r\nlocal c = 3\r\n", result)
        -- No bare LF may survive: strip every CRLF pair, then no newline may remain.
        assert.is_nil((result:gsub("\r\n", "")):find("\n", 1, true),
            "output must contain no bare LF outside a CRLF pair")
    end)

    it("leaves LF-only files byte-identical (fix must not leak)", function()
        local original = "local a = 1\nlocal b = 2\nlocal c = 3\n"

        local ok, result = patcher.apply_patch(original, patch_of("local b = 2", "local b = 22"))

        assert.is_true(ok)
        assert.are_equal("local a = 1\nlocal b = 22\nlocal c = 3\n", result)
        assert.is_nil(result:find("\r", 1, true), "LF-only input must not gain CR characters")
    end)

    it("does not double up into CR CR LF", function()
        local original = "local a = 1\r\nlocal b = 2\r\n"

        local ok, result = patcher.apply_patch(original, patch_of("local a = 1", "local a = 1"))

        -- Zero-op patch is rejected outright, so use a real edit to reach the success path.
        assert.is_false(ok)

        local ok2, result2 = patcher.apply_patch(original, patch_of("local a = 1", "local a = 9"))

        assert.is_true(ok2)
        assert.are_equal("local a = 9\r\nlocal b = 2\r\n", result2)
        assert.is_nil(result2:find("\r\r", 1, true), "restoration must not produce CR CR LF")
    end)

    it("treats a minority of CRLF pairs as LF (conservative majority rule)", function()
        -- 1 CRLF pair against 5 bare LF: CRLF is not dominant, so the file is normalized
        -- to LF. This documents the deliberate threshold rather than guessing at it.
        local original = "a\r\nb\nc\nd\ne\nf\n"

        local ok, result = patcher.apply_patch(original, patch_of("b", "B"))

        assert.is_true(ok)
        assert.are_equal("a\nB\nc\nd\ne\nf\n", result)
    end)

    it("keeps the returned diff internally consistent for CRLF input", function()
        local original = "local a = 1\r\nlocal b = 2\r\nlocal c = 3\r\n"

        local ok, _, _, diff_str = patcher.apply_patch(original, patch_of("local b = 2", "local b = 22"))

        assert.is_true(ok)
        assert.is_truthy(diff_str)
        -- The diff is computed from normalized lines on both sides, so it must still show
        -- the change and must not smuggle CR characters into the reviewer-facing output.
        assert.is_truthy(diff_str:find("-local b = 2", 1, true))
        assert.is_truthy(diff_str:find("+local b = 22", 1, true))
        assert.is_nil(diff_str:find("\r", 1, true), "diff must stay LF-normalized")
    end)
end)
