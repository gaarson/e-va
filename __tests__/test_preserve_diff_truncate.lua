-- Busted: diff-aware truncation keeps a unified diff readable and bounded.
-- Mirrors __tests__/test_utils_utf8_truncate.lua (root __tests__ dir, require("utils")).
local utils = require("utils")
local strings = require("utils.strings")

local HEADER = "--- UNIFIED DIFF ---"

-- Builds a realistic tool result: prose, blank line, diff header, diff body.
local function build(head_text, diff_body)
    return head_text .. "\n\n" .. HEADER .. "\n" .. diff_body
end

-- Builds a multi-hunk unified diff of roughly `hunks` * 41 lines.
local function build_big_diff(hunks)
    local parts = {}
    for i = 1, hunks do
        parts[#parts + 1] = string.format("@@ -%d,20 +%d,20 @@ MARKER_HUNK_%03d\n", i * 100, i * 100, i)
        for j = 1, 20 do
            parts[#parts + 1] = string.format("-old line %d of hunk %d padding padding\n", j, i)
        end
        for j = 1, 20 do
            parts[#parts + 1] = string.format("+new line %d of hunk %d padding padding\n", j, i)
        end
    end
    return table.concat(parts)
end

describe("preserve_diff_truncate", function()

    describe("PASSTHROUGH", function()
        it("returns content shorter than max_len unchanged", function()
            local s = "short result\nno diff here"
            assert.equals(s, utils.preserve_diff_truncate(s, 1000))
        end)
        it("returns content exactly at max_len unchanged", function()
            local s = string.rep("x", 50)
            assert.equals(s, utils.preserve_diff_truncate(s, 50))
        end)
        it("passes numbers through untouched", function()
            assert.equals(42, utils.preserve_diff_truncate(42, 10))
        end)
        it("passes nil through untouched", function()
            assert.is_nil(utils.preserve_diff_truncate(nil, 10))
        end)
        it("passes tables through untouched", function()
            local t = { a = 1 }
            assert.equals(t, utils.preserve_diff_truncate(t, 10))
        end)
    end)

    describe("NO DIFF SECTION", function()
        it("falls back to plain head truncation with the truncated marker", function()
            local s = string.rep("abcdefghij", 20) -- 200 chars, no diff
            local r = utils.preserve_diff_truncate(s, 40)
            assert.is_true(r:find("...[truncated]", 1, true) ~= nil, "expected truncated marker")
            assert.is_true(#r < #s, "result must be shorter than the input")
        end)
        it("does not emit a diff-policy notice when there is no diff", function()
            local r = utils.preserve_diff_truncate(string.rep("q", 300), 40)
            assert.is_nil(r:find("DIFF CUT BY POLICY", 1, true))
            assert.is_nil(r:find("shown IN FULL on purpose", 1, true))
        end)
    end)

    describe("DIFF PRESERVATION", function()
        it("ends with the diff body byte-intact", function()
            local diff_body = "@@ -1,3 +1,3 @@\n-a\n-b\n+c\n"
            local s = build("[SUCCESS]: Applied 1 patch block(s) to demo.lua.", diff_body)
            local r = utils.preserve_diff_truncate(s, 120)
            assert.equals(diff_body, r:sub(-#diff_body))
        end)
        it("keeps every hunk line of a small diff", function()
            local diff_body = build_big_diff(2)
            local s = build("some prose", diff_body)
            local r = utils.preserve_diff_truncate(s, 500)
            assert.equals(diff_body, r:sub(-#diff_body))
        end)
    end)

    describe("SEPARATOR GUARANTEE (regression: header glued onto notice)", function()
        it("never glues the header onto the closing bracket of a notice", function()
            local s = "[SUCCESS]: Applied 1 patch block(s) to demo.lua.\n\n"
                .. HEADER .. "\n@@ -1,2 +1,2 @@\n-a\n+b"
            local r = utils.preserve_diff_truncate(s, 40)
            assert.is_nil(r:find("]--- UNIFIED DIFF ---", 1, true),
                "header must not be glued to a notice bracket")
            assert.is_not_nil(r:find("\n--- UNIFIED DIFF ---", 1, true),
                "header must sit on its own line")
        end)
        it("holds for the 'surrounding text truncated' notice path", function()
            local head = string.rep("long prose line ", 20) -- 320 chars, forces the prose notice
            local diff_body = "@@ -1,2 +1,2 @@\n-a\n+b\n"
            -- max_len must be tight enough that the prose actually gets trimmed: with a loose cap
            -- the whole input fits underneath it and no notice is emitted at all.
            local r = utils.preserve_diff_truncate(build(head, diff_body), 200)
            assert.is_not_nil(r:find("surrounding text truncated", 1, true),
                "expected the prose notice to fire")
            assert.is_nil(r:find("]--- UNIFIED DIFF ---", 1, true))
            assert.is_not_nil(r:find("\n--- UNIFIED DIFF ---", 1, true))
        end)
        it("holds when the NOTE fires with an empty head", function()
            local diff_body = string.rep("-removed line with some length to it\n", 6)
            -- A LEADING newline makes split_off_diff return an EMPTY head, so the only prose left
            -- is the NOTE itself -- the case most likely to glue the header onto a closing bracket.
            local r = utils.preserve_diff_truncate("\n" .. HEADER .. "\n" .. diff_body, 100)
            assert.is_not_nil(r:find("shown IN FULL on purpose", 1, true),
                "expected the NOTE to fire")
            assert.is_nil(r:find("]--- UNIFIED DIFF ---", 1, true))
            assert.is_not_nil(r:find("\n--- UNIFIED DIFF ---", 1, true))
            assert.equals(diff_body, r:sub(-#diff_body))
        end)
        it("holds when the NOTE fires with a short head", function()
            local diff_body = build_big_diff(2)
            local r = utils.preserve_diff_truncate(build("OK", diff_body), 300)
            assert.is_nil(r:find("]--- UNIFIED DIFF ---", 1, true))
            assert.is_not_nil(r:find("\n--- UNIFIED DIFF ---", 1, true))
        end)
    end)

    describe("ABSOLUTE CEILING (regression: unbounded diff injection)", function()
        it("cuts a huge diff at a hunk boundary and announces it", function()
            local diff_body = build_big_diff(30)
            local s = build("prose", diff_body)
            local r = utils.preserve_diff_truncate(s, 500)

            assert.is_not_nil(r:find("DIFF CUT BY POLICY", 1, true),
                "expected the policy-cut notice")
            assert.is_not_nil(r:find("MARKER_HUNK_001", 1, true),
                "the first hunk must survive")
            assert.is_nil(r:find("MARKER_HUNK_030", 1, true),
                "the tail hunks must be dropped")
            assert.is_true(#r < math.floor(#s / 2),
                "result must be far smaller than the input")
        end)
        it("never cuts mid-line: the kept part ends on a newline", function()
            local diff_body = build_big_diff(30)
            local r = utils.preserve_diff_truncate(build("prose", diff_body), 500)
            -- Slice by plain index rather than a pattern: the prose notice and the header both
            -- precede the kept diff, so a capture group would swallow them too.
            local hdr_at = r:find("\n" .. HEADER .. "\n", 1, true)
            local cut_at = r:find("\n...[DIFF CUT BY POLICY", 1, true)
            assert.is_not_nil(hdr_at, "expected the diff header in the result")
            assert.is_not_nil(cut_at, "expected the policy-cut notice in the result")
            local kept = r:sub(hdr_at + #HEADER + 2, cut_at - 1)
            assert.equals(diff_body:sub(1, #kept), kept,
                "the kept part must be a verbatim prefix of the diff")
            assert.equals("\n", kept:sub(-1), "the cut must land on a line boundary")
        end)
        it("leaves a diff clearly under the ceiling untouched", function()
            local diff_body = build_big_diff(3)
            local s = build("prose", diff_body)
            local r = utils.preserve_diff_truncate(s, 500)
            assert.is_nil(r:find("DIFF CUT BY POLICY", 1, true),
                "a small diff must never be policy-cut")
            assert.equals(diff_body, r:sub(-#diff_body))
        end)
    end)
end)

describe("split_off_diff", function()
    it("returns (s, nil) when there is no diff header", function()
        local s = "just some output"
        local head, diff = strings.split_off_diff(s)
        assert.equals(s, head)
        assert.is_nil(diff)
    end)
    it("returns ('', remainder) when the content starts with the header", function()
        local remainder = "@@ -1,1 +1,1 @@\n-a\n+b\n"
        local head, diff = strings.split_off_diff(HEADER .. "\n" .. remainder)
        assert.equals("", head)
        -- This branch slices from #HEADER + 1, so the newline that FOLLOWED the header stays in
        -- the remainder. Only the mid-content branch drops a newline (the one before the header).
        assert.equals("\n" .. remainder, diff)
    end)
    it("splits normal content, dropping the newline before the header", function()
        local diff_body = "@@ -1,2 +1,2 @@\n-a\n+b\n"
        local head, diff = strings.split_off_diff(build("HEAD", diff_body))
        assert.equals("HEAD\n", head)
        -- The diff section INCLUDES the header line itself. That is precisely why the separator
        -- fix in preserve_diff_truncate is needed: the header arrives from 'diff', never from
        -- the prose side, so the prose must end with a newline for it to stay on its own line.
        assert.equals(HEADER .. "\n" .. diff_body, diff)
    end)
    it("passes non-strings through with a nil diff", function()
        local head, diff = strings.split_off_diff(7)
        assert.equals(7, head)
        assert.is_nil(diff)
    end)
end)