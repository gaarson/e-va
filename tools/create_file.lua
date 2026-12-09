local utils = require("utils")
local CREATE_FILE_MANIFEST = {
    is_mutation = true,
    args_format = 'raw: <path> on the first line, then the full file content verbatim',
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
        if output:find("[DISK ERROR]", 1, true) then return false, 'Disk error during file creation' end
        if output:find("[MCP EXECUTION ERROR]", 1, true) then return false, 'MCP execution error' end
        if output:find("[ERROR]", 1, true) then return false, 'File creation error' end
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
    registry.register("create_file", "Creates a new file (or overwrites existing). Auto-creates parent directories. Creates .bak backup if file already exists. Multi-stage: use short-form create_file:file/path for MS pipeline.", "||| COMMAND |||\ncreate_file:src/new_module.lua\n\nlocal M = {}\nreturn M\n||| END_COMMAND |||\n\nFORMAT:\n- Line 1 after create_file: = file path.\n- All remaining lines = file content (verbatim, no fences).\n\nBEHAVIOR:\n- Auto-creates parent directories (mkdir -p).\n- If file exists: creates .bak backup (if config.CREATE_BACKUPS ~= false), then overwrites.\n- On success: signal MUTATION_SUCCESS.\n- MS SHORT-FORM: create_file:file/path (no content) -> routes to multi-stage pipeline.", function(args, ctx, agent_name)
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
                    return { output = "\n[SECURITY DENY]: path '" .. path .. "' escapes PROJECT_ROOT.", signal = "DENIED" }
                end
                rel_path = utils.normalize_path(root, path)
                if rel_path:match("^%.%.") or rel_path:find("/%.%.") then
                    return { output = "\n[SECURITY DENY]: path '" .. path .. "' escapes PROJECT_ROOT.", signal = "DENIED" }
                end
                full_path = root .. "/" .. rel_path
            end
        end
        -- Create parent directories if needed
        local dir = full_path:match("(.+)/[^/]+$")
        if dir then
            os.execute(string.format("mkdir -p '%s'", dir))
        end
        if ctx.config.CREATE_BACKUPS ~= false and utils.file_exists(full_path) then
            utils.copy_file(full_path, full_path .. ".bak")
        end
        local w_ok, w_err = utils.write_file(full_path, file_content)
        if w_ok then
            ctx:add_file(rel_path, file_content)
            ctx.file_states[rel_path] = "CREATED" -- [MSV6:state-vocab]
            if ctx.mark_file_mutated then ctx:mark_file_mutated(rel_path) end -- [MSV6:dedup-invalidation]
            local preview = #file_content > 4000 and (file_content:sub(1, 4000) .. '\n...[truncated]') or file_content
            return { output = string.format("\n[SUCCESS]: Created file %s (%d bytes).\n\n--- FILE CONTENT ---\n%s", rel_path, #file_content, preview), signal = "MUTATION_SUCCESS" }
        else
            return { output = "\n[DISK ERROR]: " .. tostring(w_err) }
        end
    end,
    CREATE_FILE_MANIFEST.multi_stage_docs,
    CREATE_FILE_MANIFEST)
end
return { register = register }