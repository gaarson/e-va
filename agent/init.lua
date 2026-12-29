local utils = require("utils")
local logger = require("logger")
local ContextFlow = require("context_flow")
local tools = require("tools")
local os = require("os")
local status_server = require("status_server")
local json_logger = require("json_logger")
local ui = require("ui")


-- Submodules

local config_loader = require("agent.config")
local state_mgr = require("agent.state")
local cli_parser = require("agent.cli")
local custom_tools_loader = require("agent.custom_tools")
local custom_commands_loader = require("agent.custom_commands")
-- [KEYBINDINGS] User-defined keyboard bindings (chat-mode control bytes and the
-- stream-time interrupt trigger). Inert unless .e-va-conf/custom_keybindings.lua
-- exists; see config.KEYBINDINGS.
local custom_keybindings_loader = require("agent.custom_keybindings")
-- [STREAM-HANDLER] User-provided tap on streamed assistant TEXT (TTS etc.).
-- Inert unless .e-va-conf/stream_handler.lua exists; see config.STREAM_HANDLER.
local stream_handler_loader = require("agent.stream_handler")
local multi_stage = require("agent.multi_stage")
local turn_module = require("agent.turn")
local pipeline_module = require("agent.pipeline")
local task_module = require("agent.task")
local bootstrap_module = require("agent.bootstrap")
local dispatch_module = require("agent.dispatch")

local agent_home = os.getenv("AGENT_HOME") or "."
local project_root = os.getenv("PROJECT_ROOT") or "."


-- 1. Load Config
local config = assert(config_loader.load_config(agent_home, project_root, utils), "CRITICAL: Could not load config")
-- 1.2 Startup Diagnostics
local _env = {
    AGENT_HOME = os.getenv("AGENT_HOME"),
    PROJECT_ROOT = os.getenv("PROJECT_ROOT"),
    EVA_STATUS_PORT = os.getenv("EVA_STATUS_PORT"),
    LLM_BASE_URL = os.getenv("LLM_BASE_URL"),
    LLM_MODEL = os.getenv("LLM_MODEL"),
    LLM_API_KEY = os.getenv("LLM_API_KEY") or os.getenv("OPENAI_API_KEY"),
}
ui.diagnostics.print_startup_diagnostics(config, _env)
-- 1.5 Start Observability (Status Server + JSON Logger)
local status_port = tonumber(os.getenv("EVA_STATUS_PORT")) or 8080
status_server.start(status_port)
ui.printer.line(string.format("[OBSERVABILITY] Status server started on http://localhost:%d/status", status_port))
json_logger.init("INIT", 0, "startup")
-- Shutdown hook: clean up on exit + crash reporting
local orig_exit = os.exit
local _crash_report_printed = false
local function print_crash_report(code)
    if _crash_report_printed then return end
    _crash_report_printed = true
    local st = status_server._status or {}
    ui.crash_report.print_crash_report(code, st)
end
os.exit = function(code)
    if code ~= 0 then print_crash_report(code) end -- [MSV6:exit-report]
    status_server.stop()
    json_logger.flush()
    orig_exit(code)
end
-- SIGTERM/SIGINT handler: flush logs and print final status
local function _signal_handler(sig_name)
    ui.crash_report.print_signal_received(sig_name)
    json_logger.flush()
    status_server.stop()
    os.exit(128 + (#sig_name == 6 and 2 or 13)) -- SIGTERM=143, SIGINT=144
end
-- Register signal handlers via debug.sethook won't catch signals,
-- but we can use a background thread approach. For Lua 5.1, we rely on
-- the C-level signal handling. Instead, we set up a periodic check.
-- The most reliable approach in pure Lua is to override os.exit (done above)
-- and ensure json_logger/status_server flush on any exit path.
-- 2. Initialize ContextFlow
local ctx = ContextFlow.new(config.CONTEXT_FLOW, config)
local STATE_FILE = state_mgr.get_state_file_path(config)


-- 3. Initialize Tools & Patcher
tools.init(config)

local patcher_core = require("patcher_core")

if type(patcher_core.setup_sigint) == "function" then
    patcher_core.setup_sigint()
end


-- 4. Load Custom Tools
custom_tools_loader.load_custom_tools(config, require("tool_registry"), utils, ContextFlow, logger)
-- 4.5 Load Custom Commands (user-defined /slash commands, analogue of step 4)
custom_commands_loader.load_custom_commands(config, require("command_registry"), utils, logger)
-- 4.55 Load Custom Keybindings (user-defined keyboard bindings, analogue of step 4.5)
-- No handler file => nothing is registered and every key keeps its builtin meaning.
if not config.KEYBINDINGS or config.KEYBINDINGS.enabled ~= false then
    local ok_kb, kb_count = pcall(custom_keybindings_loader.load_custom_keybindings,
        config, require("key_registry"), utils, logger)
    if not ok_kb then
        -- Must never abort startup: a broken user file simply leaves defaults in place.
        logger.error("[CUSTOM KEYBINDINGS] load failed: " .. tostring(kb_count))
    end
end
-- 4.6 Load Stream Handler (optional tap on streamed model output)
-- Wraps utils.stream_token_printer ONCE so every existing printer call site
-- (turn.lua, stage_call.lua, recovery.lua) fans out to the handler untouched.
-- No handler file => nothing is wrapped and streaming is byte-identical.
do
    local ok_install, installed = pcall(stream_handler_loader.install, utils, config, logger)
    if not ok_install then
        -- Must never abort startup: a broken handler simply stays disabled.
        logger.error("[STREAM_HANDLER] install failed: " .. tostring(installed))
        ui.printer.line("[STREAM HANDLER] Disabled (load error) - default streaming behavior")
    elseif installed then
        local sh_cfg = config.STREAM_HANDLER or {}
        ui.printer.line(string.format("[STREAM HANDLER] Loaded %s", tostring(sh_cfg.path or ".e-va-conf/stream_handler.lua")))
    else
        stream_handler_loader.stub_default(logger)
        ui.printer.line("[STREAM HANDLER] Disabled (no handler file) - default streaming behavior")
    end
end
-- 5. Parse CLI Args
-- Since agent.init is loaded via require() from agent.lua, varargs (...) are empty.
-- Use the global arg table instead, skipping arg[0] (script name).
local cli_args = {}
for i = 1, #arg do
    cli_args[i] = arg[i]
end
local parsed = cli_parser.parse_args(cli_args, config, logger)
if parsed.is_debug then
    logger.set_debug(true)
end
-- 5.5 Apply the global security policy (governs interactive TTY AND non-TTY runs)
local sec_mode = (config.PIPELINE_SETTINGS and config.PIPELINE_SETTINGS.SHELL_SECURITY) or "auto_approve"
require("ui.security_prompt").set_security_mode(sec_mode)
logger.info(string.format("[SECURITY] Security policy: %s | TTY: %s", tostring(sec_mode), tostring(require("ui.tty").is_tty)))
-- 6. Handle Pipe Mode (Must be before session restoration)
if parsed.is_pipe then
    -- [MSV4:pipe-mode] interactive stages would consume stdin; convert to pipe mode
    for _, s in ipairs(config.PIPELINE or {}) do
        if s.mode == "interactive" then
            logger.info("[PIPE] Converting interactive stage '" .. tostring(s.stage) .. "' to pipe mode.")
            s.mode = "pipe"
        end
    end
    status_server.update_status({agent_name="PIPE", current_turn=0, current_stage="pipe_mode", stage_index=0, total_stages=0, state="running"})
    task_module.run_pipe_mode(ctx, config, utils, logger, pipeline_module.execute_pipeline, turn_module.run_agent_turn, STATE_FILE)
    status_server.update_status({state="idle"})
    return -- Exit after pipe mode finishes (or breaks)
end
-- 7. Load Instruction from task.txt if not provided
local instruction = parsed.instruction

if not instruction and not (ctx.config.TASKS and #ctx.config.TASKS > 0) then
    local task_path = config.PROJECT_ROOT .. '/.e-va-conf/task.txt'
    local task_content = utils.read_file_range(task_path)

    if task_content and task_content ~= '' then
        instruction = utils.trim(task_content)
    end
end


-- 7. Handle Session Restoration

local restored = state_mgr.restore_session(STATE_FILE, ctx, utils)


-- 8. Dispatch to correct mode

if not restored then
    local tasks_count = config.TASKS and #config.TASKS or 0
    local mode = dispatch_module.determine_mode({
        instruction = instruction,
        target_agent = parsed.target_agent,
        is_bootstrap = parsed.is_bootstrap,
        tasks_count = tasks_count,
    })

    if mode == "bootstrap" then
        bootstrap_module.run_bootstrap(config, ctx, logger, pipeline_module.execute_pipeline, turn_module.run_agent_turn, STATE_FILE)
    elseif mode == "single_task" then
        task_module.setup_and_run_task(parsed.start_file, instruction, nil, ctx, config, utils, logger, pipeline_module.execute_pipeline, turn_module.run_agent_turn, STATE_FILE)
    elseif mode == "batch" then
        dispatch_module.run_batch_tasks(ctx, config, utils, logger, ui, task_module, pipeline_module, turn_module, STATE_FILE)
    else
        ui.printer.line("Usage: eva [file] \"<instruction>\" OR define TASKS in .e-va-conf/config.lua")
        os.exit(1)
    end
else
    -- Restored Session: Execute Pipeline
    pipeline_module.execute_pipeline(ctx, config, logger, turn_module.run_agent_turn, STATE_FILE)
end
