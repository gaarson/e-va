local status_server = require("status_server")
local ui = require("ui")
local tty = require("ui.tty")
local strings = require("utils.strings")
local command_parser = require("ui.command_parser")
local markers = require("protocol.markers") -- [AUDIT A1]
local M = {}
--- Resolves which agent a pipeline stage targets. Single source of truth: the
--- interactive (HITL) and pipe modes each carried their own copy of this chain,
--- so a precedence edit in one silently diverged from the other (AUDIT.md A2).
-- Priority is significant and locked by agent/__tests__/test_pipeline_stage_resolve.lua:
-- stage.agent (string) wins over stage.agents (table first element, then string).
function M.resolve_target_agent(stage)
    local target_agent = "ARCHITECT"
    if type(stage.agent) == "string" then target_agent = stage.agent
    elseif type(stage.agents) == "table" and type(stage.agents[1]) == "string" then target_agent = stage.agents[1]
    elseif type(stage.agents) == "string" then target_agent = stage.agents end
    return target_agent
end
--- Classifies user input into a pipeline action. Pure function, no side effects.
-- Returns a table with .action field (and optionally .target_idx, .message).
-- Actions: ABORT_DIRECT, NEXT_STAGE, PREV_STAGE, SWITCH_STAGE, STATUS, HELP,
--          MESSAGES, ABORT, SKIP, ERROR, MESSAGE
function M.classify_input(user_input, config)
    if not user_input or strings.trim(user_input) == "" or strings.trim(user_input) == "/exit" then
        return { action = "ABORT_DIRECT" }
    end
    return command_parser.parse(user_input, config)
end
--- [CUSTOM COMMANDS] Executes a user-defined slash command coming from
--- .e-va-conf/custom_commands.lua (see command_registry.lua).
-- HARD GUARANTEE: this never raises and never calls os.exit. A misbehaving handler
-- only prints its error, so the caller simply returns to the input loop.
-- Shared by BOTH the interactive and the pipe-mode pause branches so the two stay symmetric.
-- @param cmd table classification result with action == "CUSTOM_COMMAND"
-- @param ctx ContextFlow instance
-- @param config table effective config
function M.run_custom_command(cmd, ctx, config)
    local ok, err = pcall(function()
        local rok, registry = pcall(require, "command_registry")
        if not rok or type(registry) ~= "table" or type(registry.execute) ~= "function" then
            ui.print_error("Custom command registry is unavailable.")
            return
        end
        local result = registry.execute(cmd.name, cmd.args, ctx, config)
        if type(result) ~= "table" then
            result = { ok = true, output = tostring(result or "") }
        end
        local output = tostring(result.output or "")
        local failed = (result.ok == false) or (result.signal == "FAILURE") or (result.signal == "ERROR")
        if failed then
            ui.print_error(output ~= "" and output or ("Custom command " .. tostring(cmd.name) .. " failed."))
        elseif output ~= "" then
            ui.printer.line(output)
        end
    end)
    if not ok then
        ui.print_error("Custom command failed: " .. tostring(err))
    end
end
--- Executes the pipeline: iterates through stages, handles interactive/parallel/sequential modes,
--- handoff logic, and loop-back mechanism.
-- @param ctx: ContextFlow instance
-- @param config: Configuration table
-- @param logger: Logger instance
-- @param run_agent_turn_fn: Function reference to run_agent_turn (from turn module)
-- @param state_file: Path to state file for saving
function M.execute_pipeline(ctx, config, logger, run_agent_turn_fn, state_file)
    local turn = 1
    local MAX_TURNS = (config.PIPELINE_SETTINGS and config.PIPELINE_SETTINGS.MAX_TURNS) or 150
    local current_stage_idx = 1
    local last_active_agent = nil

    -- Helper: save state (atomic write via temp file + rename)
    local function save_state()
        local snap = ctx:snapshot()
        if not snap then return end
        local dir = state_file:match("(.*[/\\])")
        if dir then
            os.execute(string.format("mkdir -p '%s'", dir))
        end
        local tmp_file = state_file .. ".tmp"
        local ok, err = pcall(function()
            local f = io.open(tmp_file, "w")
            if not f then error("Cannot open temp file: " .. tostring(err)) end
            f:write(snap)
            f:close()
            -- Atomic rename
            os.rename(tmp_file, state_file)
        end)
        if not ok then
            logger.error(string.format("[STATE SAVE FAILED] %s", tostring(err)))
            -- Clean up temp file on failure
            os.execute(string.format("rm -f '%s'", tmp_file))
        end
    end

    while current_stage_idx <= #config.PIPELINE and turn < MAX_TURNS do
        status_server.poll()
        local stage = config.PIPELINE[current_stage_idx]
        logger.info(string.format("\n=== PIPELINE STAGE [%d/%d]: %s ===", current_stage_idx, #config.PIPELINE, tostring(stage.stage)))
        status_server.update_status({
            agent_name = last_active_agent or "unknown",
            current_turn = turn,
            current_stage = tostring(stage.stage),
            stage_index = current_stage_idx,
            total_stages = #config.PIPELINE,
            state = "running"
        })
        ui.print_stage_header(current_stage_idx, #config.PIPELINE, tostring(stage.stage))

        local stage_complete = false
        local transition_type = "forward"  -- "forward" | "backward" | "switch"
        -- Clear local history for new stage (but not knowledge base)
        while not stage_complete and turn < MAX_TURNS do
            turn = turn + 1
            status_server.poll()

            if stage.mode == "interactive" then
                -- [MSV11:resolve-agent] Resolution moved into M.resolve_target_agent (AUDIT.md A2).
                -- The last_active_agent seeding is reproduced VERBATIM: the original code assigned
                -- it BEFORE the if-chain ran, so it always captured the "ARCHITECT" default rather
                -- than the resolved agent. That is a real defect -- handoff builds its memo from
                -- config.AGENTS[last_active_agent], so interactive and pipe stages generate the
                -- memo for ARCHITECT even when CODER did the work -- but correcting it changes
                -- runtime behaviour and touches the handoff tests, which is outside this
                -- refactoring wave. Left in place and flagged for whoever picks up A10.
                last_active_agent = "ARCHITECT"
                local target_agent = M.resolve_target_agent(stage)
                logger.info(string.format("[INTERACTIVE MODE] Hooked to agent: %s", target_agent))
                ui.pipeline_ui.start_hitl_session(target_agent)
                while true do
                    local user_input = ui.pipeline_ui.get_user_input(target_agent)
                    local cmd = M.classify_input(user_input, config)
                    if cmd.action == "ABORT_DIRECT" then
                        ui.print_error("User aborted the execution.")
                        os.exit(0)
                    end
                    if cmd.action == "NEXT_STAGE" then
                        ui.print_success(cmd.message)
                        stage_complete = true
                        break
                    elseif cmd.action == "PREV_STAGE" then
                        if current_stage_idx > 1 then
                            ui.print_success(cmd.message)
                            current_stage_idx = current_stage_idx - 1
                            transition_type = "backward"
                            stage_complete = true
                            break
                        else
                            ui.print_warning("Cannot go back further.")
                        end
                    elseif cmd.action == "SWITCH_STAGE" then
                        ui.print_success(cmd.message)
                        current_stage_idx = cmd.target_idx
                        transition_type = "switch"
                        stage_complete = true
                        break
                    elseif cmd.action == "STATUS" then
                        local status_info = string.format("Turn: %d | Stage: %d/%d (%s) | Agent: %s",
                            turn, current_stage_idx, #config.PIPELINE,
                            tostring(stage.stage), last_active_agent or "none")
                        ui.printer.banner("[STATUS]", ui.colors.blue)
                        ui.printer.line("  " .. status_info)
                        ui.printer.line("")
                    elseif cmd.action == "HELP" then
                        ui.pipeline_ui.print_help()
                    elseif cmd.action == "MESSAGES" then
                        logger.log_final_dump(ctx, turn, target_agent, config.AGENTS[target_agent])
                    elseif cmd.action == "ABORT" then
                        ui.print_error(cmd.message or "User aborted the execution.")
                        os.exit(0)
                    elseif cmd.action == "SKIP" then
                        -- Empty input, just continue the loop
                    elseif cmd.action == "ERROR" then
                        ui.print_error(cmd.message)
                    elseif cmd.action == "CUSTOM_COMMAND" then
                        -- [CUSTOM COMMANDS] User-defined /slash command. Safe by construction:
                        -- run_custom_command() swallows every error and never exits the process.
                        M.run_custom_command(cmd, ctx, config)
                    elseif cmd.action == "MESSAGE" and strings.trim(user_input) ~= "" then
                        local hist_before = #(ctx.history[target_agent] or {})
                        ctx:add_message(target_agent, "user", user_input)
                        local sig = run_agent_turn_fn(target_agent, config.AGENTS[target_agent], turn, ctx, config, save_state)
                        local auto_loop_count = 0
                        local MAX_AUTO_LOOP = 420
                        -- Auto-loop: keep running agent while it executes commands (AUTO_LOOP signal)
                        while sig == "AUTO_LOOP" and auto_loop_count < MAX_AUTO_LOOP do
                            auto_loop_count = auto_loop_count + 1
                            turn = turn + 1
                            logger.info(string.format("[AUTO-LOOP %d/%d] Agent continuing execution...", auto_loop_count, MAX_AUTO_LOOP))
                            if auto_loop_count % 10 == 0 then
                                ui.printer.auto_loop_message(auto_loop_count, target_agent)
                            end
                            sig = run_agent_turn_fn(target_agent, config.AGENTS[target_agent], turn, ctx, config, save_state)
                        end
                        if auto_loop_count >= MAX_AUTO_LOOP then
                            ui.print_warning("Auto-loop limit (" .. MAX_AUTO_LOOP .. ") reached. Resuming user input.")
                        end
                        if sig == "PIPELINE_NEXT_STAGE" then
                            ui.print_warning("Agent requested next stage. Type '/go' to proceed.")
                        elseif sig == "ERROR" then
                            -- [MSV7:point-rollback] Remove ONLY the triggering user msg; preserve all
                            -- assistant responses and tool outputs from prior AUTO_LOOP turns.
                            local hist_now = ctx.history[target_agent] or {}
                            if #hist_now > hist_before and hist_now[hist_before + 1].role == "user" then
                                table.remove(hist_now, hist_before + 1)
                            end
                            -- Check for MS summaries to craft the right error message
                            local has_ms_summary = false
                            for i = hist_before + 1, #hist_now do
                                local c = hist_now[i].content
                                if type(c) == "string" and markers.find(c, "MULTI_STAGE") then -- [AUDIT A1]
                                    has_ms_summary = true
                                    break
                                end
                            end
                            if has_ms_summary then
                                ui.print_error("Turn failed. Engine summaries preserved (state may be partially changed). Your message was not consumed; rephrase or continue.")
                            else
                                ui.print_error("Received empty/error response from LLM. Your message was not consumed. Please try again.")
                            end
                        elseif sig == nil then
                            -- CONVERSATION (nil): normal chat response, no command executed
                            turn = turn + 1
                        end
                        -- AUTO_LOOP already handled above
                    end
                    io.write("\n")
                end
            elseif stage.mode == "pipe" then
                -- [PIPE-MODE] Autonomous start + interactive pause.
                -- Phase 1: Agent runs autonomously (AUTO_LOOP).
                -- Phase 2: Interactive pause — user controls stage transitions.
                -- [MSV11:resolve-agent] Same extraction as the interactive branch (AUDIT.md A2);
                -- the pre-resolution last_active_agent seeding is preserved verbatim there and
                -- here alike. See the note in the interactive branch before changing either.
                last_active_agent = "ARCHITECT"
                local target_agent = M.resolve_target_agent(stage)
                logger.info(string.format("[PIPE MODE] Executing agent: %s", target_agent))
                -- PHASE 1: Autonomous execution
                local sig = run_agent_turn_fn(target_agent, config.AGENTS[target_agent], turn, ctx, config, save_state)
                local auto_loop_count = 0
                local MAX_AUTO_LOOP = 420
                while sig == "AUTO_LOOP" and auto_loop_count < MAX_AUTO_LOOP do
                    auto_loop_count = auto_loop_count + 1
                    turn = turn + 1
                    logger.info(string.format("[PIPE AUTO-LOOP %d/%d] Agent '%s' continuing...", auto_loop_count, MAX_AUTO_LOOP, target_agent))
                    if auto_loop_count % 10 == 0 then
                        ui.printer.auto_loop_message(auto_loop_count, target_agent)
                    end
                    sig = run_agent_turn_fn(target_agent, config.AGENTS[target_agent], turn, ctx, config, save_state)
                end
                if auto_loop_count >= MAX_AUTO_LOOP then
                    logger.warn(string.format("[PIPE] Auto-loop limit (%d) reached for agent '%s'.", MAX_AUTO_LOOP, target_agent))
                end
                -- Handle fatal errors from Phase 1
                if sig == "ERROR" then
                    logger.error(string.format("[PIPE] Agent '%s' returned ERROR.", target_agent))
                    if config.PIPELINE_SETTINGS and config.PIPELINE_SETTINGS.ABORT_ON_FATAL then
                        status_server.update_status({state="aborted"})
                        ui.print_fatal_block({ Error = "Pipe agent error", Agent = target_agent, Turn = tostring(turn) })
                        os.exit(1)
                    end
                end
                -- [DEFECT 1 FIX] Phase 2 is gated on a real TTY. Without one, ui.pipeline_ui.get_user_input
                -- -> ui.input.read_text reads the SAME stdin as agent/task.lua's run_pipe_mode loop and
                -- steals the orchestrator's next task (and a stray blank line aborts with exit code 0).
                -- Converted stages must never wait for user input between turns (docs/docker-pipe-etc.md).
                if not tty.is_tty then
                    logger.info(string.format("[PIPE] No TTY: skipping interactive pause for agent '%s'.", target_agent))
                    stage_complete = true
                end
                if tty.is_tty then
                -- PHASE 2: Interactive pause
                ui.printer.banner("[PIPE PAUSE]", ui.colors.cyan)
                ui.printer.line(string.format("Agent '%s' finished. Type /go to proceed, or send a message to continue.", target_agent))
                ui.pipeline_ui.start_hitl_session(target_agent)
                while not stage_complete do
                    local user_input = ui.pipeline_ui.get_user_input(target_agent)
                    local cmd = M.classify_input(user_input, config)
                    if cmd.action == "ABORT_DIRECT" then
                        ui.print_error("User aborted the execution.")
                        os.exit(0)
                    elseif cmd.action == "NEXT_STAGE" then
                        ui.print_success(cmd.message)
                        stage_complete = true
                        break
                    elseif cmd.action == "PREV_STAGE" then
                        if current_stage_idx > 1 then
                            ui.print_success(cmd.message)
                            current_stage_idx = current_stage_idx - 1
                            transition_type = "backward"
                            stage_complete = true
                            break
                        else
                            ui.print_warning("Cannot go back further.")
                        end
                    elseif cmd.action == "SWITCH_STAGE" then
                        ui.print_success(cmd.message)
                        current_stage_idx = cmd.target_idx
                        transition_type = "switch"
                        stage_complete = true
                        break
                    elseif cmd.action == "STATUS" then
                        local status_info = string.format("Turn: %d | Stage: %d/%d (%s) | Agent: %s",
                            turn, current_stage_idx, #config.PIPELINE,
                            tostring(stage.stage), last_active_agent or "none")
                        ui.printer.banner("[STATUS]", ui.colors.blue)
                        ui.printer.line("  " .. status_info)
                        ui.printer.line("")
                    elseif cmd.action == "HELP" then
                        ui.pipeline_ui.print_help()
                    elseif cmd.action == "MESSAGES" then
                        logger.log_final_dump(ctx, turn, target_agent, config.AGENTS[target_agent])
                    elseif cmd.action == "ABORT" then
                        ui.print_error(cmd.message or "User aborted the execution.")
                        os.exit(0)
                    elseif cmd.action == "SKIP" then
                        -- Empty input: just continue waiting
                    elseif cmd.action == "ERROR" then
                        ui.print_error(cmd.message)
                    elseif cmd.action == "CUSTOM_COMMAND" then
                        -- [CUSTOM COMMANDS] Symmetric with the interactive branch: same helper,
                        -- same guarantees (no raise, no os.exit), then back to the pause loop.
                        M.run_custom_command(cmd, ctx, config)
                    elseif cmd.action == "MESSAGE" and strings.trim(user_input) ~= "" then
                        -- Send message to agent, trigger new autonomous round
                        ctx:add_message(target_agent, "user", user_input)
                        local new_sig = run_agent_turn_fn(target_agent, config.AGENTS[target_agent], turn, ctx, config, save_state)
                        local new_auto_loop = 0
                        while new_sig == "AUTO_LOOP" and new_auto_loop < MAX_AUTO_LOOP do
                            new_auto_loop = new_auto_loop + 1
                            turn = turn + 1
                            logger.info(string.format("[PIPE AUTO-LOOP %d/%d] Agent '%s' continuing...", new_auto_loop, MAX_AUTO_LOOP, target_agent))
                            if new_auto_loop % 10 == 0 then
                                ui.printer.auto_loop_message(new_auto_loop, target_agent)
                            end
                            new_sig = run_agent_turn_fn(target_agent, config.AGENTS[target_agent], turn, ctx, config, save_state)
                        end
                        if new_sig == "ERROR" then
                            logger.error(string.format("[PIPE] Agent '%s' returned ERROR after user message.", target_agent))
                            if config.PIPELINE_SETTINGS and config.PIPELINE_SETTINGS.ABORT_ON_FATAL then
                                status_server.update_status({state="aborted"})
                                ui.print_fatal_block({ Error = "Pipe agent error", Agent = target_agent, Turn = tostring(turn) })
                                os.exit(1)
                            end
                        end
                        -- Return to pause loop (show banner again)
                        ui.printer.line(string.format("[PIPE PAUSE] Agent '%s' finished. Type /go to proceed, or send a message to continue.", target_agent))
                    end
                    io.write("\n")
                end
                end
            elseif stage.mode == "parallel" then
                -- [MSV4:parallel-fix] coroutines are synchronous here; correct done-accounting, no double decrement
                local threads = {}
                for _, a_name in ipairs(stage.agents or {}) do
                    local agent_name = tostring(a_name)
                    last_active_agent = agent_name
                    local co = coroutine.create(function()
                        return run_agent_turn_fn(agent_name, config.AGENTS[agent_name], turn, ctx, config, save_state)
                    end)
                    table.insert(threads, { name = agent_name, co = co, done = false })
                end
                local remaining = #threads
                while remaining > 0 do
                    for _, th in ipairs(threads) do
                        if not th.done then
                            if coroutine.status(th.co) == "dead" then
                                th.done = true
                                remaining = remaining - 1
                            else
                                local ok, sig = coroutine.resume(th.co)
                                if not ok then
                                    logger.error(string.format("[PARALLEL] Agent '%s' crashed: %s", th.name, tostring(sig)))
                                    th.done = true
                                    remaining = remaining - 1
                                elseif sig == "PIPELINE_NEXT_STAGE" then
                                    stage_complete = true
                                    remaining = 0
                                    break
                                elseif sig == "ERROR" then
                                    logger.error(string.format("[PARALLEL] Agent '%s' returned ERROR.", th.name))
                                end
                                if coroutine.status(th.co) == "dead" and not th.done then
                                    th.done = true
                                    remaining = remaining - 1
                                end
                            end
                        end
                    end
                end
            else
                -- Sequential mode
                for _, a_name in ipairs(stage.agents or {}) do
                    local agent_name = tostring(a_name)
                    last_active_agent = agent_name
                    local sig = run_agent_turn_fn(agent_name, config.AGENTS[agent_name], turn, ctx, config, save_state)
                    if sig == "PIPELINE_NEXT_STAGE" then
                        stage_complete = true
                        break
                    end
                    -- [MSV3:seq-error] a dead agent must not burn MAX_TURNS in sequential mode
                    if sig == "ERROR" then
                        logger.error(string.format("[PIPELINE] Agent '%s' returned ERROR in sequential stage.", agent_name))
                        if config.PIPELINE_SETTINGS and config.PIPELINE_SETTINGS.ABORT_ON_FATAL then
                            status_server.update_status({state="aborted"})
                            ui.print_fatal_block({ Error = "Sequential agent error", Agent = agent_name, Turn = tostring(turn) })
                            os.exit(1)
                        else
                            ui.print_warning("Sequential agent error; advancing to next stage (ABORT_ON_FATAL=false).")
                            stage_complete = true
                            break
                        end
                    end
                end
            end
        end
        if turn >= MAX_TURNS then
            status_server.update_status({state = "aborted"})
            ui.print_fatal_block({ Error = "Max turns reached", Turns = tostring(MAX_TURNS) })
            os.exit(1)
        end
        if stage_complete then
            if transition_type == "forward" then
                -- Handoff logic before forward stage transition
                if config.HANDOFF and config.HANDOFF.enabled and last_active_agent then
                    local agent_cfg = config.AGENTS[last_active_agent]
                    -- generate_handoff_memo() already embeds ctx.handoff_memo inside an
                    -- <architect_instructions> block, so re-wrapping it here duplicated
                    -- the architect's text twice in every downstream prompt.
                    local memo = ctx:generate_handoff_memo(last_active_agent, agent_cfg)
                    ctx:set_handoff_memo(memo)
                    ctx:clear_history_for_stage(config.HANDOFF.clear_history)
                    ui.printer.highlight(string.format("[HANDOFF] Generated memo for agent '%s'. Strategy: %s", last_active_agent, config.HANDOFF.clear_history), ui.colors.cyan)
                    -- NOTE: inject_handoff_files() below already resolves the file set via
                    -- get_handoff_files(), which always lists execution_plan targets first.
                    -- The former standalone call under auto_load_plan_files only discarded
                    -- its return value, so it has been removed. auto_load_plan_files is now
                    -- honoured by the guard below instead: it keeps plan targets flowing even
                    -- when every pass_* flag is off (get_handoff_files() adds plan targets
                    -- unconditionally, so the guard is the only thing that could block them).
                    -- Inject files into context of next stage
                    if config.HANDOFF.pass_knowledge_base or config.HANDOFF.pass_pinned_files
                       or config.HANDOFF.pass_requested_files or config.HANDOFF.auto_load_plan_files then
                        local next_agent = config.PIPELINE[current_stage_idx + 1] and config.PIPELINE[current_stage_idx + 1].agents[1] or "CODER"
                        ctx:inject_handoff_files(next_agent)
                    end
                end
                current_stage_idx = current_stage_idx + 1
                -- Loop-back mechanism: if we've exceeded the pipeline, search backwards for an interactive stage
                if current_stage_idx > #config.PIPELINE then
                    local interactive_idx = nil
                    for i = #config.PIPELINE, 1, -1 do
                        if config.PIPELINE[i].mode == "interactive" then
                            interactive_idx = i
                            break
                        end
                    end
                    if interactive_idx then
                        logger.info(string.format("[LOOP-BACK] Pipeline completed. Resuming at interactive stage #%d: %s", interactive_idx, config.PIPELINE[interactive_idx].stage))
                        current_stage_idx = interactive_idx
                    else
                        logger.info("[PIPELINE] No interactive stage found. Terminating pipeline.")
                    end
                end
            else
                -- backward/switch: transition without handoff or increment
                logger.info(string.format("[TRANSITION] %s -> stage %d (%s)", transition_type, current_stage_idx, tostring(config.PIPELINE[current_stage_idx].stage)))
            end
        end
    end
    status_server.update_status({state = "finished"})
    ui.print_success("Pipeline execution finished entirely.")
    os.remove(state_file)
end

return M