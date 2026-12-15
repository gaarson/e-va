local colors = require('ui.colors')
local strings = require('utils.strings')
local M = {}
--- [CUSTOM COMMANDS] Lazy, pcall-guarded accessor for the user-defined slash-command
--- registry (command_registry.lua). The require MUST stay lazy and guarded: this UI
--- module must never hard-depend on the registry, and a circular import or a broken
--- registry must degrade gracefully instead of breaking startup.
-- @return table|nil the registry module, or nil when unavailable
local function get_registry()
  local ok, r = pcall(require, 'command_registry')
  if ok and type(r) == 'table' then
    return r
  end
  return nil
end
M.COMMANDS = {
  ['/go'] = 'NEXT_STAGE',
  ['/back'] = 'PREV_STAGE',
  ['/exit'] = 'ABORT',
  ['/quit'] = 'ABORT',
  ['/status'] = 'STATUS',
  ['/help'] = 'HELP',
  ['/messages'] = 'MESSAGES',
  ['/discard'] = 'DISCARD',
}
M.HELP_TEXT = [[
Available commands:
  /go       - Move to the next pipeline stage
  /back     - Move back to the previous stage
  /exit     - Abort execution
  /quit     - Alias for /exit
  /mode <s> - Switch to stage <s>
  /status   - Show current status
  /messages - Dump current LLM request messages to console
  /discard  - Discard partial output and retry
  /help     - Show this help message
]]
--- Help text including any user-defined commands from .e-va-conf/custom_commands.lua.
-- CRITICAL CONTRACT: when the registry is unavailable or holds ZERO custom commands this
-- returns M.HELP_TEXT byte-for-byte, because ui/__tests__/test_command_parser.lua asserts
-- assert.equals(command_parser.HELP_TEXT, result.message) for /help.
-- @return string help text (builtin section, plus a 'Custom commands:' section when applicable)
function M.get_help_text()
  local registry = get_registry()
  if not registry or type(registry.list) ~= 'function' then
    return M.HELP_TEXT
  end
  local ok, list = pcall(registry.list)
  if not ok or type(list) ~= 'table' or #list == 0 then
    return M.HELP_TEXT
  end
  local lines = { M.HELP_TEXT, '', 'Custom commands:' }
  for _, cmd in ipairs(list) do
    table.insert(lines, string.format('  %s - %s', tostring(cmd.name), tostring(cmd.description or '')))
  end
  return table.concat(lines, '\n')
end
--- Only the 'Custom commands:' portion, or nil when nothing is registered.
-- Lets ui/pipeline_ui.lua show user commands without re-listing the builtin lines.
-- @return string|nil
function M.get_custom_help_section()
  local registry = get_registry()
  if not registry or type(registry.list) ~= 'function' then
    return nil
  end
  local ok, list = pcall(registry.list)
  if not ok or type(list) ~= 'table' or #list == 0 then
    return nil
  end
  local lines = { 'Custom commands:' }
  for _, cmd in ipairs(list) do
    table.insert(lines, string.format('  %s - %s', tostring(cmd.name), tostring(cmd.description or '')))
  end
  return table.concat(lines, '\n')
end
--- Comma-separated names of registered custom commands, or nil when none exist.
-- Used to extend the HITL hint line without changing it in the default case.
-- @return string|nil
function M.get_custom_command_names()
  local registry = get_registry()
  if not registry or type(registry.list) ~= 'function' then
    return nil
  end
  local ok, list = pcall(registry.list)
  if not ok or type(list) ~= 'table' or #list == 0 then
    return nil
  end
  local names = {}
  for _, cmd in ipairs(list) do
    table.insert(names, tostring(cmd.name))
  end
  return table.concat(names, ', ')
end
function M.parse(input, config)
  if not input then
    return { action = 'ABORT', message = 'User aborted the execution.' }
  end
  local trimmed = strings.trim(input)
  if trimmed == '' then
    return { action = 'SKIP', message = 'Empty input.' }
  end
  -- Extract first line for command matching (handles multiline input like "/go\n/go")
  local first_line = strings.trim(trimmed:match("^[^\r\n]*"))
  -- Check for exact command matches first
  if M.COMMANDS[first_line] then
    local action = M.COMMANDS[first_line]
    if action == 'NEXT_STAGE' then
      return { action = 'NEXT_STAGE', message = 'Moving to the next pipeline stage...' }
    elseif action == 'PREV_STAGE' then
      return { action = 'PREV_STAGE', message = 'Moving back to previous stage...' }
    elseif action == 'ABORT' then
      return { action = 'ABORT', message = 'User aborted the execution.' }
    elseif action == 'STATUS' then
      return { action = 'STATUS', message = 'Requesting status update.' }
    elseif action == 'HELP' then
      return { action = 'HELP', message = M.get_help_text() }
    elseif action == 'MESSAGES' then
      return { action = 'MESSAGES', message = 'Dumping current messages...' }
    elseif action == 'DISCARD' then
      return { action = 'DISCARD', message = 'Discarding partial output.' }
    end
  end
  -- Check for /mode <stage_name>
  local mode_match = first_line:match('^/mode%s+(.+)$')
  if mode_match then
    local mode_name = strings.trim(mode_match)
    if config and config.PIPELINE then
      for i, s in ipairs(config.PIPELINE) do
        if s.stage == mode_name then
          return { action = 'SWITCH_STAGE', target_idx = i, message = 'Switching to stage: ' .. mode_name }
        end
      end
    end
    return { action = 'ERROR', message = 'Stage \'' .. mode_name .. '\' not found in pipeline.' }
  end
  -- [CUSTOM COMMANDS] User-defined slash commands (.e-va-conf/custom_commands.lua).
  -- Checked AFTER every builtin (builtins always win) and BEFORE the MESSAGE fallback.
  -- Names are matched case-insensitively; the token is split off with the same
  -- first-whitespace-run rule that /mode uses. Any registry trouble degrades to the
  -- MESSAGE fallback below instead of crashing the pipeline.
  local cmd_token, cmd_rest = first_line:match('^(%S+)%s*(.*)$')
  if cmd_token then
    local ok_custom, custom = pcall(function()
      local registry = get_registry()
      if not registry or type(registry.is_registered) ~= 'function' then return nil end
      local name = cmd_token:lower()
      if not registry.is_registered(name) then return nil end
      local entry = (type(registry.get) == 'function') and registry.get(name) or nil
      local args = strings.trim(cmd_rest or '')
      return {
        action = 'CUSTOM_COMMAND',
        name = name,
        args = args,
        message = (entry and entry.desc) or name,
      }
    end)
    if ok_custom and custom then
      return custom
    end
  end
  -- Default: treat as a message (use full trimmed input for multiline support)
  return { action = 'MESSAGE', message = trimmed }
end
return M
