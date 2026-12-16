
local utils = require("utils")
local patcher = require("patcher")

-- ============================================================================
-- END-TO-END INTEGRATION: PATCH PIPELINE -> REVIEWER-FACING RENDERING
--
-- Unlike the unit suites, this file exercises the REAL tool closure from
-- tools/patch.lua, driven through a minimal fake ctx, so the assertions cover the
-- text the reviewer/model actually reads: '[SUCCESS]: Applied N patch block(s)',
-- the '--- UNIFIED DIFF ---' section, and the '[PATCH FAILED]' debug block.
--
-- WHY A THROWAWAY PROJECT_ROOT
-- On success tools/patch.lua calls utils.write_file(full_path, new_content), i.e.
-- it really touches the filesystem. Pointing PROJECT_ROOT at '.' would risk
-- writing into the repository, so every test runs against a scratch directory
-- under /tmp that is created before the suite and removed after it. The file is
-- also materialised on disk so the tool's write succeeds for the right reason.
--
-- WHY THE '[NO DIFF PRODUCED]' BRANCH IS TESTED AS A DISJUNCTION
-- That branch fires only when apply_patch returns ok=true with diff_str == "".
-- apply_patch reaches ok=true only when changes_count > 0, and in that case the
-- two line lists demonstrably differ, so generate_unified_diff always returns a
-- non-empty string. The branch is therefore DEFENSIVE and unreachable through the
-- public API; there is no seam to inject an empty diff without modifying
-- production code (out of scope). What IS testable, and what is asserted below,
-- is the invariant that makes the branch safe: a successful patch always renders
-- EITHER a real diff section OR the explicit reviewer warning -- never silence.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Scratch workspace
-- ---------------------------------------------------------------------------
local SCRATCH = string.format("/tmp/e-va-diff-it-%d-%d", os.time(), math.random(1000000))

local function scratch_reset()
    os.execute(string.format("rm -rf %s && mkdir -p %s", SCRATCH, SCRATCH))
end

local function scratch_write(rel, content)
    local fh = assert(io.open(SCRATCH .. "/" .. rel, "w"))
    fh:write(content)
    fh:close()
end

-- ---------------------------------------------------------------------------
-- Fake ctx: only the surface tools/patch.lua actually touches.
-- ---------------------------------------------------------------------------
local function make_ctx(files)
    local ctx = {
        knowledge_base = {},
        file_states = {},
        config = { PROJECT_ROOT = SCRATCH, CREATE_BACKUPS = false },
    }
    for rel, content in pairs(files or {}) do
        ctx.knowledge_base[rel] = content
        ctx.file_states[rel] = "READ"
    end
    function ctx:add_file(rel, content) self.knowledge_base[rel] = content end
    function ctx:add_tool_output() end
    function ctx:mark_file_mutated() end
    function ctx:squash_last_mutation() end
    return ctx
end

-- Captures the exec closure AND the manifest by standing in for the tool registry.
-- register() is invoked as register(name, desc, usage, exec_fn, docs, manifest), so
-- the manifest arrives in the varargs tail and is picked out by type.
local function patch_tool()
    local captured_fn, captured_manifest = nil, nil
    local registry = {
        register = function(name, ...)
            if name ~= "patch" then return end
            -- Signature is register(name, desc, usage, exec_fn, docs, manifest), so
            -- positional indices shift if the signature ever grows. Select by TYPE
            -- instead: the exec closure is the only function, and the manifest is the
            -- LAST table (the 'ms' policy table precedes it).
            local args = { ... }
            for i = 1, #args do
                if type(args[i]) == "function" then captured_fn = args[i] end
            end
            for i = #args, 1, -1 do
                if type(args[i]) == "table" then captured_manifest = args[i]; break end
            end
        end,
    }
    require("tools.patch").register(registry)
    assert.is_truthy(captured_fn, "tools/patch.lua did not register an exec function")
    return captured_fn, captured_manifest
end

-- Builds a SEARCH/REPLACE block.
local function block(search_text, replace_text)
    return table.concat({
        "<<<<<<< SEARCH",
        search_text,
        "=======",
        replace_text,
        ">>>>>>> REPLACE",
    }, "\n")
end

-- Splits text into lines.
local function to_lines(text)
    local out = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        out[#out + 1] = line
    end
    if #out > 0 and out[#out] == "" then table.remove(out) end
    return out
end

-- Extracts the diff body that follows the '--- UNIFIED DIFF ---' banner.
local function diff_section(rendered)
    local banner = "--- UNIFIED DIFF ---\n"
    local idx = rendered:find(banner, 1, true)
    if not idx then return nil end
    return rendered:sub(idx + #banner)
end

-- Replays a unified diff against old_lines, rebuilding the new file.
-- The '--- '/'+++ ' pair is stripped POSITIONALLY (indices 1 and 2): a deleted
-- line whose content begins with '-- ' renders as '--- ...' and would be
-- misdetected by sniffing. table.remove needs an explicit index, since calling it
-- without one drops the LAST element.
local function replay(old_lines, diff_str)
    local body = {}
    for line in (diff_str .. "\n"):gmatch("([^\n]*)\n") do
        body[#body + 1] = line
    end
    if #body >= 2 and body[1]:sub(1, 4) == "--- " and body[2]:sub(1, 4) == "+++ " then
        table.remove(body, 1)
        table.remove(body, 1)
    end

    local out = {}
    local ptr = 1
    local function copy_gap(until_index)
        while ptr < until_index do
            out[#out + 1] = old_lines[ptr]
            ptr = ptr + 1
        end
    end
    for _, line in ipairs(body) do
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

-- ===========================================================================
-- SUITE
-- ===========================================================================
describe("PATCH PIPELINE INTEGRATION", function()

    local exec, manifest
    before_each(function()
        scratch_reset()
        exec, manifest = patch_tool()
    end)

    after_each(function()
        os.execute("rm -rf " .. SCRATCH)
    end)

    -- -------------------------------------------------------------------------
    describe("SUCCESS RENDERING", function()
        it("renders '[SUCCESS]: Applied N patch block(s)' and a replayable diff", function()
            local original = "alpha\nbeta\ngamma\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("beta", "BETA"), ctx, "tester")

            assert.are_equal("string", type(res.output))
            assert.are_equal("MUTATION_SUCCESS", res.signal)
            assert.is_truthy(res.output:find("[SUCCESS]: Applied 1 patch block(s)", 1, true))

            -- The diff section must exist and must replay back to the new file.
            local body = diff_section(res.output)
            assert.is_truthy(body, "success must render a '--- UNIFIED DIFF ---' section")

            local rebuilt = replay(to_lines(original), body)
            local expected = to_lines(ctx.knowledge_base["demo.lua"])
            assert.are_equal(#expected, #rebuilt, "rebuilt length")
            for i = 1, #expected do
                assert.are_equal(expected[i], rebuilt[i], "line " .. i)
            end
        end)

        it("writes the patched content to disk and updates the knowledge base", function()
            local original = "alpha\nbeta\ngamma\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("beta", "BETA"), ctx, "tester")

            assert.are_equal("MUTATION_SUCCESS", res.signal)
            assert.are_equal("alpha\nBETA\ngamma\n", ctx.knowledge_base["demo.lua"])
            assert.are_equal("MODIFIED", ctx.file_states["demo.lua"])

            local fh = assert(io.open(SCRATCH .. "/demo.lua", "r"))
            local on_disk = fh:read("a")
            fh:close()
            assert.are_equal("alpha\nBETA\ngamma\n", on_disk)
        end)

        -- [MS-DIFF-LABELS] Updated for distinct old/new labels (defect D4). The
        -- original asserted the SAME label on both header lines, which left the
        -- reviewer unable to tell which side was before and which after. The
        -- filename is still required on both sides, and the labels must differ.
        it("names the file in the diff headers", function()
            local original = "alpha\nbeta\ngamma\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("beta", "BETA"), ctx, "tester")

            assert.is_truthy(res.output:find("demo.lua", 1, true), "filename must reach the headers")
            -- The header pair sits UNDER the '--- UNIFIED DIFF ---' sentinel, not
            -- at position 1, so anchor on the sentinel. Matching a bare
            -- '%-%-%- (...)' anywhere would grab the sentinel itself and report
            -- 'UNIFIED DIFF ---' as the old label.
            local st = res.output:find("--- UNIFIED DIFF ---", 1, true)
            assert.is_truthy(st, "output must carry a unified diff section")
            local l1, l2 = res.output:sub(st):match("^%-%-%- UNIFIED DIFF %-%-%-\n([^\n]*)\n([^\n]*)")
            local old_l = l1 and l1:match("^%-%-%- (.*)$")
            local new_l = l2 and l2:match("^%+%+%+ (.*)$")
            assert.is_truthy(old_l and old_l:find("demo.lua", 1, true), "old label names the file: " .. tostring(old_l))
            assert.is_truthy(new_l and new_l:find("demo.lua", 1, true), "new label names the file: " .. tostring(new_l))
            assert.are_not_equal(old_l, new_l, "old and new labels must differ")
        end)

        it("counts two blocks and emits two hunks", function()
            local original = "s01\ns02\ns03\ns04\ns05\ns06\ns07\ns08\ns09\ns10\n"
                .. "s11\ns12\ns13\ns14\ns15\ns16\ns17\ns18\ns19\ns20\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local patch = block("s03", "S03") .. "\n" .. block("s18", "S18")
            local res = exec("demo.lua\n" .. patch, ctx, "tester")

            assert.is_truthy(res.output:find("[SUCCESS]: Applied 2 patch block(s)", 1, true))
            local body = diff_section(res.output)
            assert.is_truthy(body)
            local hunks = 0
            for line in (body .. "\n"):gmatch("([^\n]*)\n") do
                if line:sub(1, 3) == "@@ " then hunks = hunks + 1 end
            end
            assert.are_equal(2, hunks)
        end)
    end)

    -- -------------------------------------------------------------------------
    describe("FAILURE RENDERING", function()
        it("renders '[PATCH FAILED]' with signal FAILURE and full debug detail", function()
            local original = "alpha\nbeta\ngamma\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("nonexistent_line", "WHATEVER"), ctx, "tester")

            assert.are_equal("FAILURE", res.signal)
            assert.is_truthy(res.output:find("[PATCH FAILED]", 1, true))
            -- SEARCH preview
            assert.is_truthy(res.output:find("Your SEARCH block started with:", 1, true))
            assert.is_truthy(res.output:find("nonexistent_line", 1, true))
            -- First-10-lines file snippet
            assert.is_truthy(res.output:find("Actual file content (first 10 lines):", 1, true))
            assert.is_truthy(res.output:find("alpha", 1, true))
            -- Actionable hint
            assert.is_truthy(res.output:find("HINT:", 1, true))
            assert.is_truthy(res.output:find("--- END DEBUG ---", 1, true))
        end)

        it("does not write anything to disk on failure", function()
            local original = "alpha\nbeta\ngamma\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("nonexistent_line", "WHATEVER"), ctx, "tester")

            assert.are_equal("FAILURE", res.signal)
            assert.are_equal(original, ctx.knowledge_base["demo.lua"])
            local fh = assert(io.open(SCRATCH .. "/demo.lua", "r"))
            local on_disk = fh:read("a")
            fh:close()
            assert.are_equal(original, on_disk)
        end)

        it("scores a rendered failure as unsuccessful via the manifest classifier", function()
            -- The manifest classifier is what result_ingest uses to score the tool
            -- result. A rendered '[PATCH FAILED]' must never be mistaken for a
            -- successful patch, and a rendered success must never be scored as one.
            assert.is_truthy(type(manifest) == "table" and type(manifest.classify) == "function",
                "patch manifest must expose a classify function")
            local ok_fail, why_fail = manifest.classify({
                output = "[PATCH FAILED]: Block not found",
                signal = "FAILURE",
            })
            assert.is_false(ok_fail)
            assert.are_equal("string", type(why_fail))
            local ok_success = manifest.classify({
                output = "[SUCCESS]: Applied 1 patch block(s) to demo.lua."
                    .. "\n\n--- UNIFIED DIFF ---\n--- demo.lua\n+++ demo.lua\n"
                    .. "@@ -1,3 +1,3 @@\n alpha\n-beta\n+BETA\n gamma",
                signal = "MUTATION_SUCCESS",
            })
            assert.is_true(ok_success)
        end)
    end)

    -- -------------------------------------------------------------------------
    describe("STRICT DIFF VISIBILITY ([MSV11:strict-diff])", function()
        it("renders a visible diff for a whitespace-only change", function()
            local original = "function f()\n  return 1\nend\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("  return 1", "    return 1"), ctx, "tester")

            assert.are_equal("MUTATION_SUCCESS", res.signal)
            local body = diff_section(res.output)
            assert.is_truthy(body, "a whitespace-only change MUST still render a diff")
            assert.is_truthy(body:find("-  return 1", 1, true))
            assert.is_truthy(body:find("+    return 1", 1, true))
        end)

        it("never renders a silent success", function()
            -- The invariant that makes the defensive '[NO DIFF PRODUCED]' branch
            -- safe: a success is EITHER a real diff section OR the explicit
            -- reviewer warning. Silence is the regression we must not reintroduce.
            local original = "function f()\n  return 1\nend\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("  return 1", "    return 1"), ctx, "tester")

            local has_diff = diff_section(res.output) ~= nil
            local has_warning = res.output:find("[NO DIFF PRODUCED]", 1, true) ~= nil
            assert.is_true(has_diff or has_warning,
                "success must render a diff section or the no-diff warning")
        end)

        it("ships a warning that actually tells the reviewer to verify the file", function()
            -- The '[NO DIFF PRODUCED]' branch is defensive (see file header) and
            -- cannot be reached through the public API, so its TEXT is pinned at the
            -- source level instead. Without this the safety net is cosmetic: the
            -- branch could decay into vague prose and the reviewer would learn
            -- nothing about why the diff is missing.
            local fh = io.open("tools/patch.lua", "r")
            if not fh then
                pending("tools/patch.lua not reachable from the test working directory")
                return
            end
            local src = fh:read("a")
            fh:close()
            local warning = src:match("%[NO DIFF PRODUCED%]:([^\"]*)")
            assert.is_truthy(warning, "tools/patch.lua must contain the [NO DIFF PRODUCED] warning")
            -- The warning must state what happened AND what to do about it.
            assert.is_truthy(warning:find("rewritten", 1, true))
            assert.is_truthy(warning:find("empty", 1, true))
            assert.is_truthy(warning:find("suspicious", 1, true))
            assert.is_truthy(warning:find("verify the file content", 1, true))
        end)
    end)

    -- -------------------------------------------------------------------------
    describe("ROUND TRIP THROUGH preserve_diff_truncate", function()
        it("keeps the diff intact when the budget is generous", function()
            local original = "alpha\nbeta\ngamma\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("beta", "BETA"), ctx, "tester")
            local rendered = res.output

            -- Well under the 24000-char absolute ceiling: nothing may be cut.
            assert.is_truthy(#rendered < 24000, "fixture diff should be small")
            local kept = utils.preserve_diff_truncate(rendered, 100000)

            assert.are_equal(rendered, kept)
            assert.is_truthy(kept:find("--- UNIFIED DIFF ---", 1, true))
        end)

        it("preserves the diff section under a tight budget", function()
            local original = "alpha\nbeta\ngamma\n"
            scratch_write("demo.lua", original)
            local ctx = make_ctx({ ["demo.lua"] = original })

            local res = exec("demo.lua\n" .. block("beta", "BETA"), ctx, "tester")
            local rendered = res.output
            local body = diff_section(rendered)

            local kept = utils.preserve_diff_truncate(rendered, 200)

            -- The banner must survive so the reviewer knows a diff existed...
            assert.is_truthy(kept:find("--- UNIFIED DIFF ---", 1, true))
            -- ...and the diff is protected at the tail of the result.
            assert.are_equal(body, kept:sub(-#body))
        end)

        it("survives a full generate -> apply -> render -> truncate cycle", function()
            -- Direct chain equivalent, independent of the tool wrapper.
            local original = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\n"
            local ok, new_content, _, diff_str =
                patcher.apply_patch(original, block("l4", "FOUR"), "demo.lua")

            assert.is_true(ok)
            assert.are_equal("l1\nl2\nl3\nFOUR\nl5\nl6\nl7\nl8\n", new_content)

            local rendered = "\n[SUCCESS]: Applied 1 patch block(s) to demo.lua."
                .. "\n\n--- UNIFIED DIFF ---\n" .. diff_str

            local kept = utils.preserve_diff_truncate(rendered, 100000)
            local body = diff_section(kept)
            assert.is_truthy(body)

            local rebuilt = replay(to_lines(original), body)
            local expected = to_lines(new_content)
            assert.are_equal(#expected, #rebuilt)
            for i = 1, #expected do
                assert.are_equal(expected[i], rebuilt[i], "line " .. i)
            end
        end)
    end)
end)