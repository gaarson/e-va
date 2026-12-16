local utils = require("utils")
local markers = require("protocol.markers") -- [AUDIT A1]
-- [AUDIT A1] Emitted protocol markers are assembled from the shared constant so the
-- rendered text stays byte-identical while the literal exists in exactly one place.
local SD = markers.MARKERS.SECURITY_DENY
-- [MSV6:shell-quote] Same helper tools/mcp_client.lua uses for mkdir/find. Hand-rolled
-- single-quoting is NOT safe: the path jail rejects a leading '/' and '..' segments but lets a
-- bare quote through, so "foo'; rm -rf ~ ;'.lua" breaks out of the quoted shell string.
local strings = require("utils.strings")
-- [MS-DIFF-ARTIFACT] Ceiling for the reviewer-facing artifact. Generous on purpose:
-- a diff is the ONE thing that must never be cut, so the budget is spent on prose
-- first and the diff is preserved byte-intact by utils.preserve_diff_truncate.
local ARTIFACT_BUDGET = 20000
local CREATE_FILE_MANIFEST = {
    is_mutation = true,
    -- [MS-SHORTFORM] Short form LEADS. The manifest args_format is the last thing the model reads
    -- before emitting a command, so it must never end with "paste the whole file".
    args_format = 'SHORT FORM (required for [MS]): create_file:<path> — path only, NO content; the multi-stage pipeline generates it. Full form (only when multi-stage is disabled): <path> on line 1, then the full file content verbatim',
    validate_payload = function(payload)
        if not payload or utils.trim(payload) == "" then
            return false, "create_file payload is empty."
        end
        return true, nil
    end,
classify = function(result)
        local output = type(result) == "table" and tostring(result.output or "") or tostring(result or "")
        local signal = type(result) == "table" and tostring(result.signal or "") or ""
        if signal == "FAILURE" or signal == "ERROR" then return false, "signal=" .. signal end
        -- [MS-DENIAL-VISIBLE] The overwrite guard and the path jail both answer with
        -- signal='DENIED' and output starting '[SECURITY DENY]'. result_ingest.detect_failure only
        -- tests FAILURE/ERROR, so without this the multi-stage lane scored a REFUSED write as a
        -- successful file creation and the agent proceeded on a false belief.
        if markers.find(output, "SECURITY_DENY") then return false, 'Security denial - file not written' end -- [AUDIT A1]
        if output:find("[DISK ERROR]", 1, true) then return false, 'Disk error during file creation' end
        if markers.find(output, "MCP_EXECUTION_ERROR") then return false, 'MCP execution error' end -- [AUDIT A1]
        if markers.find(output, "ERROR") then return false, 'File creation error' end -- [AUDIT A1]
        return true, nil
    end,
    generate_hint = [[
PAYLOAD FORMAT FOR `create_file`:
Output ONLY the full file content. DO NOT include the file path.
The file path is handled automatically by the system.
RULES:
- Output the complete file content from line 1 to the end.
- Do NOT wrap in code fences. Do NOT add explanations.
- Do NOT include the file path in your output.
- Ensure proper syntax for the target language.
]],
    review_checks = [[
TOOL-SPECIFIC REVIEW CHECKS FOR `create_file`:
- [ ] Is the file content syntactically valid for the target language?
- [ ] Does the file content match the stated intent/goal?
- [ ] Are there any obvious bugs or issues in the generated code?
- [ ] If the file is a module, does it have a proper return statement?

- [ ] IF USING PARTIAL VERDICT: List which sections passed and which failed. Only revise the failed sections.
]],
    intent_guideline = "- `create_file`: Use when creating a NEW file. Specify the full file path.",
    multi_stage_docs = [[
This tool is marked [MS] (Multi-Stage). When you see this tag, use the SHORT-FORM command: output ONLY `create_file:file/path` WITHOUT any file content. The system will automatically guide you through Intent → Generate → Review to produce the correct file content. DO NOT include file content in your initial command — the multi-stage pipeline will generate it for you after you specify the goal and file path.
]],
    ms = {
        target = "first_line",
        dedup = "target",
        mutation_domain = "disk", -- [MSV5:mutation-domain]
        read_only = false,
        policy = { max_steps = 1, hitl_on_mutate = false, retry_on_fail = true },
        success_criteria = "The file is created at the specified path with valid content. No [DISK ERROR] or write failure occurs.",
    },
}
local function register(registry)
    -- [MS-SHORTFORM] desc + usage are reordered short-form-FIRST: models copy the first example
    -- they see, so the full-content form must not be the leading illustration. The exec function
    -- below still accepts the full form (worker + direct lane depend on it).
    registry.register("create_file", "MS SHORT-FORM (required): create_file:<path> — path only, NO content; the multi-stage pipeline generates it. Creates a NEW file. Auto-creates parent directories. REFUSES to overwrite an existing file unless config.ALLOW_EXISTING_FILE_OVERWRITE is true.", "MS SHORT-FORM (preferred): create_file:src/new_module.lua  <- path only, no content; the multi-stage pipeline generates the content.\n\nFull form (only when multi-stage is disabled):\n||| COMMAND |||\ncreate_file:src/new_module.lua\n\nlocal M = {}\nreturn M\n||| END_COMMAND |||\n\nFORMAT:\n- Line 1 after create_file: = file path.\n- All remaining lines = file content (verbatim, no fences).\n\nBEHAVIOR:\n- Auto-creates parent directories (mkdir -p).\n- If the file already exists: REFUSED with signal DENIED, unless config.ALLOW_EXISTING_FILE_OVERWRITE is true. Use patch:<path> to modify it.\n- On success: signal MUTATION_SUCCESS.", function(args, ctx, agent_name)
        local lines = {}
        for line in args:gmatch("([^\n]*)\n?") do
            table.insert(lines, line)
        end
        local path_line = nil
        local path_idx = nil
        for i, l in ipairs(lines) do
            if l:match("%S") then
                path_line = l
                path_idx = i
                break
            end
        end
        if not path_line then
            return { output = "\n[ERROR]: Invalid create_file syntax. No file path provided." }
        end
        local file_content_lines = {}
        for i = path_idx + 1, #lines do
            table.insert(file_content_lines, lines[i])
        end
        local file_content = table.concat(file_content_lines, "\n")
        if utils.trim(file_content) == "" then
            return { output = "\n[ERROR]: Invalid create_file syntax. File content is empty." }
        end
        local path = utils.trim(path_line)
        -- [MSV6:path-jail] confine writes to PROJECT_ROOT; ALLOW_ABSOLUTE_PATHS whitelist escapes
        local rel_path, full_path
        do
            local root = ctx.config.PROJECT_ROOT or "."
            local allowed_abs = false
            for _, p in ipairs(ctx.config.ALLOW_ABSOLUTE_PATHS or {}) do
                if path == p or path:sub(1, #p + 1) == p .. "/" then allowed_abs = true break end
            end
            if allowed_abs then
                rel_path, full_path = path, path
            else
                if path:match("^/") then
                    return { output = "\n" .. SD .. ": path '" .. path .. "' escapes PROJECT_ROOT.", signal = "DENIED" } -- [AUDIT A1]
                end
                rel_path = utils.normalize_path(root, path)
                if rel_path:match("^%.%.") or rel_path:find("/%.%.") then
                    return { output = "\n" .. SD .. ": path '" .. path .. "' escapes PROJECT_ROOT.", signal = "DENIED" } -- [AUDIT A1]
                end
                full_path = root .. "/" .. rel_path
            end
        end
        -- [MS-OVERWRITE-GUARD] Multi-stage makes an overwrite one token away: a bare
        -- 'create_file:config.lua' is a perfectly valid command and the worker will happily
        -- regenerate the WHOLE file over the tracked version. CREATE_BACKUPS is false and
        -- ms.policy.hitl_on_mutate is false, so nothing else stands between that token and
        -- silent data loss. Refuse unless the operator explicitly opted in.
        -- PROVENANCE ESCAPE HATCH: a file THIS session created is our own artifact, not user data.
        -- The MS review loop returns to generate->execute with the SAME payload on a REVISE verdict,
        -- so without this the second iteration DENIES the very file its predecessor just wrote and
        -- revisions to a freshly created file could never land. Pre-existing files stay protected.
        local created_here = ctx.file_states and ctx.file_states[rel_path] == "CREATED"
        if utils.file_exists(full_path) and not created_here and not (ctx.config.ALLOW_EXISTING_FILE_OVERWRITE == true) then
            return {
                output = SD .. ": '" .. rel_path .. "' already exists. create_file refuses to overwrite. Use patch:" .. rel_path .. " to modify it, or read_file first to inspect it.",
                signal = "DENIED",
            }
        end
        -- Create parent directories if needed
        local dir = full_path:match("(.+)/[^/]+$")
        if dir then
            os.execute("mkdir -p " .. strings.shell_quote(dir))
        end
        if ctx.config.CREATE_BACKUPS ~= false and utils.file_exists(full_path) then
            utils.copy_file(full_path, full_path .. ".bak")
        end
        -- [MS-DIFF-ARTIFACT] Snapshot the PRE-write state BEFORE anything mutates it.
        -- Both sources are volatile at the wrong moment: ctx:add_file() below
        -- overwrites knowledge_base[rel_path], and utils.file_exists() flips to
        -- true the instant the write lands. Read them here or the diff has
        -- nothing to diff against.
        local existed_before = utils.file_exists(full_path)
        local prev_content = ""
        if existed_before then
            -- [MS-DIFF-ARTIFACT] DISK IS GROUND TRUTH for this artifact. The
            -- knowledge_base entry is a CACHE and can be stale: an external
            -- editor, a git checkout or another process may have changed the
            -- file after the last read. Diffing against a stale cache shows the
            -- reviewer a change that never happened on disk -- the exact class
            -- of fiction this artifact exists to prevent. The cache is kept
            -- only as a fallback for a file that vanishes between the existence
            -- check above and this read.
            prev_content = utils.read_file_range(full_path) or ctx.knowledge_base[rel_path] or ""
        end
        local w_ok, w_err = utils.write_file(full_path, file_content)
        if w_ok then
            ctx:add_file(rel_path, file_content)
            -- [MSV6:state-vocab] CREATED means WE made it. Overwriting a
            -- pre-existing file under ALLOW_EXISTING_FILE_OVERWRITE is a
            -- MODIFICATION: labelling it CREATED both lied in the handoff memo
            -- and permanently satisfied the created_here escape hatch above,
            -- silently unlocking further overwrites for the rest of the session.
            ctx.file_states[rel_path] = existed_before and "MODIFIED" or "CREATED"
            if ctx.mark_file_mutated then ctx:mark_file_mutated(rel_path) end -- [MSV6:dedup-invalidation]
            if ctx.squash_last_mutation then ctx:squash_last_mutation(agent_name) end -- [MSV6:dedup-invalidation] parity with tools/patch.lua
            -- [MS-DIFF-ARTIFACT] The reviewer judges a DIFF, not a head-slice.
            --
            -- WAS: a 4000-char head slice of the new content. Two failures at
            -- once: on a REVISE iteration the reviewer could not see WHAT CHANGED
            -- versus the previous attempt, and the silent truncation made a large
            -- file indistinguishable from a partial write.
            --
            -- NOW: a real unified diff against the pre-write state. For a
            -- brand-new file the old side is empty, so the whole file renders as
            -- '+' lines -- exactly what the reviewer needs to judge syntax.
            local diff_str = utils.compute_diff(prev_content, file_content,
                existed_before and rel_path or "/dev/null", rel_path)
            local total_lines = select(2, file_content:gsub("\n", ""))
            local verb = existed_before and "Overwrote" or "Created"
            local out
            if diff_str == "" then
                -- Byte-identical rewrite: there is genuinely nothing to show. Say
                -- so plainly rather than emitting an empty section the reviewer
                -- would reasonably read as a broken tool.
                out = string.format("\n[SUCCESS]: %s file %s (%d bytes, %d lines).\n\n[NO CHANGE]: the written content is byte-identical to what was already on disk.",
                    verb, rel_path, #file_content, total_lines)
            else
                out = string.format("\n[SUCCESS]: %s file %s (%d bytes, %d lines).\n\n--- UNIFIED DIFF ---\n%s",
                    verb, rel_path, #file_content, total_lines, diff_str)
            end
            -- [MS-DIFF-ARTIFACT] Truncate the WHOLE string, never the bare diff.
            -- utils.preserve_diff_truncate recognises a diff via the
            -- '\n--- UNIFIED DIFF ---\n' sentinel (strings.split_off_diff); a
            -- bare compute_diff result opens with '--- <label>' and would fall
            -- through to a plain head-slice, reintroducing the exact defect.
            if #out > ARTIFACT_BUDGET then
                out = utils.preserve_diff_truncate(out, ARTIFACT_BUDGET)
            end
            return { output = out, signal = "MUTATION_SUCCESS" }
        else
            return { output = "\n[DISK ERROR]: " .. tostring(w_err) }
        end
    end,
    CREATE_FILE_MANIFEST.multi_stage_docs,
    CREATE_FILE_MANIFEST)
end
return { register = register }