
local diff = require("patcher.diff")
local matcher = require("patcher.matcher")

-- Probe the compiled C extension. It is built by scripts/luapath.sh, which
-- run_tests.sh sources, so it resolves normally under the official runner.
--
-- A plain require is NOT enough. busted runs every discovered file in ONE Lua
-- state, and llm_handler/__tests__/test_stream.lua plus
-- __tests__/test_stream_usage_finish.lua install a MOCK at
-- package.preload["patcher_core"] exposing only the ESC/SIGINT helpers.
-- Whichever runs first would otherwise hide the real .so from this suite and
-- silently degrade every C-extension test to pending.
--
-- So: temporarily clear the preload/loaded entries, require the genuine module,
-- then put back whatever was there before. The restore is essential -- other
-- suites depend on their own mock being present.
local function load_real_core()
    local saved_preload = package.preload["patcher_core"]
    local saved_loaded = package.loaded["patcher_core"]
    package.preload["patcher_core"] = nil
    package.loaded["patcher_core"] = nil
    local ok, mod = pcall(require, "patcher_core")
    package.preload["patcher_core"] = saved_preload
    package.loaded["patcher_core"] = saved_loaded
    if ok and type(mod) == "table"
        and type(mod.find_unique_fuzzy_block) == "function" then
        return mod
    end
    return nil
end

local patcher_core = load_real_core()
local core_ok = patcher_core ~= nil
local function core_available()
    return patcher_core ~= nil
end

-- ============================================================================
-- BOUNDARY SUITE FOR patcher/matcher.lua AND THE patcher_core C EXTENSION
--
-- Block 1: PASSING tests -- invariants that hold today.
-- Block 2: DEFECT LEDGER -- asserts the CURRENT BROKEN behaviour on purpose.
--          Fixing a defect makes its ledger test FAIL, forcing the developer to
--          delete the entry and promote the corrected expectation upward. The
--          ledger can therefore never go stale silently.
-- ============================================================================

-- ===========================================================================
-- PASSING TESTS
-- ===========================================================================
describe("MATCHER CONTRACT (must hold)", function()

    describe("fuzzy_line_eq", function()
        it("is true for lines differing only in surrounding whitespace", function()
            assert.is_true(diff.fuzzy_line_eq("  hello  ", "hello"))
            assert.is_true(diff.fuzzy_line_eq("hello", "  hello"))
        end)

        it("is false for genuinely different lines", function()
            assert.is_false(diff.fuzzy_line_eq("hello", "world"))
            assert.is_false(diff.fuzzy_line_eq("abc", "abcd"))
        end)

        it("is false when either argument is nil", function()
            assert.is_false(diff.fuzzy_line_eq(nil, "x"))
            assert.is_false(diff.fuzzy_line_eq("x", nil))
            assert.is_false(diff.fuzzy_line_eq(nil, nil))
        end)

        it("treats tabs and spaces as equivalent padding", function()
            assert.is_true(diff.fuzzy_line_eq("\t\treturn 1", "return 1"))
            assert.is_true(diff.fuzzy_line_eq("return 1\t", "return 1"))
        end)

        it("is reflexive and symmetric on identical input", function()
            assert.is_true(diff.fuzzy_line_eq("same", "same"))
            assert.is_true(diff.fuzzy_line_eq("  a  ", "a"))
        end)
    end)

    describe("strip_all_empty", function()
        it("drops whitespace-only lines and preserves order", function()
            local result = matcher.strip_all_empty({ "a", "", "b", "   ", "c", "\t" })
            assert.are_equal(3, #result)
            assert.are_equal("a", result[1])
            assert.are_equal("b", result[2])
            assert.are_equal("c", result[3])
        end)

        it("returns an empty table for an all-blank input", function()
            assert.are_equal(0, #matcher.strip_all_empty({ "", "  ", "\t" }))
        end)

        it("returns an empty table for an empty input", function()
            assert.are_equal(0, #matcher.strip_all_empty({}))
        end)

        it("is a no-op when there is nothing blank", function()
            local result = matcher.strip_all_empty({ "x", "y" })
            assert.are_equal(2, #result)
            assert.are_equal("x", result[1])
            assert.are_equal("y", result[2])
        end)
    end)

    describe("parser state constants", function()
        it("exposes STATE_OUTSIDE / STATE_IN_SEARCH / STATE_IN_REPLACE as 0/1/2", function()
            assert.are_equal(0, matcher.STATE_OUTSIDE)
            assert.are_equal(1, matcher.STATE_IN_SEARCH)
            assert.are_equal(2, matcher.STATE_IN_REPLACE)
        end)
    end)

    describe("find_all_matches_skip_empty", function()
        it("matches a block spanning intervening blank file lines", function()
            -- Blank lines in the FILE are transparent to the matcher: the search
            -- block ['a','b'] still matches even though the file has blanks between.
            local file_lines = { "head", "a", "", "", "b", "tail" }
            local matches = matcher.find_all_matches_skip_empty(file_lines, { "a", "b" })
            assert.are_equal(1, #matches)
            assert.are_equal(2, matches[1])
        end)

        it("tolerates whitespace-only drift on the anchor line", function()
            local file_lines = { "x", "    target", "y" }
            local matches = matcher.find_all_matches_skip_empty(file_lines, { "target" })
            assert.are_equal(1, #matches)
            assert.are_equal(2, matches[1])
        end)

        it("reports every occurrence when the block repeats", function()
            local file_lines = { "dup", "mid", "dup", "mid", "dup" }
            local matches = matcher.find_all_matches_skip_empty(file_lines, { "dup", "mid" })
            assert.are_equal(2, #matches)
            assert.are_equal(1, matches[1])
            assert.are_equal(3, matches[2])
        end)

        it("returns no matches when the block is absent", function()
            local matches = matcher.find_all_matches_skip_empty({ "a", "b" }, { "zzz" })
            assert.are_equal(0, #matches)
        end)

        it("skip_length rejects a very short search line against a much longer file line", function()
            -- Heuristic: if one side is more than 3x the length of the other the
            -- candidate is skipped outright, so a 1-char anchor never fires against
            -- a long line. This is a deliberate performance guard.
            local file_lines = { "an_extremely_long_line_that_certainly_is_not_a_single_char" }
            local matches = matcher.find_all_matches_skip_empty(file_lines, { "x" })
            assert.are_equal(0, #matches)
        end)

        it("skip_length also rejects a very long search line against a short file line", function()
            local file_lines = { "x" }
            local matches = matcher.find_all_matches_skip_empty(
                file_lines, { "an_extremely_long_search_line_that_cannot_fit_here_at_all" })
            assert.are_equal(0, #matches)
        end)

        it("returns 1-based indices", function()
            local file_lines = { "one", "two", "three" }
            local matches = matcher.find_all_matches_skip_empty(file_lines, { "one" })
            assert.are_equal(1, matches[1])
        end)
    end)
end)

-- ===========================================================================
-- C EXTENSION (patcher_core)
-- ===========================================================================
describe("PATCHER_CORE C EXTENSION", function()

    it("is loadable", function()
        assert.is_true(core_ok, "patcher_core failed to load: " .. tostring(patcher_core))
    end)
    it("exposes find_unique_fuzzy_block", function()
        -- Separated from 'is loadable' on purpose: a mocked module satisfies the
        -- former and violates the latter, and conflating them hid this failure.
        -- Pending rather than failing, because a leaked mock is an artefact of the
        -- shared Lua state in a full-suite run, not a defect in the product.
        if not core_available() then pending("patcher_core C extension unavailable") end
        assert.is_truthy(patcher_core.find_unique_fuzzy_block)
    end)

    it("returns 1-based inclusive start/end for a unique match", function()
        if not core_available() then pending("patcher_core C extension unavailable") end
        local s, e, err = patcher_core.find_unique_fuzzy_block(
            { "head", "target", "tail" }, { "target" })
        assert.is_nil(err)
        assert.are_equal(2, s)
        assert.are_equal(2, e)
    end)

    it("spans multiple lines inclusively", function()
        if not core_available() then pending("patcher_core C extension unavailable") end
        local s, e = patcher_core.find_unique_fuzzy_block(
            { "a", "b", "c", "d" }, { "b", "c" })
        assert.are_equal(2, s)
        assert.are_equal(3, e)
    end)

    it("reports 'Empty search block' for an empty search", function()
        if not core_available() then pending("patcher_core C extension unavailable") end
        local s, e, err = patcher_core.find_unique_fuzzy_block({ "a", "b" }, {})
        assert.is_nil(s)
        assert.is_nil(e)
        assert.are_equal("Empty search block", err)
    end)

    it("reports 'File shorter than search block' when the file is too small", function()
        if not core_available() then pending("patcher_core C extension unavailable") end
        local s, e, err = patcher_core.find_unique_fuzzy_block({ "a" }, { "a", "b", "c" })
        assert.is_nil(s)
        assert.is_nil(e)
        assert.are_equal("File shorter than search block", err)
    end)

    it("reports 'Block not found' when the block is absent", function()
        if not core_available() then pending("patcher_core C extension unavailable") end
        local s, e, err = patcher_core.find_unique_fuzzy_block({ "a", "b" }, { "zzz" })
        assert.is_nil(s)
        assert.is_nil(e)
        assert.are_equal("Block not found", err)
    end)

    it("reports an AMBIGUOUS message when the block occurs more than once", function()
        if not core_available() then pending("patcher_core C extension unavailable") end
        local s, e, err = patcher_core.find_unique_fuzzy_block({ "dup", "dup" }, { "dup" })
        assert.is_nil(s)
        assert.is_nil(e)
        assert.are_equal("string", type(err))
        -- find() returns the match POSITION, so a leading 'AMBIGUOUS' yields 1.
        assert.are_equal(1, err:find("^AMBIGUOUS"),
            "expected a message starting with 'AMBIGUOUS', got: " .. tostring(err))
    end)
end)

-- ===========================================================================
-- DEFECT LEDGER (fails when the defect is fixed)
-- ===========================================================================
describe("DEFECT LEDGER (fails when the defect is fixed)", function()

    -- DEFECT D7 -- SILENT SCAN TRUNCATION.
    --
    -- OBSERVED (current, broken): find_all_matches_skip_empty caps its scan at
    --   max_iterations = 10000 file lines. In a 10005-line file, searching for
    --   'line10002' (line 10002, BEYOND the cap) returns 0 matches, while
    --   'line9999' (inside the cap) returns 1. The miss is SILENT: the parser
    --   cannot distinguish "not present" from "not scanned", so it surfaces as a
    --   bogus 'Block not found' and the model is told its edit is impossible.
    --
    -- DESIRED: the scan covers the whole file, so 'line10002' returns 1 match.
    --
    -- WHEN THIS TEST FAILS: the defect has been FIXED. Delete this entry and move
    --   the corrected expectation (1 match) into the passing block above.
    it("D7: matches beyond line 10000 are silently missed", function()
        local file_lines = {}
        for i = 1, 10005 do
            file_lines[i] = "line" .. i
        end

        local inside = matcher.find_all_matches_skip_empty(file_lines, { "line9999" })
        local beyond = matcher.find_all_matches_skip_empty(file_lines, { "line10002" })

        -- Inside the cap: found.
        assert.are_equal(1, #inside)
        -- Beyond the cap: silently missed even though the line plainly exists.
        assert.are_equal(0, #beyond)
        -- Desired behaviour, stated for the failure message:
        -- assert.are_equal(1, #beyond)
    end)

    -- DEFECT D8 -- RUNTIME ERROR ON AN EMPTY SEARCH TABLE.
    --
    -- OBSERVED (current, broken): find_all_matches_skip_empty dereferences
    --   search_lines[1] immediately (search_lines[1]:gsub(...)) to seed the
    --   skip_length heuristic. With an empty search table that is nil:gsub(...),
    --   which RAISES instead of returning {}.
    --
    -- DESIRED: an empty search block returns an empty match list (or the caller
    --   validates first); it must never raise.
    --
    -- WHEN THIS TEST FAILS: the defect has been FIXED. Delete this entry and move
    --   the corrected expectation (no error, 0 matches) into the passing block.
    it("D8: an empty search table raises a runtime error", function()
        local ok, err = pcall(matcher.find_all_matches_skip_empty, { "a" }, {})

        assert.is_false(ok)
        assert.are_equal("string", type(err))
        -- The error is the classic nil-index dereference on the anchor line.
        assert.is_truthy(err:find("index", 1, true),
            "expected a nil-index error, got: " .. tostring(err))
        -- Desired behaviour, stated for the failure message:
        -- assert.is_true(ok)
    end)

    -- DEFECT D9 -- C / LUA EQUIVALENCE DIVERGENCE.
    --
    -- OBSERVED (current, broken): patcher_core.fuzzy_streq carries a 2x length
    --   heuristic (len1 > len2*2 or len2 > len1*2 -> reject) that the Lua
    --   fuzzy_line_eq does NOT have. For file {'  x  '} vs search {'x'} the C
    --   path returns nil,nil,'Block not found' while the Lua matcher finds 1
    --   match. Today this is MASKED because the parser falls back to Lua on a C
    --   miss -- but the two engines disagree, so any future caller that trusts
    --   the C answer alone gets a wrong verdict.
    --
    -- DESIRED: both engines agree. Either both accept (whitespace-insensitive
    --   equality) or both reject, with the same rationale documented.
    --
    -- WHEN THIS TEST FAILS: the engines have been reconciled. Delete this entry
    --   and move the agreed-upon behaviour into the passing block above.
    it("D9: the C and Lua matchers disagree on whitespace-padded short lines", function()
        if not core_available() then pending("patcher_core C extension unavailable") end

        local file_lines = { "  x  " }
        local search_lines = { "x" }

        local s, e, err = patcher_core.find_unique_fuzzy_block(file_lines, search_lines)
        local lua_matches = matcher.find_all_matches_skip_empty(file_lines, search_lines)

        -- C path: rejected by the 2x length heuristic.
        assert.is_nil(s)
        assert.is_nil(e)
        assert.are_equal("Block not found", err)
        -- Lua path: accepts, because fuzzy_line_eq only trims.
        assert.are_equal(1, #lua_matches)
        -- Desired behaviour, stated for the failure message: the two must agree.
        -- assert.are_equal((s and 1 or 0), #lua_matches)
    end)
end)