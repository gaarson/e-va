-- ============================================================================
-- utils/diff.lua :: THIN ADAPTER over the canonical diff engine.
--
-- WHY THIS FILE WAS REWRITTEN
-- This module used to carry its own hand-rolled LCS diff. That engine was
-- defective in four ways, and because
-- multi_stage_executor/context_builder.lua uses it to render the REVIEWER'S
-- revision view, every defect degraded the agent's ability to judge its own
-- work:
--
--   1. Malformed hunk headers: it emitted '@@ -7 +7 @@' with no line counts,
--      so the output was not a valid unified diff and no standard consumer
--      (patch(1), git apply) could replay it.
--   2. A hard 500-line cap returning the stub '[file too large for inline
--      diff]', hiding the edit entirely on exactly the files most likely to
--      need review.
--   3. A no-change sentinel '-- No differences', which is shaped like a
--      DELETION and displaced the whole file view on any no-op revision.
--   4. A top insertion reported old-side start 1 instead of 0, because an
--      'add' entry carries no .old field.
--
-- Meanwhile patcher/diff.lua -- the engine the PATCH PIPELINE itself uses --
-- is correct: no size cap, counted headers, "" for byte-identical input, and
-- proven replayable by patcher/__tests__/test_diff_properties.lua. The agent
-- was therefore WRITING patches with the good engine and REVIEWING them with
-- the broken one.
--
-- THIS FILE IS NOW AN ADAPTER. patcher/diff.lua is the single source of truth
-- for diff generation. Delegating to it repairs:
--   * valid counted hunk headers  '@@ -a,b +c,d @@'
--   * no size cap
--   * "" (empty string) for no change -- never deletion-shaped
--   * correct old-side coordinate for a top insertion
--
-- PUBLIC SIGNATURE IS UNCHANGED:
--   M.compute_diff(old_content, new_content, label_old, label_new) -> string
-- utils/init.lua re-exports it and context_builder.lua calls it, so the
-- string-in / string-out contract and the read_lines_raw line convention are
-- preserved exactly.
--
-- REQUIRE-CYCLE SAFETY: patcher/diff.lua is a leaf module with zero requires
-- (its first line is `local M = {}`), so requiring it from here cannot create
-- a cycle.
-- ============================================================================

local file_io = require("utils.file_io")
local engine_a = require("patcher.diff")

local M = {}

function M.compute_diff(old_content, new_content, label_old, label_new)
    label_old = label_old or "original"
    label_new = label_new or "modified"

    -- Input convention unchanged: read_lines_raw normalizes CRLF/CR to LF and
    -- drops ONE trailing empty element, so 'a\nb\nc\n' is three lines, not four.
    local old_lines = file_io.read_lines_raw(old_content or "")
    local new_lines = file_io.read_lines_raw(new_content or "")

    -- [MS-DIFF-LABELS] BOTH labels are handed to the ENGINE, not patched back
    -- onto the rendered string. generate_unified_diff takes the new-side label
    -- as an optional 4th argument precisely so that callers never have to do
    -- positional header surgery on the output -- which is fragile, because a
    -- deleted line whose text begins with '-- ' renders as '--- ...' and is
    -- indistinguishable from a header. Passing it in makes the header pair
    -- correct by construction instead of correct by index arithmetic.
    local d = engine_a.generate_unified_diff(old_lines, new_lines, label_old, label_new)

    -- No change. The old engine returned '-- No differences' here: deletion-
    -- shaped, and accepted by maybe_diff's pure-length test, so a no-op
    -- revision wiped the reviewer's file view. "" is the correct answer.
    if d == "" then return "" end

    return d
end

return M
