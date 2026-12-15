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