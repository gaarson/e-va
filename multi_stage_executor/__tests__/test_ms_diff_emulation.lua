-- ============================================================================
-- END-TO-END MULTI-STAGE DIFF EMULATION
--
-- SUBJECT
-- The ENTIRE editing chain, driven with a scripted (fake) LLM:
--   executor:start_task_with_intent  -> generate
--   executor:feed_response(payload)  -> execute   (path prepended)
--   registry.execute(real tool)      -> MUTATION_SUCCESS + diff artifact
--   executor:feed_execution_result   -> review    (prompt carries the diff)
--   executor:feed_response(<REVIEW>) -> generate | done
--
-- WHY THIS FILE EXISTS
-- Every other suite in this repo tests ONE link of the chain in isolation:
-- patcher/diff.lua is property-tested, context_builder is guarded by
-- test_ms_revision_view.lua, the tools are guarded by test_path_jail.lua and
-- test_file_states_vocabulary.lua. What was NEVER tested is the seam between
-- them -- specifically, WHAT THE REVIEWER ACTUALLY RECEIVES.
--
-- That seam is where the agent's self-correction lives. A reviewer that is
-- handed a truncated head-slice, a diff with identical ---/+++ labels, or a
-- fragment labelled "current state" cannot judge its own work, and the whole
-- Intent -> Generate -> Review loop degrades into theatre. This suite drives
-- the real tools against real files and asserts the artifact at EVERY
-- hand-off, including a standard-consumer REPLAY proving the diff the
-- reviewer was shown rebuilds the file byte for byte.
--
-- WIRING (deliberately maximum fidelity)
-- The REAL tool_registry is used and the REAL tools are registered into it.
-- A stub registry would have been faster to set up but would have tested the
-- stub: the path jail, the overwrite guard, the .bak policy, the manifest
-- classify hooks and the [SIGNAL]/[OUTPUT] enrichment are all part of what
-- reaches the reviewer, and all of them live in the real implementations.
--
-- Scratch files live in a directory INSIDE PROJECT_ROOT because both tools
-- enforce a path jail that rejects anything escaping the root.
-- ============================================================================

local registry = require("tool_registry")
-- Register ONLY the two tools under test. tools.init() would drag in shell,
-- MCP clients and the whole agent surface; nothing here needs them.
require("tools.patch").register(registry)
require("tools.create_file").register(registry)
local Executor = require("multi_stage_executor.executor")
local logger = require("logger")

local AGENT = "CODER"
local ROOT = "."
local TMP_REL = "ms_emul_tmp"

-- ---------------------------------------------------------------------------
-- File helpers
-- ---------------------------------------------------------------------------

local function write_file(path, content)
    local dir = path:match("(.+)/[^/]+$")
    if dir then os.execute("mkdir -p '" .. dir .. "'") end
    local f = io.open(path, "w")
    assert.is_truthy(f, "cannot open for write: " .. path)
    f:write(content)
    f:close()
end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local c = f:read("*a")
    f:close()
    return c
end

-- ---------------------------------------------------------------------------
-- Context harness
--
-- Mirrors the shape the tools and the executor actually touch. The method
-- stubs are no-ops on purpose: this suite is about the DIFF ARTIFACT, and a
-- chatty ctx would bury the assertions.
-- ---------------------------------------------------------------------------

local function mk_ctx(opts)
    opts = opts or {}
    local ctx = {
        config = {
            PROJECT_ROOT = ROOT,
            CREATE_BACKUPS = false,
            ALLOW_EXISTING_FILE_OVERWRITE = opts.allow_overwrite,
            LIMITS = {
                CHARS_PER_TOKEN = 3.5,
                MAX_CONTEXT = 200000,
                RESERVED_OUTPUT = 4000,
                SYSTEM_PROMPT_ESTIMATE = 4000,
                MCP_MAX_OUTPUT_TOKENS = 4000,
            },
            AGENTS = { [AGENT] = { allowed_tools = { "*" } } },
        },
        knowledge_base = {},
        thoughts = {},
        file_states = {},
        recent_tool_outputs = {},
    }
    function ctx:add_file(p, c) self.knowledge_base[p] = c end
    function ctx:add_tool_output() end
    function ctx:mark_file_mutated() end
    function ctx:squash_last_mutation() end
    function ctx:add_executed_command() end
    function ctx:add_ms_executed() end
    function ctx:record_ms_outcome() end
    return ctx
end

-- ---------------------------------------------------------------------------
-- Artifact inspection helpers
-- ---------------------------------------------------------------------------

local DIFF_HEADER = "--- UNIFIED DIFF ---"

-- Pulls the diff artifact out of a REVIEW PROMPT. The template wraps the
-- execution result in <result>...</result>, so the section ends there.
local function reviewer_diff(prompt)
    local st = prompt:find(DIFF_HEADER, 1, true)
    if not st then return nil end
    local sec = prompt:sub(st + #DIFF_HEADER)
    sec = sec:gsub("^[\r\n]+", "")
    local en = sec:find("\n</result>", 1, true)
    if en then sec = sec:sub(1, en - 1) end
    return sec
end

local function lines_of(s)
    local out = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = l end
    return out
end

-- read_lines_raw convention: normalize, then drop ONE trailing empty element.
local function split_lines(content)
    local out = lines_of(content or "")
    if #out > 0 and out[#out] == "" then table.remove(out) end
    return out
end

local function hunk_count(d)
    local n = 0
    for _, l in ipairs(lines_of(d)) do
        if l:sub(1, 3) == "@@ " then n = n + 1 end
    end
    return n
end

-- Strips the '--- <label>' / '+++ <label>' pair POSITIONALLY. Content sniffing
-- is unsafe: a deleted line beginning '-- ' renders as '--- ...' and is
-- indistinguishable from a header.
local function body_lines(d)
    local out = lines_of(d)
    if #out >= 2 and out[1]:sub(1, 4) == "--- " and out[2]:sub(1, 4) == "+++ " then
        table.remove(out, 1)
        table.remove(out, 1)
    end
    return out
end

local function header_labels(d)
    local ls = lines_of(d)
    return ls[1], ls[2]
end

-- A STANDARD unified-diff consumer (patch(1), git apply). This is the
-- strongest available claim: if a conforming consumer can rebuild the edited
-- file from what the reviewer was shown, the artifact is not merely readable,
-- it is machine-checkable.
--
-- A unified diff is PARTIAL -- unchanged runs BETWEEN hunks are absent and
-- must be copied from the old lines using each '@@ -a,b +c,d @@' old start.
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
                assert.is_truthy(old_start, "hunk header must carry counts: [" .. line .. "]")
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

local function assert_replays(old_content, diff_str, new_content, msg)
    local rebuilt = replay(split_lines(old_content), diff_str)
    local expected = split_lines(new_content)
    assert.are_equal(#expected, #rebuilt, (msg or "replay") .. ": line count")
    for i = 1, #expected do
        assert.are_equal(expected[i], rebuilt[i], (msg or "replay") .. ": line " .. i)
    end
end

-- ===========================================================================
-- 1. PATCH: a complete episode, diff asserted at every hand-off
-- ===========================================================================
describe("patch: end-to-end episode", function()
    local BASELINE = [[local function alpha()
    return 1
end

local function beta()
    return 2
end

return { alpha = alpha, beta = beta }
]]

    -- Introduces a BLANK LINE inside the REPLACE block on purpose: this is the
    -- exact shape that patcher/matcher.lua's strip_all_empty used to delete.
    local PAYLOAD_1 = [[<<<<<<< SEARCH
local function alpha()
    return 1
end
=======
local function alpha_renamed()

    return 1
end
>>>>>>> REPLACE]]

    local rel, full

    before_each(function()
        os.execute("rm -rf '" .. ROOT .. "/" .. TMP_REL .. "'")
        rel = TMP_REL .. "/target.lua"
        full = ROOT .. "/" .. rel
        write_file(full, BASELINE)
    end)

    after_each(function()
        os.execute("rm -rf '" .. ROOT .. "/" .. TMP_REL .. "'")
    end)

    it("drives intent -> generate -> execute -> review with a real tool", function()
        local ctx = mk_ctx()
        ctx:add_file(rel, BASELINE)
        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })

        local step = ex:start_task_with_intent("rename alpha", "", "patch", "one block", "renamed", rel)
        assert.are_equal("generate", step.stage)
        assert.is_truthy(step.system_context)
        assert.is_truthy(step.prompt)

        step = ex:feed_response(PAYLOAD_1)
        assert.are_equal("execute", step.stage)
        assert.are_equal("patch", step.tool)
        -- state_machine prepends the intent's FILE_PATH for ms.target == "first_line".
        assert.are_equal(rel .. "\n" .. PAYLOAD_1, step.payload)

        local res = registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)
        assert.are_equal("MUTATION_SUCCESS", res.signal)

        step = ex:feed_execution_result(res)
        assert.are_equal("review", step.stage)

        local prompt = ex:build_review_prompt()
        local d = reviewer_diff(prompt)
        assert.is_truthy(d, "reviewer prompt must carry a --- UNIFIED DIFF --- section")
        assert.is_true(hunk_count(d) >= 1, "diff must carry at least one hunk header")
        assert_replays(BASELINE, d, read_file(full), "patch attempt 1")
    end)

    it("hands the reviewer DISTINCT --- and +++ labels", function()
        local ctx = mk_ctx()
        ctx:add_file(rel, BASELINE)
        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })
        ex:start_task_with_intent("rename alpha", "", "patch", "one block", "renamed", rel)
        local step = ex:feed_response(PAYLOAD_1)
        local res = registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)
        ex:feed_execution_result(res)

        local d = reviewer_diff(ex:build_review_prompt())
        local old_line, new_line = header_labels(d)
        -- Strip the +/- prefix so we compare the LABELS, not the marker glyphs.
        -- Comparing the raw lines would pass trivially: '--- x' and '+++ x' are
        -- different STRINGS even when they name the same file, which is exactly
        -- the defect this test exists to catch.
        local old_label = old_line:match("^%-%-%- (.*)$") or old_line
        local new_label = new_line:match("^%+%+%+ (.*)$") or new_line

        -- Identical labels make a diff unreadable: the reviewer cannot tell
        -- which side is before and which is after.
        assert.are_not_equal(old_label, new_label,
            "old/new diff labels must differ, both were [" .. tostring(old_label) .. "]")
        assert.is_truthy(old_label:find(rel, 1, true), "old label should name the file: " .. tostring(old_label))
        assert.is_truthy(new_label:find(rel, 1, true), "new label should name the file: " .. tostring(new_label))
    end)

    it("preserves a blank line emitted inside a REPLACE block", function()
        local ctx = mk_ctx()
        ctx:add_file(rel, BASELINE)
        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })
        ex:start_task_with_intent("rename alpha", "", "patch", "one block", "renamed", rel)
        local step = ex:feed_response(PAYLOAD_1)
        registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)

        local on_disk = read_file(full)
        -- The blank line the worker wrote must reach disk. Silently deleting it
        -- means the agent's formatting is corrupted by the very tool meant to
        -- apply its edits faithfully.
        assert.is_truthy(on_disk:find("local function alpha_renamed()\n\n    return 1", 1, true),
            "blank line inside REPLACE was dropped. Got:\n" .. on_disk)
    end)

    it("keeps the SECOND review prompt cumulative across the revision", function()
        local ctx = mk_ctx()
        ctx:add_file(rel, BASELINE)
        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })
        ex:start_task_with_intent("rename alpha and beta", "", "patch", "blocks", "renamed", rel)

        local step = ex:feed_response(PAYLOAD_1)
        local res1 = registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)
        ex:feed_execution_result(res1)

        -- Scripted REVISE.
        step = ex:feed_response([[<REVIEW>
VERDICT: REVISE
CHECKLIST:
- [ ] rename beta: FAIL — beta was not touched
CORRECTION:
Also rename beta to beta_renamed.
</REVIEW>]])
        assert.are_equal("generate", step.stage)

        -- The GENERATE-STAGE revision view is the cumulative channel: its
        -- baseline is seeded once and never advanced, so every edit made so
        -- far stays visible. (The per-attempt tool diff is incremental by
        -- construction -- it diffs against the state on disk at call time.)
        local gen_ctx = step.system_context
        assert.is_truthy(gen_ctx:find("_E1", 1, true) or gen_ctx:find("alpha_renamed", 1, true),
            "generate context must show the first attempt's edit")

        -- The per-attempt tool diff is computed against the state ON DISK at
        -- call time, so attempt 2's true baseline is the post-attempt-1 file.
        local after_attempt1 = read_file(full)
        assert.is_truthy(after_attempt1:find("alpha_renamed", 1, true),
            "attempt 1 must be on disk before attempt 2 runs")

        local PAYLOAD_2 = [[<<<<<<< SEARCH
local function beta()
    return 2
end
=======
local function beta_renamed()
    return 2
end
>>>>>>> REPLACE]]
        step = ex:feed_response(PAYLOAD_2)
        assert.are_equal("execute", step.stage)
        local res2 = registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)
        assert.are_equal("MUTATION_SUCCESS", res2.signal)
        step = ex:feed_execution_result(res2)
        assert.are_equal("review", step.stage)

        local prompt2 = ex:build_review_prompt()
        local d2 = reviewer_diff(prompt2)
        assert.is_truthy(d2, "second review prompt must carry a diff")
        assert.is_truthy(d2:find("beta_renamed", 1, true), "second diff must show the newest edit")
        -- Replay against the REAL baseline: attempt 1's edit must already be
        -- present in it, so the rebuilt file carries BOTH edits.
        assert_replays(after_attempt1, d2, read_file(full), "patch attempt 2")
        local rebuilt = replay(split_lines(after_attempt1), d2)
        assert.is_truthy(table.concat(rebuilt, "\n"):find("alpha_renamed", 1, true),
            "cumulative view must still contain attempt 1's edit")

        -- Both attempts survive in the accumulated result handed onward.
        local acc = ex:get_accumulated_result()
        assert.is_truthy(acc:find("alpha_renamed", 1, true), "accumulated result must retain attempt 1")
        assert.is_truthy(acc:find("beta_renamed", 1, true), "accumulated result must retain attempt 2")

        step = ex:feed_response("<REVIEW>\nVERDICT: APPROVE\n</REVIEW>")
        assert.are_equal("done", step.stage)
    end)
end)

-- ===========================================================================
-- 2. CREATE_FILE: the reviewer must receive a real diff, not a head-slice
-- ===========================================================================
describe("create_file: end-to-end episode", function()
    local rel, full

    before_each(function()
        os.execute("rm -rf '" .. ROOT .. "/" .. TMP_REL .. "'")
        rel = TMP_REL .. "/fresh.lua"
        full = ROOT .. "/" .. rel
    end)

    after_each(function()
        os.execute("rm -rf '" .. ROOT .. "/" .. TMP_REL .. "'")
    end)

    it("hands the reviewer a replayable unified diff for a new file", function()
        local CONTENT = [[local M = {}

function M.greet(name)
    return "hi " .. name
end

return M
]]
        local ctx = mk_ctx()
        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })
        ex:start_task_with_intent("make a greeter", "", "create_file", "module", "valid module", rel)

        local step = ex:feed_response(CONTENT)
        assert.are_equal("execute", step.stage)
        assert.are_equal("create_file", step.tool)

        local res = registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)
        assert.are_equal("MUTATION_SUCCESS", res.signal)
        step = ex:feed_execution_result(res)
        assert.are_equal("review", step.stage)

        local prompt = ex:build_review_prompt()
        local d = reviewer_diff(prompt)
        -- A blind 4000-char head-slice cannot be reviewed for correctness and
        -- is indistinguishable from a partial write. A diff can.
        assert.is_truthy(d, "create_file must hand the reviewer a --- UNIFIED DIFF --- section")
        assert.is_true(hunk_count(d) >= 1, "create_file diff must carry a hunk header")
        -- Brand-new file: the whole file is the addition.
        assert_replays("", d, read_file(full), "create_file attempt 1")
    end)

    it("marks a genuinely new file CREATED", function()
        local ctx = mk_ctx()
        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })
        ex:start_task_with_intent("make a greeter", "", "create_file", "module", "valid module", rel)
        local step = ex:feed_response("local M = {}\nreturn M\n")
        registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)

        assert.are_equal("CREATED", ctx.file_states[rel])
    end)

    it("marks a PRE-EXISTING file MODIFIED, not CREATED, when overwrite is allowed", function()
        write_file(full, "local OLD = 1\nreturn OLD\n")
        local ctx = mk_ctx({ allow_overwrite = true })
        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })
        ex:start_task_with_intent("rewrite", "", "create_file", "module", "valid module", rel)
        local step = ex:feed_response("local NEW = 2\nreturn NEW\n")
        local res = registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)
        assert.are_equal("MUTATION_SUCCESS", res.signal)

        -- Mislabelling an overwrite as CREATED both lies in the handoff memo
        -- and permanently unlocks further overwrites via the created_here
        -- escape hatch for the rest of the session.
        assert.are_equal("MODIFIED", ctx.file_states[rel])
    end)

    it("still refuses to overwrite a pre-existing file by default", function()
        write_file(full, "local OLD = 1\nreturn OLD\n")
        local ctx = mk_ctx()
        local res = registry.execute("create_file:" .. rel .. "\nlocal NEW = 2\nreturn NEW\n", ctx, AGENT)
        assert.are_equal("DENIED", res.signal)
        assert.are_equal("local OLD = 1\nreturn OLD\n", read_file(full))
    end)

    -- [MS-DIFF-ARTIFACT] The knowledge_base entry is a CACHE. An external
    -- editor, a git checkout or another process can change the file after the
    -- last read, so the cache can disagree with what is really on disk. The
    -- artifact describes a DISK mutation, so it must be computed against disk.
    it("diffs against DISK, not against a stale knowledge_base entry", function()
        write_file(full, "local DISK = 1\nreturn DISK\n")
        local ctx = mk_ctx({ allow_overwrite = true })
        -- Simulate a cache that never learned about the external edit.
        ctx:add_file(rel, "local STALE = 0\nreturn STALE\n")

        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })
        ex:start_task_with_intent("rewrite", "", "create_file", "module", "valid module", rel)
        local step = ex:feed_response("local NEW = 2\nreturn NEW\n")
        local res = registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)

        local st = res.output:find(DIFF_HEADER, 1, true)
        assert.is_truthy(st, "overwrite must carry a diff")
        local body = res.output:sub(st)
        assert.is_truthy(body:find("-local DISK = 1", 1, true),
            "diff must show what was REALLY on disk being removed")
        assert.is_nil(body:find("-local STALE = 0", 1, true),
            "stale cache content must never be presented as removed")
    end)
end)

-- ===========================================================================
-- 3. ALWAYS-ON REVIEW ARTIFACT TRACE
-- ===========================================================================
describe("review artifact trace", function()
    local rel, full

    before_each(function()
        os.execute("rm -rf '" .. ROOT .. "/" .. TMP_REL .. "'")
        rel = TMP_REL .. "/traced.lua"
        full = ROOT .. "/" .. rel
        write_file(full, "local a = 1\nreturn a\n")
    end)

    after_each(function()
        os.execute("rm -rf '" .. ROOT .. "/" .. TMP_REL .. "'")
    end)

    it("records a structured trace of what the reviewer received", function()
        local ctx = mk_ctx()
        ctx:add_file(rel, "local a = 1\nreturn a\n")
        local ex = Executor.new(ctx, AGENT, { max_iterations = 4 })
        ex:start_task_with_intent("bump", "", "patch", "one block", "bumped", rel)
        local step = ex:feed_response([[<<<<<<< SEARCH
local a = 1
=======
local a = 2
>>>>>>> REPLACE]])
        local res = registry.execute(step.tool .. ":" .. step.payload, ctx, AGENT)
        ex:feed_execution_result(res)

        -- Without --debug there was previously NO persistent evidence of what
        -- the reviewer was actually shown.
        local recorded = {}
        local orig_info = logger.info
        logger.info = function(msg) recorded[#recorded + 1] = tostring(msg) end
        local ok, err = pcall(function() ex:build_review_prompt() end)
        logger.info = orig_info
        assert.is_true(ok, tostring(err))

        local joined = table.concat(recorded, "\n")
        assert.is_truthy(joined:find("patch", 1, true), "trace must name the tool")
        assert.is_truthy(joined:find(rel, 1, true), "trace must name the file")
        assert.is_truthy(joined:find("hunk", 1, true) or joined:find("HUNK", 1, true),
            "trace must report the hunk count")
    end)
end)
