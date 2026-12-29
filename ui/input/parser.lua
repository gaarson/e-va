-- ui/input/parser.lua
-- ============================================================================
-- BYTE PROCESSOR 
-- ============================================================================
local strings = require('utils.strings')
local history = require('ui.input.history')

-- [KEYBINDINGS] Optional user bindings for NON-PROTECTED control bytes.
-- Loaded lazily and defensively: when the module is missing (specs stub it out)
-- or raises, we simply fall through to the builtin branch chain below, so the
-- default behaviour stays byte-identical.
local function key_registry()
    local ok, mod = pcall(require, 'key_registry')
    if ok and type(mod) == 'table' then return mod end
    return nil
end

--- Consult user keybindings for a raw control byte.
-- Returns (action, consumed): the action string to honour
-- ('redraw'|'submit'|'cancel'|...) plus whether the byte was consumed,
-- or (nil, false) when nothing is bound / the byte is protected / the
-- handler failed. A handler may consume a byte without an action
-- ({ consumed = true }), which must suppress the builtin chain below.
-- NEVER raises.
local function user_binding_action(b, state, utf8, term_width)
    local reg = key_registry()
    if not reg or type(reg.dispatch_for_byte) ~= 'function' then return nil, false end
    local ok, action, consumed = pcall(reg.dispatch_for_byte, b, state, utf8, term_width)
    if not ok then return nil, false end
    -- Defensive mirror of the registry's PROTECTED_BYTES: even a tampered
    -- registry can never steal a byte the interactive prompt depends on.
    if reg.PROTECTED_BYTES and reg.PROTECTED_BYTES[b] then return nil, false end
    if type(action) ~= 'string' then action = nil end
    return action, consumed == true
end

local M = {}

function M.process_byte(state, b, utf8, term_width)
    state.print_char = nil
    state.result = nil

    local lines       = state.lines
    local lines_below = state.lines_below
    local cur_line    = state.cur_line
    local cur_pos     = state.cur_pos
    local esc_state   = state.esc_state
    local esc_buf     = state.esc_buf

    local last_b = state.last_byte
    state.last_byte = b

    if esc_state == 3 then
        if b == 126 then  -- '~'
            local code = esc_buf
            state.esc_state = 0
            state.esc_buf = ""
            
            if code == "200" then return 'start_paste'
            elseif code == "201" then return 'end_paste'
            elseif code == "1" or code == "7" then
                state.cur_pos = 1
                return 'redraw'
            elseif code == "4" or code == "8" then
                state.cur_pos = utf8.char_count(cur_line) + 1
                return 'redraw'
            elseif code == "3" then  -- Delete
                if cur_pos <= utf8.char_count(cur_line) then
                    state.cur_line = utf8.remove_char_at(cur_line, cur_pos)
                    return 'redraw'
                elseif #lines_below > 0 then
                    local next_line = table.remove(lines_below, 1)
                    state.cur_line = cur_line .. next_line
                    return 'redraw'
                end
            end
        elseif b >= 48 and b <= 57 then  -- ASCII digits only
            state.esc_buf = esc_buf .. string.char(b)
        else
            state.esc_state = 0
            state.esc_buf = ""
        end
        return nil
    end

    if esc_state == 2 then
        state.esc_state = 0
        if b == 65 then  -- Up
            if #lines > 0 then
                table.insert(lines_below, 1, cur_line)
                state.cur_line = table.remove(lines)
                local ccount = utf8.char_count(state.cur_line)
                if state.cur_pos > ccount + 1 then state.cur_pos = ccount + 1 end
                return 'redraw'
            else
                if state.hist_idx == 0 then
                    state.hist_branch = cur_line
                    state.hist_branch_lines = {}
                    for _, l in ipairs(lines) do table.insert(state.hist_branch_lines, l) end
                    state.hist_branch_below = {}
                    for _, l in ipairs(lines_below) do table.insert(state.hist_branch_below, l) end
                    state.hist_idx = #history.items
                elseif state.hist_idx > 1 then
                    state.hist_idx = state.hist_idx - 1
                end
                
                if state.hist_idx > 0 and state.hist_idx <= #history.items then
                    local hist_str = history.items[state.hist_idx]
                    state.lines = {}
                    local start = 1
                    while true do
                        local pos = string.find(hist_str, '\n', start, true)
                        if not pos then
                            table.insert(state.lines, string.sub(hist_str, start))
                            break
                        end
                        table.insert(state.lines, string.sub(hist_str, start, pos - 1))
                        start = pos + 1
                    end
                    if #state.lines > 0 then state.cur_line = table.remove(state.lines) else state.cur_line = "" end
                    state.lines_below = {}
                    state.cur_pos  = utf8.char_count(state.cur_line) + 1
                end
                return 'redraw'
            end
        elseif b == 66 then  -- Down
            if #lines_below > 0 then
                table.insert(lines, cur_line)
                state.cur_line = table.remove(lines_below, 1)
                local ccount = utf8.char_count(state.cur_line)
                if state.cur_pos > ccount + 1 then state.cur_pos = ccount + 1 end
                return 'redraw'
            else
                if state.hist_idx > 0 then
                    if state.hist_idx < #history.items then
                        state.hist_idx = state.hist_idx + 1
                        local hist_str = history.items[state.hist_idx]
                        state.lines = {}
                        local start = 1
                        while true do
                            local pos = string.find(hist_str, '\n', start, true)
                            if not pos then table.insert(state.lines, string.sub(hist_str, start)); break end
                            table.insert(state.lines, string.sub(hist_str, start, pos - 1))
                            start = pos + 1
                        end
                        if #state.lines > 0 then state.cur_line = table.remove(state.lines) else state.cur_line = "" end
                        state.lines_below = {}
                        state.cur_pos  = utf8.char_count(state.cur_line) + 1
                    else
                        state.hist_idx = 0
                        state.cur_line = state.hist_branch or ""
                        state.lines = state.hist_branch_lines or {}
                        state.lines_below = state.hist_branch_below or {}
                        state.cur_pos  = utf8.char_count(state.cur_line) + 1
                    end
                    return 'redraw'
                end
            end
        elseif b == 67 then  -- Right
            if cur_pos <= utf8.char_count(cur_line) then
                state.cur_pos = cur_pos + 1
                return 'redraw'
            elseif #lines_below > 0 then
                table.insert(lines, cur_line)
                state.cur_line = table.remove(lines_below, 1)
                state.cur_pos = 1
                return 'redraw'
            end
        elseif b == 68 then  -- Left
            if cur_pos > 1 then
                state.cur_pos = cur_pos - 1
                return 'redraw'
            elseif #lines > 0 then
                table.insert(lines_below, 1, cur_line)
                state.cur_line = table.remove(lines)
                state.cur_pos = utf8.char_count(state.cur_line) + 1
                return 'redraw'
            end
        elseif b == 72 then  -- Home
            state.cur_pos = 1
            return 'redraw'
        elseif b == 70 then  -- End
            state.cur_pos = utf8.char_count(cur_line) + 1
            return 'redraw'
        elseif b >= 48 and b <= 57 then
            state.esc_state = 3
            state.esc_buf = string.char(b)
        elseif b == 91 then
            state.esc_state = 2
        end
        return nil
    end

    if esc_state == 1 then
        state.esc_state = 0
        if b == 91 then state.esc_state = 2
        elseif b == 79 then state.esc_state = 2 end
        return nil
    end

    -- [KEYBINDINGS] User bindings win over the builtins for every byte that is
    -- NOT engine-owned (see key_registry.PROTECTED_BYTES). With no user file
    -- present this returns (nil, false) immediately and the chain below is
    -- unchanged. A consumed byte with no action returns nil here, which
    -- suppresses the builtin chain instead of falling through to it.
    do
        local action, consumed = user_binding_action(b, state, utf8, term_width)
        if consumed then return action end
    end

    if b == 27 then  -- ESC
        state.esc_state = 1
        return nil
    elseif b == 3 then  -- Ctrl+C
        return 'cancel'
    elseif b == 4 then  -- Ctrl+D: submit
        if state.cur_line ~= "" then table.insert(lines, state.cur_line) end
        state.cur_line = ""
        for _, l in ipairs(lines_below) do table.insert(lines, l) end
        state.lines_below = {}
        state.result = table.concat(lines, '\n')
        local trimmed = strings.trim(state.result)
        if trimmed ~= '' then history.save(state.result) end
        return 'submit'
    elseif b == 13 or b == 10 then  -- Enter
        if b == 10 and last_b == 13 then return nil end
        
        local prefix = string.sub(cur_line, 1, utf8.byte_pos_of_char(cur_line, cur_pos) - 1)
        local suffix = string.sub(cur_line, utf8.byte_pos_of_char(cur_line, cur_pos))
        
        table.insert(lines, prefix)
        state.cur_line = suffix
        state.cur_pos  = 1
        state.hist_idx = 0
        state.hist_branch = nil
        return 'redraw'
    elseif b == 127 or b == 8 then  -- Backspace
        if cur_pos > 1 then
            state.cur_line = utf8.remove_char_at(cur_line, cur_pos - 1)
            state.cur_pos  = cur_pos - 1
            return 'redraw'
        elseif #lines > 0 then
            local prev = table.remove(lines)
            state.cur_pos = utf8.char_count(prev) + 1
            state.cur_line = prev .. cur_line
            return 'redraw'
        end
        return nil
    elseif b == 1 then  -- Ctrl+A: move to beginning of line
        state.cur_pos = 1
        return 'redraw'
    elseif b == 5 then  -- Ctrl+E: move to end of line
        state.cur_pos = utf8.char_count(cur_line) + 1
        return 'redraw'
    elseif b == 23 then -- Ctrl+W: delete previous word
        local new_line, new_pos = utf8.delete_word_before(cur_line, cur_pos)
        state.cur_line = new_line
        state.cur_pos  = new_pos
        return 'redraw'
    elseif b == 11 then -- Ctrl+K: kill to end of line
        state.cur_line = string.sub(cur_line, 1, utf8.byte_pos_of_char(cur_line, cur_pos) - 1)
        return 'redraw'
    elseif b == 21 then -- Ctrl+U: clear the whole line
        state.cur_line = ""
        state.cur_pos  = 1
        return 'redraw'
    elseif b == 12 then -- Ctrl+L: force a full redraw
        return 'redraw'
    elseif b >= 32 and b < 127 then
        if state.hist_idx > 0 then state.hist_idx = 0; state.hist_branch = nil end
        state.cur_line = utf8.insert_char_at(cur_line, cur_pos, string.char(b))
        state.cur_pos = cur_pos + 1
        return 'redraw'
    elseif b >= 128 then
        return 'multibyte_pending'
    end
    return nil
end

function M.process_sequence(state, bytes, utf8, term_width)
    if #bytes > 0 and bytes:byte(1) >= 128 then
        if state.hist_idx > 0 then state.hist_idx = 0; state.hist_branch = nil end
        state.cur_line = utf8.insert_char_at(state.cur_line, state.cur_pos, bytes)
        state.cur_pos = state.cur_pos + 1
        return 'redraw'
    end
    local last_action = nil
    for i = 1, #bytes do
        last_action = M.process_byte(state, bytes:byte(i), utf8, term_width)
    end
    return last_action
end

return M