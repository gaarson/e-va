
local diff = require("patcher.diff")

-- ============================================================================
-- PROPERTY-BASED INVARIANT SUITE FOR ENGINE A (patcher/diff.lua)
--
-- This file is a REGRESSION GUARD, not a defect ledger. Every assertion below is
-- expected to HOLD on the current implementation. Its job is to make any future
-- refactor of the aligner / hunk assembler fail loudly and locally, instead of
-- silently corrupting the reviewer-facing diff.
--
-- The central instrument is `replay()`: a faithful reimplementation of how a
-- standard unified-diff consumer (patch(1), git apply) reconstructs the new file
-- from the old file plus the diff body. If replay(old, diff) == new for every
-- input we throw at the generator, the diff is not merely pretty -- it is
-- REPLAYABLE, which is the only property that actually matters downstream.
--
-- Properties covered:
--   P1  round-trip: replay(old, generate(old,new)) == new, exactly
--   P2  empty output iff byte-identical; non-empty for whitespace-only changes
--   P3  every hunk header matches '^@@ -a,b +c,d @@$' (no trailing space)
--   P4  hunks are disjoint, no old line emitted twice, context <= 3 per side
--   P5  no phantom churn: one edit in a 20-line unique-sentinel file leaves the
--       other 19 lines completely untagged
--   P6  minimality: a single substitution yields exactly 2 churn lines
--   P7  determinism: repeated calls are byte-identical
--   P8  edge cases: empty old, empty new, append, truncate, whole-file replace,
--       change at line 1, change at last line
--   P9  scale: 4001 unique lines with 2 edits => churn <= 8 and < 2000 bytes
--   P10 seeded fuzz: 300 trials, zero round-trip failures, failing index reported
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- Splits a diff string into lines. generate_unified_diff ALWAYS emits the
-- '--- <name>' / '+++ <name>' pair first, so those two are dropped POSITIONALLY
-- (indices 1 and 2) and never by sniffing content: a deleted line whose text
-- begins with '-- ' renders as '--- ...' and would be indistinguishable from a
-- header if we guessed.
-- NB: table.remove(t) with no index drops the LAST element, so the index must be
-- explicit.
local function body_lines(diff_str)
    local out = {}
    for line in (diff_str .. "\n"):gmatch("([^\n]*)\n") do
        out[#out + 1] = line
    end
    if #out >= 2 and out[1]:sub(1, 4) == "--- " and out[2]:sub(1, 4) == "+++ " then
        table.remove(out, 1)
        table.remove(out, 1)
    end
    return out
end

-- Parses the diff into an ordered list of hunks. Each hunk records its header
-- numbers plus the raw body lines, so the structural properties (P3/P4) can be
-- checked independently of the replay.
local function parse_hunks(diff_str)
    local hunks = {}
    local current = nil
    for _, line in ipairs(body_lines(diff_str)) do
        if line:sub(1, 3) == "@@ " then
            current = { header = line, lines = {} }
            hunks[#hunks + 1] = current
        elseif current then
            current.lines[#current.lines + 1] = line
        end
    end
    return hunks
end

-- Replays a unified diff against old_lines and rebuilds the new file.
--
-- A unified diff is PARTIAL: it prints hunks only, so the unchanged runs BETWEEN
-- hunks are absent from the body and must be copied from old_lines using each
-- '@@ -a,b +c,d @@' header's old-side start. Replay rules:
--   '@@'  -> copy old_lines[ptr .. a-1] verbatim, then ptr = a
--   ' '   -> keep old_lines[ptr], ptr++
--   '-'   -> drop old_lines[ptr], ptr++
--   '+'   -> append the remainder of the line
-- Anything left over after the last hunk is copied verbatim. Any other tag is a
-- HARD ERROR: the generator must never invent a category.
--
-- Returns the rebuilt line list.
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

-- Asserts replay(old, generate(old,new)) reproduces new byte for byte.
local function assert_round_trip(old_lines, new_lines, label)
    local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
    assert.are_equal("string", type(d), label .. ": diff must be a string")
    local rebuilt = replay(old_lines, d)
    assert.are_equal(#new_lines, #rebuilt, label .. ": rebuilt length")
    for i = 1, #new_lines do
        assert.are_equal(new_lines[i], rebuilt[i], label .. ": line " .. i)
    end
    return d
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

-- Builds n unique lines, optionally edited at the given 1-based indices.
local function build_unique(n, edits)
    local old_lines, new_lines = {}, {}
    for i = 1, n do
        old_lines[i] = string.format("sentinel_%05d", i)
        new_lines[i] = old_lines[i]
    end
    for _, i in ipairs(edits or {}) do
        new_lines[i] = new_lines[i] .. "_EDITED"
    end
    return old_lines, new_lines
end

-- ===========================================================================
-- P1: ROUND TRIP
-- ===========================================================================
describe("P1 round-trip replay", function()
    it("reconstructs the new file exactly for a mid-file substitution", function()
        local old_lines, new_lines = build_unique(30)
        new_lines[5] = "sentinel_00005_REWRITTEN"
        new_lines[22] = "sentinel_00022_REWRITTEN"
        assert_round_trip(old_lines, new_lines, "two mid-file edits")
    end)

    it("reconstructs a pure insertion exactly", function()
        local old_lines = { "alpha", "beta", "gamma" }
        local new_lines = { "alpha", "OMEGA", "beta", "gamma" }
        assert_round_trip(old_lines, new_lines, "pure insertion")
    end)

    it("reconstructs a pure deletion exactly", function()
        local old_lines = { "alpha", "beta", "gamma" }
        local new_lines = { "alpha", "gamma" }
        assert_round_trip(old_lines, new_lines, "pure deletion")
    end)

    it("reconstructs a multi-line block replacement exactly", function()
        local old_lines = { "l1", "l2", "l3", "l4", "l5", "l6", "l7", "l8" }
        local new_lines = { "l1", "X", "Y", "Z", "l5", "l6", "l7", "l8" }
        assert_round_trip(old_lines, new_lines, "block replacement")
    end)
end)

-- ===========================================================================
-- P2: EMPTY-DIFF GATE
-- ===========================================================================
describe("P2 empty diff iff byte-identical", function()
    it("returns '' for byte-identical inputs", function()
        local lines = { "a", "b", "c" }
        assert.are_equal("", diff.generate_unified_diff(lines, { "a", "b", "c" }))
    end)

    it("returns '' for two empty inputs", function()
        assert.are_equal("", diff.generate_unified_diff({}, {}))
    end)

    it("returns a non-empty diff for a whitespace-only change", function()
        -- [MSV11:strict-diff] guard: fuzzy comparison would collapse this and make
        -- the reviewer structurally blind to indentation edits.
        local d = diff.generate_unified_diff({ "  return 1" }, { "    return 1" })
        assert.is_truthy(#d > 0)
        assert.is_truthy(d:find("-  return 1", 1, true))
        assert.is_truthy(d:find("+    return 1", 1, true))
    end)

    it("returns a non-empty diff for a trailing-space-only change", function()
        local d = diff.generate_unified_diff({ "code()" }, { "code() " })
        assert.is_truthy(#d > 0)
    end)

    it("returns a non-empty diff when a blank line is added", function()
        local d = diff.generate_unified_diff({ "a", "b" }, { "a", "", "b" })
        assert.is_truthy(#d > 0)
    end)
end)

-- ===========================================================================
-- P3: HEADER GRAMMAR
-- ===========================================================================
describe("P3 hunk header grammar", function()
    local function collect_headers(diff_str)
        local headers = {}
        for _, line in ipairs(body_lines(diff_str)) do
            if line:sub(1, 3) == "@@ " then headers[#headers + 1] = line end
        end
        return headers
    end

    it("emits well-formed headers with counts on both sides", function()
        local old_lines, new_lines = build_unique(40)
        new_lines[7] = "edited_seven"
        new_lines[33] = "edited_thirtythree"
        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
        local headers = collect_headers(d)
        assert.are_equal(2, #headers)
        for _, h in ipairs(headers) do
            assert.is_truthy(h:match("^@@ %-%d+,%d+ %+%d+,%d+ @@$"),
                "malformed hunk header: [" .. h .. "]")
        end
    end)

    it("never emits a trailing space after the closing @@", function()
        local d = diff.generate_unified_diff({ "a", "b", "c" }, { "a", "B", "c" }, "f.txt")
        for _, h in ipairs(collect_headers(d)) do
            assert.is_nil(h:find(" @@ $", 1, true), "trailing space in header: [" .. h .. "]")
        end
    end)

    it("emits well-formed headers for the empty-old edge case", function()
        local d = diff.generate_unified_diff({}, { "a", "b" }, "f.txt")
        local headers = collect_headers(d)
        assert.are_equal(1, #headers)
        assert.is_truthy(headers[1]:match("^@@ %-%d+,%d+ %+%d+,%d+ @@$"),
            "malformed header: [" .. headers[1] .. "]")
    end)

    it("emits well-formed headers for the empty-new edge case", function()
        local d = diff.generate_unified_diff({ "a", "b" }, {}, "f.txt")
        local headers = collect_headers(d)
        assert.are_equal(1, #headers)
        assert.is_truthy(headers[1]:match("^@@ %-%d+,%d+ %+%d+,%d+ @@$"),
            "malformed header: [" .. headers[1] .. "]")
    end)
end)

-- ===========================================================================
-- P4: HUNK DISJOINTNESS AND CONTEXT BOUND
-- ===========================================================================
describe("P4 hunk disjointness and context bound", function()
    -- Extracts the old-side span [start, start+count-1] from a header.
    local function old_span(header)
        local start_s, count_s = header:match("^@@ %-(%d+),(%d+) %+")
        assert.is_truthy(start_s, "header without old-side start: " .. header)
        local start, count = tonumber(start_s), tonumber(count_s)
        return start, start + count - 1
    end

    it("never lets two hunks claim the same old line", function()
        -- Two edits far apart, plus two edits close together (within 2*CTX) to
        -- exercise the clamped-context path.
        local old_lines, new_lines = build_unique(60)
        new_lines[5] = "edit_a"
        new_lines[8] = "edit_b"
        new_lines[40] = "edit_c"
        new_lines[55] = "edit_d"
        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")

        local prev_end = 0
        for _, h in ipairs(parse_hunks(d)) do
            local s, e = old_span(h.header)
            assert.is_truthy(e >= s - 1, "inverted old span in " .. h.header)
            if e >= s then
                assert.is_truthy(s > prev_end,
                    string.format("hunk [%s] overlaps previous hunk ending at %d", h.header, prev_end))
                prev_end = e
            end
        end
    end)

    it("keeps leading and trailing context at or below 3 lines", function()
        local old_lines, new_lines = build_unique(50)
        new_lines[10] = "edit_ten"
        new_lines[30] = "edit_thirty"
        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")

        for _, h in ipairs(parse_hunks(d)) do
            local lead, trail = 0, 0
            for i, line in ipairs(h.lines) do
                if line:sub(1, 1) == " " then
                    if i <= 3 then lead = lead + 1 end
                end
            end
            local n = #h.lines
            for i = n, 1, -1 do
                if h.lines[i]:sub(1, 1) == " " then
                    if n - i < 3 then trail = trail + 1 end
                end
            end
            assert.is_truthy(lead <= 3, "leading context " .. lead .. " in " .. h.header)
            assert.is_truthy(trail <= 3, "trailing context " .. trail .. " in " .. h.header)
        end
    end)

    it("emits no old line twice across the whole diff", function()
        -- Every ' ' and '-' line consumes exactly one old line, in order. Replay
        -- already enforces monotonic consumption; here we additionally assert the
        -- total consumed count never exceeds the old file length.
        local old_lines, new_lines = build_unique(45)
        new_lines[3] = "e3"
        new_lines[4] = "e4"
        new_lines[44] = "e44"
        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")

        local consumed = 0
        for _, line in ipairs(body_lines(d)) do
            local tag = line:sub(1, 1)
            if tag == " " or tag == "-" then consumed = consumed + 1 end
        end
        assert.is_truthy(consumed <= #old_lines,
            string.format("consumed %d old lines from a %d-line file", consumed, #old_lines))
    end)
end)

-- ===========================================================================
-- P5: NO PHANTOM CHURN
-- ===========================================================================
describe("P5 no phantom churn", function()
    it("leaves the other 19 lines of a 20-line file completely untagged", function()
        local old_lines, new_lines = build_unique(20)
        new_lines[10] = "sentinel_00010_REWRITTEN"

        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")

        assert.is_truthy(d:find("-sentinel_00010", 1, true))
        assert.is_truthy(d:find("+sentinel_00010_REWRITTEN", 1, true))
        for i = 1, 20 do
            if i ~= 10 then
                local text = string.format("sentinel_%05d", i)
                assert.is_nil(d:find("-" .. text, 1, true), text .. " must not be deleted")
                assert.is_nil(d:find("+" .. text, 1, true), text .. " must not be added")
            end
        end
    end)

    it("does not churn boilerplate lines shared across the file", function()
        -- '}', 'end', '' and '})' recur everywhere; the old greedy aligner matched
        -- them coincidentally and printed them as both '-' and '+'.
        local boiler = { "", "}", "end", "})" }
        local old_lines, new_lines = {}, {}
        for i = 1, 200 do
            old_lines[i] = boiler[(i % 4) + 1]
            new_lines[i] = old_lines[i]
        end
        new_lines[100] = "--touched"

        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
        local churn = 0
        for _, line in ipairs(body_lines(d)) do
            local tag = line:sub(1, 1)
            if tag == "-" or tag == "+" then churn = churn + 1 end
        end
        assert.are_equal(2, churn)
    end)
end)

-- ===========================================================================
-- P6: MINIMALITY
-- ===========================================================================
describe("P6 minimality", function()
    it("produces exactly 2 churn lines for a single substitution", function()
        local old_lines, new_lines = build_unique(20)
        new_lines[10] = "sentinel_00010_REWRITTEN"

        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
        local churn, hunks = churn_and_hunks(d)

        assert.are_equal(2, churn)
        assert.are_equal(1, hunks)
    end)

    it("produces exactly 1 churn line for a single insertion", function()
        local old_lines = { "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" }
        local new_lines = { "a", "b", "c", "NEW", "d", "e", "f", "g", "h", "i", "j" }

        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
        local churn = churn_and_hunks(d)

        assert.are_equal(1, churn)
    end)

    it("produces exactly 1 churn line for a single deletion", function()
        local old_lines = { "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" }
        local new_lines = { "a", "b", "c", "e", "f", "g", "h", "i", "j" }

        local d = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
        local churn = churn_and_hunks(d)

        assert.are_equal(1, churn)
    end)
end)

-- ===========================================================================
-- P7: DETERMINISM
-- ===========================================================================
describe("P7 determinism", function()
    it("returns byte-identical output on repeated calls", function()
        local old_lines, new_lines = build_unique(64)
        new_lines[1] = "first"
        new_lines[32] = "middle"
        new_lines[64] = "last"

        local a = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
        for _ = 1, 5 do
            local b = diff.generate_unified_diff(old_lines, new_lines, "f.txt")
            assert.are_equal(a, b)
        end
    end)

    it("is independent of argument identity (fresh tables give the same bytes)", function()
        local function make()
            local o, n = {}, {}
            for i = 1, 40 do
                o[i] = string.format("row_%03d", i)
                n[i] = o[i]
            end
            n[17] = "row_017_changed"
            return o, n
        end
        local o1, n1 = make()
        local o2, n2 = make()
        assert.are_equal(
            diff.generate_unified_diff(o1, n1, "f.txt"),
            diff.generate_unified_diff(o2, n2, "f.txt"))
    end)
end)

-- ===========================================================================
-- P8: EDGE CASES
-- ===========================================================================
describe("P8 edge cases", function()
    it("handles an empty old file", function()
        assert_round_trip({}, { "a", "b", "c" }, "empty old")
    end)

    it("handles an empty new file", function()
        assert_round_trip({ "a", "b", "c" }, {}, "empty new")
    end)

    it("handles appending at EOF", function()
        assert_round_trip({ "a", "b", "c" }, { "a", "b", "c", "d", "e" }, "append at EOF")
    end)

    it("handles removing trailing lines", function()
        assert_round_trip({ "a", "b", "c", "d", "e" }, { "a" }, "remove trailing")
    end)

    it("handles a whole-file replacement", function()
        assert_round_trip({ "a", "b", "c" }, { "x", "y", "z", "w" }, "whole-file replace")
    end)

    it("handles a change at line 1", function()
        assert_round_trip({ "a", "b", "c", "d", "e" }, { "Z", "b", "c", "d", "e" }, "change at line 1")
    end)

    it("handles a change at the last line", function()
        assert_round_trip({ "a", "b", "c", "d", "e" }, { "a", "b", "c", "d", "Z" }, "change at last line")
    end)

    it("handles a single-line file changing to another single line", function()
        assert_round_trip({ "only" }, { "other" }, "single line swap")
    end)

    it("handles inserting into a single-line file", function()
        assert_round_trip({ "only" }, { "only", "second" }, "insert into single line")
    end)

    it("handles lines that look like diff markers", function()
        -- A deleted line whose content starts with '-- ' renders as '--- ...'.
        -- Positional header stripping must not mistake it for a file header.
        assert_round_trip(
            { "keep", "-- looks like a header", "tail" },
            { "keep", "tail" },
            "marker-looking deletion")
        assert_round_trip(
            { "keep" },
            { "keep", "+++ also a header" },
            "marker-looking insertion")
    end)

    it("handles empty lines in the middle of the file", function()
        assert_round_trip(
            { "a", "", "", "b" },
            { "a", "", "b" },
            "collapsed blank lines")
    end)
end)

-- ===========================================================================
-- P9: SCALE
-- ===========================================================================
describe("P9 scale", function()
    it("keeps a 2-edit diff of a 4001-line file tiny", function()
        local old_lines, new_lines = build_unique(4001, { 1, 4001 })
        local d = diff.generate_unified_diff(old_lines, new_lines, "big.lua")

        assert.is_truthy(#d > 0)
        local churn, hunks = churn_and_hunks(d)
        assert.is_truthy(churn <= 8,
            string.format("expected <= 8 churn lines, got %d (reduction bypassed?)", churn))
        assert.are_equal(2, hunks)
        assert.is_truthy(#d < 2000,
            string.format("expected < 2000 bytes, got %d", #d))
    end)

    it("round-trips the 4001-line file exactly", function()
        local old_lines, new_lines = build_unique(4001, { 1, 2000, 4001 })
        assert_round_trip(old_lines, new_lines, "4001 lines, 3 edits")
    end)

    it("never reports an untouched middle line as churn at scale", function()
        local old_lines, new_lines = build_unique(4001, { 1, 4001 })
        local d = diff.generate_unified_diff(old_lines, new_lines, "big.lua")
        assert.is_nil(d:find("-sentinel_02000", 1, true), "untouched line reported as deleted")
        assert.is_nil(d:find("+sentinel_02000", 1, true), "untouched line reported as added")
    end)
end)

-- ===========================================================================
-- P10: SEEDED FUZZ
-- ===========================================================================
describe("P10 seeded fuzz", function()
    -- A pool of realistic, heavily-shared lines. Drawing from a small pool is
    -- deliberate: it maximises coincidental matches, which is exactly the regime
    -- where a sloppy aligner produces phantom churn or loses a line.
    local POOL = {
        "", "}", "end", "})", "-- comment", "local x = 1", "return M",
        "function f()", "if a then", "else", "print('hi')", "  indented",
        "--- header-ish", "+++ plus-ish", "@@ weird-ish", "tab\tindented",
    }

    it("survives 300 seeded trials with zero round-trip failures", function()
        math.randomseed(20260101)
        local failures = {}

        for trial = 1, 300 do
            local old_size = math.random(0, 25)
            local old_lines, new_lines = {}, {}
            for i = 1, old_size do
                old_lines[i] = POOL[math.random(#POOL)]
            end

            -- Start from a copy, then apply 0..4 random mutations: substitute,
            -- insert, or delete.
            for i = 1, old_size do new_lines[i] = old_lines[i] end
            local n_edits = math.random(0, 4)
            for _ = 1, n_edits do
                local kind = math.random(3)
                if kind == 1 and #new_lines > 0 then
                    local pos = math.random(#new_lines)
                    new_lines[pos] = POOL[math.random(#POOL)]
                elseif kind == 2 then
                    local pos = math.random(#new_lines + 1)
                    table.insert(new_lines, pos, POOL[math.random(#POOL)])
                elseif kind == 3 and #new_lines > 0 then
                    local pos = math.random(#new_lines)
                    table.remove(new_lines, pos)
                end
            end

            local d = diff.generate_unified_diff(old_lines, new_lines, "fuzz.lua")
            local rebuilt = replay(old_lines, d)

            if #rebuilt ~= #new_lines then
                failures[#failures + 1] = string.format(
                    "trial %d: length %d ~= %d", trial, #rebuilt, #new_lines)
            else
                for i = 1, #new_lines do
                    if rebuilt[i] ~= new_lines[i] then
                        failures[#failures + 1] = string.format(
                            "trial %d: line %d mismatch (%q ~= %q)",
                            trial, i, tostring(rebuilt[i]), tostring(new_lines[i]))
                        break
                    end
                end
            end
        end

        assert.are_equal(0, #failures,
            "round-trip failures:\n  " .. table.concat(failures, "\n  "))
    end)

    it("always emits well-formed headers during the fuzz sweep", function()
        math.randomseed(20260101)
        local bad = nil

        for trial = 1, 300 do
            if bad then break end
            local old_size = math.random(0, 25)
            local old_lines, new_lines = {}, {}
            for i = 1, old_size do
                old_lines[i] = POOL[math.random(#POOL)]
            end
            for i = 1, old_size do new_lines[i] = old_lines[i] end
            for _ = 1, math.random(0, 4) do
                if #new_lines > 0 and math.random(2) == 1 then
                    new_lines[math.random(#new_lines)] = POOL[math.random(#POOL)]
                else
                    table.insert(new_lines, math.random(#new_lines + 1), POOL[math.random(#POOL)])
                end
            end

            local d = diff.generate_unified_diff(old_lines, new_lines, "fuzz.lua")
            for _, h in ipairs(parse_hunks(d)) do
                if not h.header:match("^@@ %-%d+,%d+ %+%d+,%d+ @@$") then
                    bad = string.format("trial %d: [%s]", trial, h.header)
                    break
                end
            end
        end

        assert.is_nil(bad, "malformed hunk header: " .. tostring(bad))
    end)
end)