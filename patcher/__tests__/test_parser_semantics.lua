
local patcher = require("patcher")

-- ============================================================================
-- CONTRACT SUITE FOR patcher.apply_patch (patcher/parser.lua)
--
-- Two blocks:
--   1. CONTRACT (must hold) -- every assertion here PASSES on current code.
--      These are the invariants the rest of the agent depends on: atomicity,
--      line-ending fidelity, trailing-newline fidelity, filename propagation.
--   2. DEFECT LEDGER -- asserts the CURRENT BROKEN output on purpose. When a
--      developer fixes the defect, that test FAILS, which forces them to delete
--      the ledger entry and promote the corrected expectation into CONTRACT.
--      The ledger is therefore self-updating: it can never go stale silently.
-- ============================================================================

-- Builds a well-formed SEARCH/REPLACE block.
local function block(search_text, replace_text)
    return table.concat({
        "<<<<<<< SEARCH",
        search_text,
        "=======",
        replace_text,
        ">>>>>>> REPLACE",
    }, "\n")
end

-- Builds a 20-line file of unique sentinels so that two edits far apart produce
-- two genuinely separate hunks (context windows never overlap).
local function sentinel_file()
    local lines = {}
    for i = 1, 20 do
        lines[i] = string.format("sentinel_%02d", i)
    end
    return table.concat(lines, "\n") .. "\n"
end

-- ===========================================================================
-- CONTRACT (must hold)
-- ===========================================================================
describe("CONTRACT (must hold)", function()

    describe("SUCCESS SHAPE", function()
        it("returns (true, new_content, changes_count, diff_str)", function()
            local ok, result, changes, diff_str =
                patcher.apply_patch("a\nb\nc\n", block("b", "B"))

            assert.is_true(ok)
            assert.are_equal("a\nB\nc\n", result)
            assert.are_equal(1, changes)
            assert.are_equal("string", type(diff_str))
        end)

        it("returns a non-empty diff_str on every success", function()
            local ok, _, _, diff_str = patcher.apply_patch("a\nb\nc\n", block("b", "B"))
            assert.is_true(ok)
            assert.is_truthy(#diff_str > 0)
        end)

        it("counts two sequential blocks as two changes and two hunks", function()
            local original = sentinel_file()
            local patch = block("sentinel_03", "SENTINEL_03") .. "\n"
                .. block("sentinel_18", "SENTINEL_18")

            local ok, result, changes, diff_str = patcher.apply_patch(original, patch)

            assert.is_true(ok)
            assert.are_equal(2, changes)
            local hunks = 0
            for line in (diff_str .. "\n"):gmatch("([^\n]*)\n") do
                if line:sub(1, 3) == "@@ " then hunks = hunks + 1 end
            end
            assert.are_equal(2, hunks)
            assert.is_truthy(result:find("SENTINEL_03", 1, true))
            assert.is_truthy(result:find("SENTINEL_18", 1, true))
        end)
    end)

    describe("INPUT VALIDATION", function()
        it("rejects nil content with 'No content provided'", function()
            local ok, msg = patcher.apply_patch(nil, block("a", "b"))
            assert.is_false(ok)
            assert.are_equal("No content provided", msg)
        end)

        it("rejects a response with no markers", function()
            local ok, msg = patcher.apply_patch("a\nb\n", "just some prose, no markers")
            assert.is_false(ok)
            assert.is_truthy(msg:find("No valid SEARCH/REPLACE blocks found", 1, true))
        end)

        it("rejects an empty SEARCH block", function()
            local ok, msg = patcher.apply_patch("a\nb\n", block("", "b"))
            assert.is_false(ok)
            assert.is_truthy(msg:find("SEARCH block is empty or whitespace-only", 1, true))
        end)

        it("rejects a whitespace-only SEARCH block", function()
            local ok, msg = patcher.apply_patch("a\nb\n", block("   ", "b"))
            assert.is_false(ok)
            assert.is_truthy(msg:find("SEARCH block is empty or whitespace-only", 1, true))
        end)

        it("rejects a SEARCH identical to its REPLACE", function()
            local ok, msg = patcher.apply_patch("a\nb\n", block("b", "b"))
            assert.is_false(ok)
            assert.is_truthy(msg:find("EXACTLY identical", 1, true))
        end)
    end)

    describe("ATOMICITY", function()
        it("aborts the whole patch when one block fails", function()
            local original = "aaa\nbbb\nccc\nddd"
            local patch = block("bbb", "BBB") .. "\n" .. block("zzz", "yyy")

            local ok, msg = patcher.apply_patch(original, patch)

            assert.is_false(ok)
            assert.is_truthy(msg:find("ATOMIC ABORT", 1, true))
            assert.is_nil(msg:find("BBB", 1, true))
        end)

        it("provably does NOT apply the good block (re-applying it succeeds)", function()
            local original = "aaa\nbbb\nccc\nddd"
            local good = block("bbb", "BBB")
            local patch = good .. "\n" .. block("zzz", "yyy")

            local ok = patcher.apply_patch(original, patch)
            assert.is_false(ok)

            -- The file must still be pristine: applying the SAME good block alone
            -- now must succeed and produce the expected content. If the aborted
            -- run had leaked the change, this second application would fail to
            -- find 'bbb' and the assertion below would break.
            local ok2, result2 = patcher.apply_patch(original, good)
            assert.is_true(ok2)
            assert.are_equal("aaa\nBBB\nccc\nddd", result2)
        end)
    end)

    describe("AMBIGUITY", function()
        it("refuses a non-unique match", function()
            local ok, msg = patcher.apply_patch("x\nx\n", block("x", "y"))
            assert.is_false(ok)
            assert.is_truthy(msg:find("AMBIGUOUS MATCH", 1, true))
        end)

        it("accepts the same block once enough context makes it unique", function()
            local original = "x\nx\n"
            local patch = block("x\nx", "y\ny")
            local ok, result = patcher.apply_patch(original, patch)
            assert.is_true(ok)
            assert.are_equal("y\ny\n", result)
        end)
    end)

    describe("LINE ENDINGS", function()
        it("preserves CRLF through a single-line edit", function()
            local ok, result = patcher.apply_patch("a\r\nb\r\nc\r\n", block("b", "B"))
            assert.is_true(ok)
            assert.are_equal("a\r\nB\r\nc\r\n", result)
        end)

        it("never lets an LF-only file gain CR characters", function()
            local ok, result = patcher.apply_patch("a\nb\nc\n", block("b", "B"))
            assert.is_true(ok)
            assert.are_equal("a\nB\nc\n", result)
            assert.is_nil(result:find("\r", 1, true))
        end)
    end)

    describe("TRAILING NEWLINE", function()
        it("is preserved when the original ended with a newline", function()
            local ok, result = patcher.apply_patch("a\nb\n", block("b", "B"))
            assert.is_true(ok)
            assert.are_equal("a\nB\n", result)
        end)

        it("stays absent when the original had none", function()
            local ok, result = patcher.apply_patch("a\nb", block("b", "B"))
            assert.is_true(ok)
            assert.are_equal("a\nB", result)
        end)
    end)

    -- [MS-DIFF-LABELS] These two CONTRACT tests used to assert that BOTH header
    -- lines carried the SAME label ('--- src/x.lua' over '+++ src/x.lua'). That
    -- is the defect D4 exists to remove: a reviewer reading identical headers
    -- cannot tell which side is before and which is after, and must infer the
    -- direction from the +/- glyphs alone.
    --
    -- The expectations below are UPDATED, not weakened: each still requires the
    -- supplied filename to reach the headers, and additionally requires the two
    -- labels to DIFFER -- a strictly stronger assertion than the original.
    describe("FILENAME PROPAGATION", function()
        -- Strips the +/- marker so the LABELS themselves are compared. Comparing
        -- the raw lines would pass trivially, since '--- x' and '+++ x' are
        -- different strings even when they name the same file.
        --
        -- NB the captures are bounded by an explicit '\n', NOT by '$': '.' never
        -- crosses a newline and '$' anchors to the END OF STRING, so
        -- '^%-%-%- (.*)$' returns nil for any diff longer than its header pair.
        local function labels(diff_str)
            local first, second = diff_str:match("^([^\n]*)\n([^\n]*)")
            local old_l = first and first:match("^%-%-%- (.*)$")
            local new_l = second and second:match("^%+%+%+ (.*)$")
            return old_l, new_l
        end

        it("uses the supplied filename in the diff headers", function()
            local _, _, _, diff_str = patcher.apply_patch("a\nb\n", block("b", "B"), "src/x.lua")
            assert.is_truthy(diff_str:find("src/x.lua", 1, true), "filename must reach the headers")
            local old_l, new_l = labels(diff_str)
            assert.is_truthy(old_l:find("src/x.lua", 1, true), "old label names the file: " .. tostring(old_l))
            assert.is_truthy(new_l:find("src/x.lua", 1, true), "new label names the file: " .. tostring(new_l))
            -- ...and the two sides are distinguishable.
            assert.are_not_equal(old_l, new_l, "old and new labels must differ")
        end)

        it("falls back to 'file' when no filename is supplied", function()
            local _, _, _, diff_str = patcher.apply_patch("a\nb\n", block("b", "B"))
            local old_l, new_l = labels(diff_str)
            assert.is_truthy(old_l:find("file", 1, true), "old label falls back to 'file': " .. tostring(old_l))
            assert.is_truthy(new_l:find("file", 1, true), "new label falls back to 'file': " .. tostring(new_l))
            assert.are_not_equal(old_l, new_l, "old and new labels must differ")
        end)
    end)
end)

-- ===========================================================================
-- DEFECT LEDGER (fails when the defect is fixed)
-- ===========================================================================
describe("DEFECT LEDGER (fails when the defect is fixed)", function()

    -- [MS-BLANK-REPLACE] RETIRED DEFECT D6 -- blank lines inside a REPLACE block
    -- are now PRESERVED.
    --
    -- This entry used to be a defect ledger: it asserted the BROKEN output on
    -- purpose ('a\nX\nY\nc\n'), so that repairing the defect would make it fail
    -- and force the corrected expectation upward. Its own comment instructed:
    -- "WHEN THIS TEST FAILS: the defect has been FIXED." It has now failed, so
    -- the ledger entry is retired and the CORRECTED expectation is asserted.
    --
    -- CAUSE OF THE OLD DEFECT: patcher/parser.lua applied
    -- matcher.strip_all_empty to BOTH sides of every block. Stripping the SEARCH
    -- side is defensible (blank lines are unreliable anchors and the matcher
    -- already skips them), but stripping the REPLACE side turned an intentional
    -- blank line into a deletion. A worker that emitted a function with a blank
    -- line between its statements produced a file with those lines removed.
    --
    -- FIX: the stripped form is still used to LOCATE the span and for the
    -- SEARCH==REPLACE identity check; a raw clone (matcher.clone_lines) is what
    -- all three splice paths insert.
    it("CONTRACT: blank lines inside a REPLACE block survive to disk", function()
        local original = "a\nb\nc\n"
        local patch = table.concat({
            "<<<<<<< SEARCH",
            "b",
            "=======",
            "X",
            "",
            "Y",
            ">>>>>>> REPLACE",
        }, "\n")

        local ok, result = patcher.apply_patch(original, patch)

        assert.is_true(ok)
        -- The blank line the model asked for is honoured, not destroyed.
        assert.are_equal("a\nX\n\nY\nc\n", result)
    end)

    it("CONTRACT: blank lines survive in the pure-Lua fallback splice path", function()
        -- Guards the OTHER splice paths. parser.lua has three: the patcher_core
        -- C-extension path, the pure-Lua find_all_matches_skip_empty path, and
        -- the normalized fallback. A fix applied to only one would leave the
        -- others silently dropping content, so each is exercised here.
        -- Indentation mismatch forces the normalized fallback path.
        local original = "a\nb\nc\n"
        local patch = table.concat({
            "<<<<<<< SEARCH",
            "  b  ",
            "=======",
            "X",
            "",
            "Y",
            ">>>>>>> REPLACE",
        }, "\n")

        local ok, result = patcher.apply_patch(original, patch)

        assert.is_true(ok)
        assert.are_equal("a\nX\n\nY\nc\n", result)
    end)

    it("CONTRACT: a multi-line REPLACE block keeps interior blank lines", function()
        local original = "header\nbody\nfooter\n"
        local patch = table.concat({
            "<<<<<<< SEARCH",
            "body",
            "=======",
            "first",
            "",
            "second",
            "",
            "third",
            ">>>>>>> REPLACE",
        }, "\n")

        local ok, result = patcher.apply_patch(original, patch)

        assert.is_true(ok)
        assert.are_equal("header\nfirst\n\nsecond\n\nthird\nfooter\n", result)
    end)
end)