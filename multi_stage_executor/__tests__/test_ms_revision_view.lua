local cb = require("multi_stage_executor.context_builder")

-- ============================================================================
-- REGRESSION SUITE: THE MULTI-STAGE REVISION VIEW
--
-- SUBJECT
-- multi_stage_executor/context_builder.lua :: build_generate_system_context, and
-- specifically the inner closure `maybe_diff`. On revision iterations
-- (self.iteration > 1) it substitutes a DIFF for the full file.
--
-- WHY THIS MATTERS MORE THAN IT LOOKS
-- This agent runs on itself. The revision view is what the REVIEWER reads when
-- judging whether a generated patch actually fixed the problem. Every defect
-- below made that view smaller, staler, or malformed -- so the reviewer
-- rejected changes that were correct, or approved ones that were not.
--
-- STATUS: MS1..MS6 ARE REPAIRED
-- This file used to be a DEFECT LEDGER: it asserted the BROKEN output on
-- purpose, so that fixing a defect would make the test fail and force the
-- corrected expectation upward. Those defects have now been fixed, in two
-- places:
--
--   1. utils/diff.lua was rewritten as an adapter over patcher/diff.lua,
--      removing the malformed '@@ -7 +7 @@' header, the 500-line
--      '[file too large for inline diff]' stub and the '-- No differences'
--      sentinel. See __tests__/test_utils_diff_contract.lua.
--   2. maybe_diff was rewritten to be side-effect free, cumulative,
--      semantically validating, and to diff UNTRUNCATED content.
--
-- This file is therefore now a PURE REGRESSION GUARD. Every assertion states
-- the CORRECT behaviour. If any of them fails, the repair has regressed.
--
-- MEASURED BEFORE -> AFTER (reproduced by running this suite)
--   MS1 cumulative   1/1, 1/2, 1/3, churn pinned at 4
--                ->  1/1, 2/2, 3/3, churn 4 -> 6 -> 8, body 271 -> 524 -> 777
--   MS2 double build churn 4 then 0 (diff erased)
--                ->  b1 == b2, churn 4 / 4
--   MS3 trailing nl  body == '-- No differences' (18 bytes)
--                ->  full file retained, churn 0, 1122 bytes
--   MS4 600-line     77-byte stub, edit hidden
--                ->  275 bytes, edit visible, no stub
--   MS5 header       '@@ -7 +7 @@' (no counts, unreplayable)
--                ->  '@@ -7,7 +7,7 @@', replays exactly
--   MS6 label        current-state label over a 7-of-40-line fragment
--                ->  current-state label over a CUMULATIVE view
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Harness
-- ---------------------------------------------------------------------------

-- Minimal host table. build_generate_system_context reads only these fields, so
-- the module loads and renders with no agent, no registry side effects and no
-- disk access.
--
-- NB the field is _ctx_baseline, not the old _ctx_snapshot: the revision
-- baseline is now seeded once per path and never advanced by rendering.
local function mk(kb, fp, iter, maxc)
    return {
        ctx = {
            knowledge_base = kb,
            thoughts = {},
            config = { PROJECT_ROOT = "." },
        },
        intent = { TOOL = "patch" },
        intent_raw = "fix " .. fp,
        task = "fix " .. fp,
        file_path = fp,
        iteration = iter,
        max_context_chars = maxc or 200000,
        prompts = {},
        _ctx_baseline = {},
    }
end

-- Extracts the rendered BODY of a <file path="..."> block: everything between
-- the newline that closes the opening tag and the closing </file>.
local function ext(s, path)
    local st = s:find('<file path="' .. path, 1, true)
    if not st then return nil end
    local bs = s:find("\n", st, true)
    local be = s:find("</file>", st, true)
    if not bs or not be then return nil end
    return s:sub(bs + 1, be - 1)
end

-- Captures the opening tag itself, so the status attribute can be inspected.
local function tag_of(s, path)
    local st = s:find('<file path="' .. path, 1, true)
    if not st then return "?" end
    return s:match("^(.-)>", st) or "?"
end

-- Counts churn: body lines tagged '-' or '+'.
-- NOTE the trap: a line beginning '--- ' or '+++ ' IS a churn line by this
-- definition, so a diff body always carries at least 2 churn lines from its
-- header pair alone. Assertions below account for that.
local function churn(b)
    if not b then return -1 end
    local c = 0
    for l in (b .. "\n"):gmatch("([^\n]*)\n") do
        local t = l:sub(1, 1)
        if t == "-" or t == "+" then c = c + 1 end
    end
    return c
end

-- Splits a body into a line list.
local function lines_of(b)
    local out = {}
    if not b then return out end
    for l in (b .. "\n"):gmatch("([^\n]*)\n") do
        out[#out + 1] = l
    end
    return out
end

-- Fixture: n unique, self-contained lines. Uniqueness is what makes "which edit
-- is visible?" answerable by substring search.
local function uniq(n)
    local L = {}
    for i = 1, n do
        L[i] = string.format("local function fn_%03d() end", i)
    end
    return table.concat(L, "\n") .. "\n"
end

-- Applies one edit, tagging it _E<tag>( so its visibility is testable.
--
-- CRITICAL: the Lua pattern for a LITERAL '(' is '%(', NOT '%%(' -- a doubled
-- percent matches a literal PERCENT SIGN. Writing '%%(' here makes the gsub a
-- silent no-op, the fixture never changes, and every downstream assertion
-- becomes meaningless while still passing. The assert below is the guard that
-- makes that failure loud instead of invisible.
local function ed(s, i, tag)
    local pat = "fn_" .. string.format("%03d", i) .. "%("
    local rep = "fn_" .. string.format("%03d", i) .. "_E" .. tag .. "("
    local o = s:gsub(pat, rep)
    assert(o ~= s, "EDIT DID NOT LAND at fn_" .. i)
    return o
end

-- How many of the first k edit markers survive into the rendered body.
local function markers_visible(b, k)
    local n = 0
    for m = 1, k do
        if b:find("_E" .. m .. "(", 1, true) then n = n + 1 end
    end
    return n
end

-- Splits file content into a line list using the read_lines_raw convention
-- (normalize, then drop ONE trailing empty element).
local function split_lines(content)
    local out = {}
    for line in (content .. "\n"):gmatch("([^\n]*)\n") do
        out[#out + 1] = line
    end
    if #out > 0 and out[#out] == "" then table.remove(out) end
    return out
end

-- Strips the leading '--- <label>' / '+++ <label>' pair POSITIONALLY.
-- Sniffing content is unsafe: a deleted line whose text begins with '-- '
-- renders as '--- ...' and is indistinguishable from a header.
-- NB: without this, '+++ a.lua' is parsed as an insertion whose content is
-- '++ a.lua', which corrupts every replay assertion below.
local function body_lines(b)
    local out = lines_of(b)
    if #out >= 2 and out[1]:sub(1, 4) == "--- " and out[2]:sub(1, 4) == "+++ " then
        table.remove(out, 1)
        table.remove(out, 1)
    end
    return out
end
-- Reimplements a STANDARD unified-diff consumer (patch(1), git apply). This is
-- the strongest available statement that the reviewer's view is usable: if a
-- conforming consumer can rebuild the edited file from what the reviewer was
-- shown, the view is not merely readable, it is machine-checkable.
--
-- A unified diff is PARTIAL: unchanged runs BETWEEN hunks are absent and must
-- be copied from the old lines using each '@@ -a,b +c,d @@' old-side start.
--   '@@'  -> copy old[ptr .. a-1] verbatim, then ptr = a
--   ' '   -> keep old[ptr], ptr++
--   '-'   -> drop old[ptr], ptr++
--   '+'   -> append the remainder of the line
-- Anything after the last hunk is copied verbatim. Any other tag is an error.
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
                assert.is_truthy(old_start,
                    "hunk header must carry counts: [" .. line .. "]")
                copy_gap(tonumber(old_start))
            elseif tag == "-" then
                ptr = ptr + 1
            elseif tag == "+" then
                out[#out + 1] = line:sub(2)
            elseif tag == " " then
                out[#out + 1] = old_lines[ptr]
                ptr = ptr + 1
            else
                error("unexpected diff line tag: [" .. tag .. "]")
            end
        end
    end
    copy_gap(#old_lines + 1)
    return out
end

-- ===========================================================================
-- 1. CONTRACT (holds today)
-- ===========================================================================
describe("CONTRACT (holds today)", function()

    it("shows the FULL file at iteration 1", function()
        local v0 = uniq(40)
        local h = mk({ ["a.lua"] = v0 }, "a.lua", 1)

        local b = ext(cb.build_generate_system_context(h), "a.lua")

        -- No diff machinery engages on the first attempt.
        assert.are_equal(0, churn(b))
        -- And the file is present VERBATIM, not merely approximately.
        for i = 1, 40 do
            local line = string.format("local function fn_%03d() end", i)
            assert.is_truthy(b:find(line, 1, true), "missing fixture line " .. i)
        end
    end)

    it("carries NO status attribute at iteration 1", function()
        local v0 = uniq(40)
        local h = mk({ ["a.lua"] = v0 }, "a.lua", 1)

        local tag = tag_of(cb.build_generate_system_context(h), "a.lua")

        assert.are_equal("string", type(tag))
        assert.is_nil(tag:find("CURRENT_STATE", 1, true),
            "iteration 1 must not claim a previous-attempt state: " .. tag)
    end)

    it("wraps the rendered context in <project_context>", function()
        local v0 = uniq(40)
        local h = mk({ ["a.lua"] = v0 }, "a.lua", 1)

        local s = cb.build_generate_system_context(h)

        assert.is_truthy(s:find("<project_context>", 1, true))
        assert.is_truthy(s:find("</project_context>", 1, true))
    end)

    it("includes a knowledge_base file named in intent_raw", function()
        -- Relevance is decided by substring search over intent_raw / task /
        -- file_path. A file named in the intent must always reach the reviewer.
        local a, z = uniq(20), uniq(20)
        local h = mk({ ["a.lua"] = a, ["z.lua"] = z }, "a.lua", 1)
        h.intent_raw = "compare a.lua and z.lua"

        local s = cb.build_generate_system_context(h)

        assert.is_truthy(ext(s, "a.lua"), "a.lua named in intent_raw must be included")
        assert.is_truthy(ext(s, "z.lua"), "z.lua named in intent_raw must be included")
    end)

    it("shows the full file when the baseline already matches and iteration == 1", function()
        -- The diff branch is gated on `self.iteration > 1`. Pre-populating the
        -- baseline must therefore change nothing on the first attempt.
        -- (Field renamed from _ctx_snapshot along with the repair.)
        local v0 = uniq(40)
        local kb = { ["a.lua"] = v0 }
        local h = mk(kb, "a.lua", 1)
        h._ctx_baseline = { ["a.lua"] = v0 }

        local b = ext(cb.build_generate_system_context(h), "a.lua")

        assert.are_equal(0, churn(b))
        assert.is_truthy(b:find("local function fn_001() end", 1, true))
    end)

    -- [MS-DIFF-LABEL] EXPECTATION UPDATED DELIBERATELY, not weakened.
    --
    -- This case edits the file, so maybe_diff DOES substitute a diff. The old
    -- attribute (CURRENT_STATE_AFTER_PREVIOUS_ATTEMPT) claimed the body was the
    -- whole current file, which is false for a 7-of-40-line fragment. The body
    -- is now labelled DIFF_FROM_LAST_SEEN_STATE, which is what it actually is.
    -- The companion test below covers the FULL-BODY case, so both attributes
    -- remain under guard.
    it("labels a revision whose body is a DIFF as DIFF_FROM_LAST_SEEN_STATE", function()
        local v0 = uniq(40)
        local kb = { ["a.lua"] = v0 }
        local h = mk(kb, "a.lua", 1)
        cb.build_generate_system_context(h)
        kb["a.lua"] = ed(v0, 10, 1)
        h.iteration = 2

        local s = cb.build_generate_system_context(h)
        local tag = tag_of(s, "a.lua")

        assert.is_truthy(tag:find("DIFF_FROM_LAST_SEEN_STATE", 1, true),
            "a diff body must not be labelled as full current state: " .. tag)
        -- And the old, now-inaccurate label must be gone.
        assert.is_nil(tag:find("CURRENT_STATE_AFTER_PREVIOUS_ATTEMPT", 1, true))
        -- Sanity: the body really is a diff, so the label is honest.
        assert.is_truthy(ext(s, "a.lua"):find("@@", 1, true))
    end)

    -- [MS-DIFF-LABEL] The complementary case: a revision that produced NO
    -- change keeps the full file view, and must therefore keep the
    -- current-state label. Without this the two attributes could collapse back
    -- into one and every test would still pass.
    it("labels a revision whose body is the FULL file as CURRENT_STATE_AFTER_PREVIOUS_ATTEMPT", function()
        local v0 = uniq(40)
        local kb = { ["a.lua"] = v0 }
        local h = mk(kb, "a.lua", 1)
        cb.build_generate_system_context(h)
        -- Line-identical to the baseline: maybe_diff declines to substitute.
        kb["a.lua"] = v0 .. "\n"
        h.iteration = 2

        local s = cb.build_generate_system_context(h)
        local tag = tag_of(s, "a.lua")

        assert.is_truthy(tag:find("CURRENT_STATE_AFTER_PREVIOUS_ATTEMPT", 1, true),
            "a full-file body must keep the current-state label: " .. tag)
        assert.is_nil(tag:find("DIFF_FROM_LAST_SEEN_STATE", 1, true))
        assert.are_equal(0, churn(ext(s, "a.lua")))
    end)
end)

-- ===========================================================================
-- 2. REPAIRED DEFECTS MS1..MS6 (regression guard)
-- ===========================================================================
describe("REPAIRED DEFECTS MS1..MS6 (regression guard)", function()

    -- MS1 -- CUMULATIVE MULTI-EDIT VISIBILITY.
    --
    -- WAS: the baseline advanced on EVERY build, so each revision diffed only
    --   against the immediately preceding state. Measured over a 3-edit
    --   session: 1/1, 1/2, 1/3 edits visible, churn pinned at 4, body never
    --   growing past 269 bytes. At iteration 4 the reviewer judged a 40-line
    --   file from a fragment showing only the THIRD edit.
    --
    -- NOW: the baseline is seeded once and never advanced, so every revision
    --   diffs against the state the reviewer last actually SAW. Measured:
    --   1/1, 2/2, 3/3 visible; churn 4 -> 6 -> 8; body 271 -> 524 -> 777.
    it("MS1: cumulative edits all stay visible across successive revisions", function()
        local cur = uniq(40)
        local kb = { ["a.lua"] = cur }
        local h = mk(kb, "a.lua", 1)
        -- Establish the baseline exactly as a real first attempt would.
        ext(cb.build_generate_system_context(h), "a.lua")

        local prev_churn, prev_bytes = 0, 0
        for k = 1, 3 do
            cur = ed(cur, k * 10, k)
            kb["a.lua"] = cur
            h.iteration = k + 1

            local b = ext(cb.build_generate_system_context(h), "a.lua")

            -- EVERY edit made so far is visible, not just the newest.
            assert.are_equal(k, markers_visible(b, k),
                "iteration " .. (k + 1) .. ": expected " .. k .. "/" .. k .. " edits visible")

            -- The view WIDENS as edits accumulate, and never shrinks.
            assert.is_truthy(churn(b) > prev_churn,
                "churn must grow: " .. churn(b) .. " <= " .. prev_churn)
            assert.is_truthy(#b > prev_bytes,
                "body must grow: " .. #b .. " <= " .. prev_bytes)

            prev_churn, prev_bytes = churn(b), #b
        end

        -- Pinned measured values.
        assert.are_equal(8, prev_churn)
        assert.are_equal(777, prev_bytes)
    end)

    -- MS2 -- IDEMPOTENT CONTEXT BUILD.
    --
    -- WAS: maybe_diff performed the write `self._ctx_snapshot[path] = fc`
    --   inside a nominally read-only renderer. Building twice in one iteration
    --   gave churn 4 then 0 -- the second build silently ERASED the diff. That
    --   sat directly under the determinism guarantee at
    --   test_multi_stage_executor.lua:612.
    --
    -- NOW: rendering performs no advancing write, so repeated builds of
    --   identical state are byte-identical.
    it("MS2: building the context twice yields identical output", function()
        local v0 = uniq(40)
        local kb = { ["a.lua"] = v0 }
        local h = mk(kb, "a.lua", 1)
        cb.build_generate_system_context(h)
        kb["a.lua"] = ed(v0, 10, 1)
        h.iteration = 2

        local b1 = ext(cb.build_generate_system_context(h), "a.lua")
        local b2 = ext(cb.build_generate_system_context(h), "a.lua")

        assert.are_equal(b1, b2)
        assert.are_equal(churn(b1), churn(b2))
        -- And the diff is genuinely present on BOTH renders (not merely
        -- identically absent).
        assert.is_truthy(churn(b1) > 0)
        assert.are_equal(4, churn(b1))
    end)

    -- MS3 -- A NO-CHANGE RESULT NEVER DISPLACES THE FILE VIEW.
    --
    -- WAS: compute_diff returned the literal '-- No differences' and maybe_diff
    --   accepted ANY string satisfying `#d < #fc`. The 18-byte sentinel always
    --   beat a 40-line file view, so a trailing-newline-only change wiped the
    --   reviewer's view of the file entirely.
    --
    -- NOW: compute_diff returns "" for no change, and maybe_diff rejects an
    --   empty result. read_lines_raw drops the trailing empty element, so
    --   v0 and v0..'\n' are line-identical and the FULL file is retained.
    it("MS3: a no-change revision retains the full file view", function()
        local v0 = uniq(40)
        local kb = { ["a.lua"] = v0 }
        local h = mk(kb, "a.lua", 1)
        cb.build_generate_system_context(h)
        kb["a.lua"] = v0 .. "\n"
        h.iteration = 2

        local b = ext(cb.build_generate_system_context(h), "a.lua")

        -- Full file, no diff machinery.
        assert.are_equal(0, churn(b))
        assert.is_truthy(b:find("local function fn_001() end", 1, true))
        -- The sentinel must never reappear.
        assert.is_nil(b:find("No differences", 1, true))
        for i = 1, 40 do
            local line = string.format("local function fn_%03d() end", i)
            assert.is_truthy(b:find(line, 1, true), "missing fixture line " .. i)
        end
    end)

    -- MS4 -- NO SIZE CAP ON THE REVISION VIEW.
    --
    -- WAS: utils/diff.lua bailed out above 500 lines with a 77-byte stub
    --   '[file too large for inline diff]', which maybe_diff happily swapped in
    --   for the 16801-byte file view. The edit was entirely hidden on exactly
    --   the files most likely to need review.
    --
    -- NOW: no cap. Measured: 275 bytes carrying the actual edit.
    it("MS4: a 600-line file shows its edit on revision", function()
        local v0 = uniq(600)
        local kb = { ["a.lua"] = v0 }
        local h = mk(kb, "a.lua", 1)

        -- Baseline: the full file really is shipped on the first attempt.
        local full = ext(cb.build_generate_system_context(h), "a.lua")
        assert.are_equal(16801, #full)

        kb["a.lua"] = ed(v0, 300, 1)
        h.iteration = 2

        local b = ext(cb.build_generate_system_context(h), "a.lua")

        -- The edit is visible...
        assert.is_truthy(b:find("_E1(", 1, true), "the edit must be visible")
        assert.is_truthy(b:find("-local function fn_300() end", 1, true))
        -- ...and the stub is gone.
        assert.is_nil(b:find("[file too large for inline diff]", 1, true))
        -- Still a compact diff, not the whole 16801-byte file.
        assert.is_truthy(#b < 1000, "expected a compact diff, got " .. #b .. " bytes")
        assert.are_equal(275, #b)
    end)

    -- MS5 -- REPLAYABLE HUNK HEADERS.
    --
    -- WAS: headers were emitted as '@@ -7 +7 @@' with NO line counts, so the
    --   output was not a valid unified diff and no standard consumer could
    --   replay it. The reviewer was handed something that looked like a diff
    --   but was not machine-checkable.
    --
    -- NOW: '@@ -7,7 +7,7 @@'. The old exact-body pin encoded the malformed
    --   output and is REPLACED by a replay assertion, which is a strictly
    --   stronger statement: it proves the view is consumable rather than
    --   pinning its exact bytes.
    it("MS5: the injected diff carries counted headers and replays exactly", function()
        local v0 = uniq(40)
        local kb = { ["a.lua"] = v0 }
        local h = mk(kb, "a.lua", 1)
        cb.build_generate_system_context(h)
        kb["a.lua"] = ed(v0, 10, 1)
        h.iteration = 2

        local b = ext(cb.build_generate_system_context(h), "a.lua")

        -- Counted header present...
        local counted = false
        for _, line in ipairs(lines_of(b)) do
            if line:sub(1, 3) == "@@ " then
                counted = true
                assert.is_truthy(line:match("^@@ %-%d+,%d+ %+%d+,%d+ @@$"),
                    "malformed header: [" .. line .. "]")
            end
        end
        assert.is_true(counted, "diff must contain at least one hunk header")
        -- ...and the malformed form is gone.
        assert.is_nil(b:find("@@ -7 +7 @@", 1, true))

        -- The decisive property: a standard consumer rebuilds the edited file.
        local rebuilt = replay(split_lines(v0), b)
        local expected = split_lines(kb["a.lua"])
        assert.are_equal(#expected, #rebuilt, "rebuilt length")
        for i = 1, #expected do
            assert.are_equal(expected[i], rebuilt[i], "line " .. i)
        end
    end)

    -- MS6 -- LABEL HONESTY.
    --
    -- WAS: the block carried status="CURRENT_STATE_AFTER_PREVIOUS_ATTEMPT"
    --   while the body was a 7-of-40-line fragment covering one edit. Neither
    --   fact was wrong alone; together they told the reviewer "here is the
    --   current state" and then handed over a fragment -- which is precisely
    --   what made the reviewer trust an incomplete view.
    --
    -- NOW: the label is retained (correct for a revision) and the body is
    --   CUMULATIVE, so the label no longer over-promises.
    it("MS6: the current-state label backs a cumulative view", function()
        local cur = uniq(40)
        local kb = { ["a.lua"] = cur }
        local h = mk(kb, "a.lua", 1)
        cb.build_generate_system_context(h)

        -- Three successive edits, as in MS1.
        for k = 1, 3 do
            cur = ed(cur, k * 10, k)
            kb["a.lua"] = cur
            h.iteration = k + 1
        end

        local s = cb.build_generate_system_context(h)
        local tag = tag_of(s, "a.lua")
        local b = ext(s, "a.lua")

        -- [MS-DIFF-LABEL] The label now NAMES the body as a diff. MS6's original
        -- complaint was that a "current state" label sat over a fragment; the
        -- cumulative repair made the body bigger, but the label was still wrong
        -- in kind. It is now accurate in both respects.
        assert.is_truthy(tag:find("DIFF_FROM_LAST_SEEN_STATE", 1, true),
            "cumulative diff body must be labelled as a diff: " .. tag)
        -- ...and it is no longer contradicted by a fragment: every edit made
        -- across the whole session is represented.
        assert.are_equal(3, markers_visible(b, 3))
        assert.is_truthy(b:find("@@", 1, true), "body should still be a compact diff")
        -- And it is materially larger than the old 269-byte fragment.
        assert.is_truthy(#b > 500, "expected a cumulative view, got " .. #b .. " bytes")
    end)
end)
