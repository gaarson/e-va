-- agent/dispatch.lua
-- Extracted dispatch logic from agent/init.lua for testability.
-- Encapsulates mode selection, batch task loop, and instruction resolution.

local M = {}

--- Resolve a single task's instruction (inline or from file).
-- @param task table: { instruction?, instruction_file? }
-- @param cfg table: config with PROJECT_ROOT
-- @param u table: utils with read_file_range, trim
-- @param l table: logger with error
-- @return string|nil instruction, string|nil error
function M.resolve_task_instruction(task, cfg, u, l)
    local instr = task.instruction

    if task.instruction_file then
        local instr_path = cfg.PROJECT_ROOT .. "/.e-va-conf/" .. task.instruction_file
        local file_content = u.read_file_range(instr_path)

        if file_content then
            instr = u.trim(file_content)
            task.instruction = instr
        else
            l.error("IO_ERROR: Could not read instruction_file at " .. instr_path)
            return nil, "Missing instruction_file mapping"
        end
    end

    return instr, nil
end

--- Load global context from .e-va-conf/task.txt for batch mode.
-- @param config table: must have PROJECT_ROOT
-- @param utils table: must have read_file_range, trim
-- @return string (trimmed content or "")
function M.load_global_context(config, utils)
    local task_txt_path = config.PROJECT_ROOT .. "/.e-va-conf/task.txt"
    local task_txt_content = utils.read_file_range(task_txt_path)
    if task_txt_content and task_txt_content ~= "" then
        return utils.trim(task_txt_content)
    end
    return ""
end

--- Prepend global context wrapper to an instruction string.
-- @param global_context string: content from task.txt (may be "")
-- @param instr string: the task's own instruction
-- @return string: combined instruction
function M.prepend_global_context(global_context, instr)
    if global_context == "" then
        return instr
    end
    return "[GLOBAL CONTEXT]\n" .. global_context .. "\n[/GLOBAL CONTEXT]\n\n" .. instr
end

--- Determine which dispatch mode to use.
-- @param opts table: { instruction?, target_agent?, is_bootstrap?, tasks_count? }
-- @return string: "bootstrap" | "single_task" | "batch" | "usage_error"
function M.determine_mode(opts)
    if opts.is_bootstrap then
        return "bootstrap"
    elseif opts.instruction or opts.target_agent then
        return "single_task"
    elseif opts.tasks_count and opts.tasks_count > 0 then
        return "batch"
    else
        return "usage_error"
    end
end

--- Run the batch task loop.
-- @param ctx table: context object
-- @param config table: full config with TASKS, PIPELINE_SETTINGS
-- @param utils table: utils module
-- @param logger table: logger module
-- @param ui table: UI module (needs .progress.batch_task_header, .printer.line)
-- @param task_module table: needs .setup_and_run_task
-- @param pipeline_module table: needs .execute_pipeline
-- @param turn_module table: needs .run_agent_turn
-- @param state_file string: path to state file
function M.run_batch_tasks(ctx, config, utils, logger, ui, task_module, pipeline_module, turn_module, state_file)
    local tasks = ctx.config.TASKS or config.TASKS or {}
    if #tasks == 0 then return end

    logger.info(string.format("Batch processing initiated. Found %d tasks.", #tasks))

    -- Load global context from task.txt (applies to all batch tasks)
    local global_context = M.load_global_context(config, utils)
    if global_context ~= "" then
        logger.info("[BATCH] Global context loaded from task.txt (" .. #global_context .. " chars)")
    end

    for i, task in ipairs(tasks) do
        local instr, err = M.resolve_task_instruction(task, config, utils, logger)
        if err then
            logger.error(err)
            instr = "FATAL_MISSING_FILE"
        end

        -- Prepend global context if present
        instr = M.prepend_global_context(global_context, instr)

        ui.progress.batch_task_header(i, #tasks, task.file or "Global Context")

        local status, e = pcall(function()
            task_module.setup_and_run_task(
                task.file, instr, task.max_turns,
                ctx, config, utils, logger,
                pipeline_module.execute_pipeline,
                turn_module.run_agent_turn,
                state_file
            )
        end)

        if not status then
            logger.error("Task failed fatally: " .. tostring(e))
            if config.PIPELINE_SETTINGS and config.PIPELINE_SETTINGS.ABORT_ON_FATAL then
                ui.printer.line("\n[SYSTEM] Aborting batch execution due to fatal error in task " .. i)
                os.exit(1)
            end
        end

        ui.printer.line(string.format("\n=== FINISHED TASK [%d/%d] ===", i, #tasks))
    end
end

return M
