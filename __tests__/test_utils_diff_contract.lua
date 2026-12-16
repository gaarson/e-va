
local diff_b = require("utils.diff")

-- ============================================================================
-- CONTRACT SUITE FOR ENGINE B (utils/diff.lua :: compute_diff)
--
-- HISTORY: THIS FILE USED TO BE A DEFECT LEDGER
-- Engine B is a SECOND, INDEPENDENT diff implementation. It is consumed by
-- multi_stage_executor/context_builder.lua inside maybe_diff(), which on
-- revision iterations SUBSTITUTES this diff for the full file. That makes
-- Engine B the REVIEWER'S REVISION VIEW: when it is wrong, the reviewer
-- rejects changes that were actually correct.
--
-- Engine B was defective (D1..D5). This file previously encoded those defects
-- as a passing DEFECT LEDGER and registered the desired behaviour as
-- pending(). Engine B has since been REWRITTEN as a thin adapter over
-- patcher/diff.lua -- the engine the patch pipeline itself already uses and
-- which is proven replayable by patcher/__tests__/test_diff_properties.lua.
--
-- Both halves of the old file therefore inverted at once: the pending() tests
-- began passing (busted fails a pending test that passes) and the ledger
-- assertions began failing. This file is now a single CONTRACT suite with real
-- assertions, no pending() and no ledger.
--
-- WHAT THE ADAPTER REPAIRED
--   D1  malformed headers '@@ -7 +7 @@'  -> counted '@@ -7,7 +7,7 @@'
--   D2  500-line cap -> '[file too large for inline diff]' stub -> REMOVED
--   D3  '-- No differences' sentinel (shaped like a DELETION) -> ""
--   D4  top insertion old-side coordinate -> see the note below
--   D5  dead local 'result' table / duplicate header emission -> gone
--
-- NOTE ON D4 -- A CORRECTION TO THE DESIGN NOTE
-- The design note asked for an assertion that a top insertion reports old-side
-- start 0 (the GNU diff form, '@@ -0,0 +1,4 @@'). MEASURED, the canonical
-- engine emits '@@ -1,3 +1,4 @@' -- start 1, not 0. Asserting 0 would fail
-- against CORRECT code.
--
-- More importantly, start 1 is not actually a correctness bug here: the
-- inserted line is emitted BEFORE the copied gap, so a standard consumer
-- reconstructs the new file exactly. The property that matters is
-- REPLAYABILITY, not conformance to one particular coordinate convention, so
-- that is what is asserted below. Changing Engine A's coordinate convention is
-- explicitly out of scope (patcher/diff.lua must not be modified).
--
-- NOTE ON INPUT SHAPES
-- compute_diff splits via utils.file_io.read_lines_raw, which normalizes CRLF/CR
-- to LF and drops ONE trailing empty element -- the same convention as
-- patcher.diff.to_lines. So 'a\nb\nc\n' is three lines, not four.
-- ============================================================================

-- Builds n unique lines joined with a trailing newline.
local function big_file(n)
    local lines = {}
    for i = 1, n do
        lines[i] = string.format("line_%04d = %04d", i, i)
    end
    return table.concat(lines, "\n") .. "\n"
end

-- Counts how many lines of a diff are exactly the given text.
local function count_exact_lines(text, target)
    local n = 0
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        if line == target then n = n + 1 end
    end
    return n
end

-- Collects the body lines (everything except the leading '--- '/'+++ ' pair,
-- stripped POSITIONALLY -- a deleted line beginning with '-- ' would otherwise be
-- mistaken for a header).
local function body_lines(text)
    local out = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        out[#out + 1] = line
    end
    if #out >= 2 and out[1]:sub(1, 4) == "--- " and out[2]:sub(1, 4) == "+++ " then
        table.remove(out, 1)
        table.remove(out, 1)
    end
    return out
end

-- Extracts the old-side start coordinate from the first hunk header.
local function first_old_start(text)
    for _, line in ipairs(body_lines(text)) do
        if line:sub(1, 3) == "@@ " then
            local s = line:match("^@@ %-(%d+)")
            return tonumber(s)
        end
    end
    return nil
end

-- Splits file content into a line list using the SAME convention as
-- read_lines_raw, so replay() compares like with like.
local function split_lines(content)
    local out = {}
    for line in (content .. "\n"):gmatch("([^\n]*)\n") do
        out[#out + 1] = line
    end
    if #out > 0 and out[#out] == "" then table.remove(out) end
    return out
end

-- Reimplements a STANDARD unified-diff consumer (patch(1), git apply).
--
-- A unified diff is PARTIAL: it prints hunks only, so the unchanged runs
-- BETWEEN hunks are absent from the body and must be copied from old_lines
-- using each '@@ -a,b +c,d @@' header's old-side start. Rules:
--   '@@'  -> copy old_lines[ptr .. a-1] verbatim, then ptr = a
--   ' '   -> keep old_lines[ptr], ptr++
--   '-'   -> drop old_lines[ptr], ptr++
--   '+'   -> append the remainder of the line
-- Anything left over after the last hunk is copied verbatim. Any other tag is a
-- HARD ERROR: the generator must never invent a category.
--
-- Returns the rebuilt line list, or nil plus a reason on an unparseable header.
local function replay(old_lines, diff_str)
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
                if not old_start then
                    return nil, "unparseable hunk header: [" .. line .. "]"
                end
                copy_gap(tonumber(old_start))
            elseif tag == "-" then
                ptr = ptr + 1
            elseif tag == "+" then
                out[#out + 1] = line:sub(2)
            elseif tag == " " then
                out[#out + 1] = old_lines[ptr]
                ptr = ptr + 1
            else
                return nil, "unexpected diff line tag: [" .. tag .. "]"
            end
        end
    end
    copy_gap(#old_lines + 1)
    return out
end

-- Asserts that replaying the diff of old->new reproduces new exactly.
local function assert_replays(name, old_content, new_content)
    local d = diff_b.compute_diff(old_content, new_content, "f", "f")
    assert.are_equal("string", type(d), name .. ": diff must be a string")

    if d == "" then
        -- Identical input is the only legitimate empty result.
        assert.are_equal(old_content, new_content,
            name .. ": empty diff implies byte-identical input")
        return
    end

    local rebuilt, err = replay(split_lines(old_content), d)
    assert.is_truthy(rebuilt, name .. ": " .. tostring(err))

    local expected = split_lines(new_content)
    assert.are_equal(#expected, #rebuilt, name .. ": rebuilt length")
    for i = 1, #expected do
        assert.are_equal(expected[i], rebuilt[i], name .. ": line " .. i)
    end
end

-- ===========================================================================
-- CONTRACT
-- ===========================================================================
describe("CONTRACT (Engine B delegates to Engine A)", function()

    describe("D1: hunk header grammar", function()
        it("emits counted headers on both sides", function()
            local d = diff_b.compute_diff("a\nb\nc\n", "a\nB\nc\n", "f", "f")

            local found = false
            for _, line in ipairs(body_lines(d)) do
                if line:sub(1, 3) == "@@ " then
                    found = true
                    assert.is_truthy(line:match("^@@ %-%d+,%d+ %+%d+,%d+ @@$"),
                        "malformed header: [" .. line .. "]")
                end
            end
            assert.is_true(found, "diff must contain at least one hunk header")
        end)

        it("never emits the old count-less header form", function()
            local d = diff_b.compute_diff("a\nb\nc\n", "a\nB\nc\n", "f", "f")
            assert.is_nil(d:find("@@ -1 +1 @@", 1, true))
            for _, line in ipairs(body_lines(d)) do
                if line:sub(1, 3) == "@@ " then
                    assert.is_nil(line:match("^@@ %-%d+ %+%d+ @@$"),
                        "count-less header survived: [" .. line .. "]")
                end
            end
        end)
    end)

    describe("D2: no size cap", function()
        it("diffs a 600-line file instead of collapsing to a stub", function()
            local old_c = big_file(600)
            local new_c = old_c:gsub("line_0300 = 0300", "line_0300 = 9999")

            local d = diff_b.compute_diff(old_c, new_c, "f", "f")

            assert.is_nil(d:find("[file too large for inline diff]", 1, true),
                "large files must not collapse to a stub")
            assert.is_truthy(d:find("+line_0300 = 9999", 1, true),
                "the actual edit must be visible")
            assert.is_truthy(d:find("-line_0300 = 0300", 1, true),
                "the removed line must be visible")
        end)

        it("keeps the large-file diff small and replayable", function()
            local old_c = big_file(600)
            local new_c = old_c:gsub("line_0010 = 0010", "line_0010 = 1010")
            new_c = new_c:gsub("line_0590 = 0590", "line_0590 = 5959")

            local d = diff_b.compute_diff(old_c, new_c, "f", "f")

            assert.is_truthy(#d < 2000,
                string.format("expected a compact diff, got %d bytes", #d))
            local hunks = 0
            for _, line in ipairs(body_lines(d)) do
                if line:sub(1, 3) == "@@ " then hunks = hunks + 1 end
            end
            assert.are_equal(2, hunks)
            assert_replays("600 lines, 2 edits", old_c, new_c)
        end)
    end)

    describe("D3: the no-change result", function()
        it("returns the empty string", function()
            local d = diff_b.compute_diff("a\nb\n", "a\nb\n", "f", "f")
            assert.are_equal("", d)
        end)

        it("is never shaped like a deletion", function()
            local d = diff_b.compute_diff("a\nb\n", "a\nb\n", "f", "f")
            assert.is_not_true(d == "-- No differences")
            assert.is_nil(d:match("^%-%-"), "no-change result must not begin with '--'")
        end)

        it("returns '' for two empty inputs", function()
            assert.are_equal("", diff_b.compute_diff("", "", "f", "f"))
        end)
    end)

    describe("D4: top insertion coordinate", function()
        -- See the file header: the design note predicted old-side start 0, but
        -- the canonical engine emits 1. What matters is that the diff REPLAYS,
        -- which is asserted here rather than a coordinate convention.
        it("replays a top insertion exactly", function()
            assert_replays("top insertion", "a\nb\nc\n", "X\na\nb\nc\n")
        end)

        it("parses to a well-formed old-side start", function()
            local d = diff_b.compute_diff("a\nb\nc\n", "X\na\nb\nc\n", "f", "f")
            local start = first_old_start(d)
            assert.are_equal("number", type(start),
                "header must carry a parseable old-side start")
            assert.is_truthy(start >= 0, "old-side start must be non-negative")
        end)

        it("replays an insertion into an empty file", function()
            assert_replays("insert into empty old", "", "a\nb\n")
        end)
    end)

    describe("D5: header emission", function()
        it("emits exactly one header pair", function()
            local d = diff_b.compute_diff("a\nb\nc\n", "a\nB\nc\n", "f", "f")
            assert.are_equal(1, count_exact_lines(d, "--- f"))
            assert.are_equal(1, count_exact_lines(d, "+++ f"))
        end)

        it("honours distinct labels positionally", function()
            local d = diff_b.compute_diff("a\nb\n", "a\nB\n")
            assert.are_equal(1, count_exact_lines(d, "--- original"))
            assert.are_equal(1, count_exact_lines(d, "+++ modified"))
        end)

        it("does not mistake a marker-looking deletion for a header", function()
            -- A deleted line whose content begins with '-- ' renders as '--- ...'.
            -- Label restoration is positional precisely so this cannot corrupt the
            -- header pair.
            local d = diff_b.compute_diff(
                "keep\n-- looks like a header\ntail\n",
                "keep\ntail\n", "f", "f")
            assert.are_equal(1, count_exact_lines(d, "--- f"))
            assert.are_equal(1, count_exact_lines(d, "+++ f"))
            assert_replays("marker-looking deletion",
                "keep\n-- looks like a header\ntail\n", "keep\ntail\n")
        end)
    end)

    describe("REPLAYABILITY (the property that actually matters)", function()
        it("reconstructs a mid-file substitution", function()
            assert_replays("mid-file substitution", "a\nb\nc\nd\n", "a\nb\nB\nd\n")
        end)

        it("reconstructs a pure insertion", function()
            assert_replays("pure insertion", "a\nb\nc\n", "a\nX\nb\nc\n")
        end)

        it("reconstructs a pure deletion", function()
            assert_replays("pure deletion", "a\nb\nc\n", "a\nc\n")
        end)

        it("reconstructs an append at EOF", function()
            assert_replays("append at EOF", "a\nb\nc\n", "a\nb\nc\nd\n")
        end)

        it("reconstructs a change at line 1", function()
            assert_replays("change at line 1", "a\nb\nc\n", "Z\nb\nc\n")
        end)

        it("reconstructs a change at the last line", function()
            assert_replays("change at last line", "a\nb\nc\n", "a\nb\nZ\n")
        end)

        it("reconstructs a whole-file replacement", function()
            assert_replays("whole-file replace", "a\nb\nc\n", "x\ny\nz\nw\n")
        end)

        it("reconstructs a whitespace-only change", function()
            -- Indentation edits must stay visible; a fuzzy comparison would
            -- collapse them and blind the reviewer.
            assert_replays("whitespace-only", "  return 1\n", "    return 1\n")
        end)

        it("reconstructs a 600-line file with two edits", function()
            local old_c = big_file(600)
            local new_c = old_c:gsub("line_0010 = 0010", "line_0010 = 1010")
            new_c = new_c:gsub("line_0590 = 0590", "line_0590 = 5959")
            assert_replays("600 lines, 2 edits", old_c, new_c)
        end)

        it("reconstructs a multi-line block replacement", function()
            local old_c = table.concat(
                { "l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8" }, "\n") .. "\n"
            local new_c = table.concat(
                { "l1", "X", "Y", "Z", "l5", "l6", "l7", "l8" }, "\n") .. "\n"
            assert_replays("block replacement", old_c, new_c)
        end)
    end)

    describe("PUBLIC SIGNATURE PRESERVED", function()
        it("defaults the labels when omitted", function()
            local d = diff_b.compute_diff("a\nb\n", "a\nB\n")
            assert.is_truthy(d:find("--- original", 1, true))
            assert.is_truthy(d:find("+++ modified", 1, true))
        end)

        it("accepts nil content without raising", function()
            assert.are_equal("string", type(diff_b.compute_diff(nil, nil, "f", "f")))
        end)

        it("normalizes CRLF input to the LF line convention", function()
            local d = diff_b.compute_diff("a\r\nb\r\n", "a\r\nB\r\n", "f", "f")
            assert.is_nil(d:find("\r", 1, true), "diff must stay LF-normalized")
            assert.is_truthy(d:find("+B", 1, true))
        end)
    end)
end)
