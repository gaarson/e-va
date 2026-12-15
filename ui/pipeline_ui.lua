local colors = require('ui.colors')
local command_parser = require('ui.command_parser')
local input = require('ui.input')
local M = {}
function M.start_hitl_session(target_agent)
    print('\n' .. colors.cyan .. '=== HUMAN-IN-THE-LOOP (HITL) SESSION ===' .. colors.reset)
    print('Type or paste your message freely (supports multiline).')
    print('Press Ctrl+D to submit. Press Ctrl+C to cancel.')
    -- [CUSTOM COMMANDS] Append user-defined command names (.e-va-conf/custom_commands.lua).
    -- The base hint string stays byte-identical when nothing is registered.
    local custom_names = nil
    if type(command_parser.get_custom_command_names) == 'function' then
        local ok, names = pcall(command_parser.get_custom_command_names)
        if ok and names then custom_names = names end
    end
    if custom_names then
        print('Commands: /go, /back, /mode <stage>, /exit, /status, /help, ' .. custom_names)
    else
        print('Commands: /go, /back, /mode <stage>, /exit, /status, /help')
    end
end
function M.get_user_input(target_agent)
    local prompt = string.format('\n%s>>> USER -> %s:%s', colors.cyan, target_agent, colors.reset)
    local result = input.read_text(prompt, nil)
    return result
end
function M.print_help()
    print(colors.dim .. 'Available commands:' .. colors.reset)
    print('  /go       - Move to the next pipeline stage')
    print('  /back     - Move back to the previous stage')
    print('  /exit     - Abort execution')
    print('  /mode <s> - Switch to stage <s>')
    print('  /status   - Show current status')
    print('  /messages - Dump current LLM request messages to console')
    print('  /help     - Show this help message')
    -- [CUSTOM COMMANDS] Print ONLY the user-defined section; the builtin lines above are
    -- untouched. Guarded because specs may stub ui.command_parser with a minimal table.
    if type(command_parser.get_custom_help_section) == 'function' then
        local ok, section = pcall(command_parser.get_custom_help_section)
        if ok and section then
            print(section)
        end
    end
end
function M.parse_command(input, config)
    return command_parser.parse(input, config)
end
return M