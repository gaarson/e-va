-- ui/input.lua
local colors  = require('ui.colors')
local strings = require('utils.strings')
local tty     = require('ui.tty')

local utf8mod      = require('ui.input.utf8')
local histmod      = require('ui.input.history')
local tty_control  = require('ui.input.tty_control')
local render       = require('ui.input.render')
local parser       = require('ui.input.parser')

local M = {}

-- ============================================================================
-- RE-EXPORTS (tests reach these directly)
-- ============================================================================
M._utf8            = utf8mod
M._history_module  = histmod
M._process_byte    = parser.process_byte
M._process_sequence = parser.process_sequence

-- ============================================================================
-- TTY CONTROL
-- ============================================================================
function M.flush_input()
    tty_control.flush_input()
end

-- ============================================================================
-- READ TEXT
-- ============================================================================
function M.read_text(prompt, prompt_color)
    prompt_color = prompt_color or colors.cyan
    local utf8 = M._utf8

    if not tty.is_tty then
        io.write(prompt_color .. prompt .. colors.reset)
        io.write(colors.dim .. ' (empty line = submit, Ctrl+C cancel)' .. colors.reset .. '\n')
        io.stdout:flush()
        local lines = {}
        while true do
            local line = io.read('*l')
            if line == nil then break end
            -- Empty line after at least one non-empty line = submit (pipe mode analog of Ctrl+D)
            if line == '' and #lines > 0 then
                break
            end
            table.insert(lines, line)
        end
        local result = table.concat(lines, '\n')
        local trimmed = strings.trim(result)
        if trimmed ~= '' then
            M._history_module.save(result)
            return result
        end
        return ""  
    end

    tty_control.raw_enable()
    local ok, result = pcall(function()
        -- Промпт печатается дважды: при старте и после полного сброса экрана,
        -- поэтому он вынесен в переиспользуемую функцию.
        local HINT = ' (Ctrl+D submit, Ctrl+C cancel)'
        local function write_prompt()
            io.write('\27[?2004h')
            io.write(prompt_color .. prompt .. colors.reset)
            io.write(colors.dim .. HINT .. colors.reset .. '\r\n')
            io.stdout:flush()
        end
        write_prompt()
        local term_width, term_height = tty_control.get_term_size()

        local state = {
            lines       = {},
            lines_below = {},
            cur_line    = "",
            cur_pos     = 1,
            esc_state   = 0,
            esc_buf     = "",
            hist_idx    = 0,
            hist_branch = nil,
            scroll_top  = 1,
            last_byte   = nil,
            is_pasting  = false,
            drawn_rows  = 0,
            drawn_cursor_row = 1,
        }
        -- Размер мог измениться (split/zoom в tmux) между нажатиями, поэтому
        -- перечитываем его перед каждым кадром. При сбое 'stty size' остаёмся
        -- на последней известной геометрии, а не прыгаем в 80x24.
        local function refresh_size()
            local w, h = tty_control.get_term_size(term_width, term_height)
            term_width, term_height = w, h
        end
        -- The prompt+hint line wraps on narrow panes (tmux split), so it can eat
        -- more than one physical row. Reserve exactly what it occupies, otherwise
        -- the window reaches the pane bottom and the terminal scrolls itself.
        local function reserved_rows()
            return render.prompt_rows(prompt .. HINT, term_width)
        end
        local function draw_frame()
            render.full_redraw(state, term_width, term_height, reserved_rows())
        end
        local function redraw()
            refresh_size()
            draw_frame()
        end
        -- Geometry changed under us (tmux split/zoom): the old frame cannot be
        -- erased with relative moves, so wipe the pane and restart from a known
        -- absolute state instead of painting over stale remnants.
        local function hard_reset()
            render.hard_clear()
            state.drawn_rows = 0
            state.drawn_cursor_row = 1
            state.scroll_top = 1
            write_prompt()
            draw_frame()
        end
        local function repaint()
            refresh_size()
            if render.needs_hard_reset(state, term_width, term_height) then
                hard_reset()
            else
                draw_frame()
            end
        end
        -- Первичная отрисовка пустой строки ввода
        redraw()

        while true do
            local ch = io.read(1)
            if ch == nil then break end
            if ch == '' then
                -- empty read, skip
            else
                local b = ch:byte(1)
                if b then
                    if b >= 128 then
                        local expected_len
                        if b < 0xE0 then expected_len = 2
                        elseif b < 0xF0 then expected_len = 3
                        else expected_len = 4 end
                        local char_bytes = string.char(b)
                        for i = 2, expected_len do
                            local nb = io.read(1)
                            if nb then char_bytes = char_bytes .. nb else break end
                        end
                        local action = M._process_sequence(state, char_bytes, utf8, term_width)
                        if not state.is_pasting and action == 'redraw' then
                            repaint()
                        end
                    else
                        local action = M._process_byte(state, b, utf8, term_width)
                        if action == 'submit' then
                            if state.cur_line ~= "" then table.insert(state.lines, state.cur_line) end
                            for _, l in ipairs(state.lines_below) do table.insert(state.lines, l) end
                            local result = table.concat(state.lines, '\n')
                            local trimmed = strings.trim(result)
                            if trimmed ~= '' then M._history_module.save(result) end
                            return result
                        elseif action == 'cancel' then
                            io.write('\r\n')
                            return nil
                        elseif action == 'start_paste' then
                            state.is_pasting = true
                        elseif action == 'end_paste' then
                            state.is_pasting = false
                            repaint()
                        elseif not state.is_pasting and action == 'redraw' then
                            repaint()
                        end
                    end
                end
            end
        end

        if state.cur_line ~= "" then table.insert(state.lines, state.cur_line) end
        for _, l in ipairs(state.lines_below) do table.insert(state.lines, l) end
        local result = table.concat(state.lines, '\n')
        local trimmed = strings.trim(result)
        if trimmed ~= '' then
            M._history_module.save(result)
            return result
        end
        return ""
    end)
    
    tty_control.raw_restore()
    io.write('\27[?2004l') 
    io.stdout:flush()
    
    if ok then
        return result
    else
        io.write('\r\n' .. colors.red .. '[INPUT ERROR] ' .. tostring(result) .. colors.reset .. '\r\n')
        return nil
    end
end

-- ============================================================================
-- ОСТАЛЬНЫЕ ФУНКЦИИ БЕЗ ИЗМЕНЕНИЙ
-- ============================================================================
function M.read_line(prompt, prompt_color)
    M.flush_input()
    prompt_color = prompt_color or colors.cyan
    io.write(prompt_color .. prompt .. colors.reset)
    io.stdout:flush()
    local line = io.read('*l')
    if line and strings.trim(line) ~= '' then M._history_module.save(line) end
    return line
end

function M.read_non_empty(prompt, prompt_color)
    prompt_color = prompt_color or colors.cyan
    local result
    repeat
        result = M.read_line(prompt, prompt_color)
        if not result or strings.trim(result) == '' then return nil end
    until strings.trim(result) ~= ''
    return result
end

function M.confirm(prompt, default)
    M.flush_input()
    if tty.is_tty then os.execute('stty icanon echo min 1 time 0 2>/dev/null') end
    default = default or 'n'
    local choices = default == 'y' and '[Y/n]' or '[y/N]'
    io.write(colors.cyan .. prompt .. ' ' .. choices .. ': ' .. colors.reset)
    io.stdout:flush()
    local ans = io.read('*l')
    -- Restore canonical mode: we switched away from it above and must not leak it.
    if tty.is_tty then os.execute('stty sane 2>/dev/null') end
    if ans then
        -- Strip control characters (backspace 0x7F, DEL, etc.) that may leak from stdio buffer
        ans = ans:gsub('%c', '')
    end
    if not ans or strings.trim(ans) == '' then ans = default end
    return ans:lower():sub(1, 1) == 'y'
end
function M.confirm_with_reason(prompt, default)
    M.flush_input()
    if tty.is_tty then os.execute('stty icanon echo min 1 time 0 2>/dev/null') end
    default = default or 'n'
    local choices = default == 'y' and '[Y/n]' or '[y/N]'
    io.write(colors.cyan .. prompt .. ' ' .. choices .. ' (or type reason to deny): ' .. colors.reset)
    io.stdout:flush()
    local ans = io.read('*l')
    -- Restore canonical mode: we switched away from it above and must not leak it.
    if tty.is_tty then os.execute('stty sane 2>/dev/null') end
    if ans then
        ans = ans:gsub('%c', '')
    end
    if not ans or strings.trim(ans) == '' then ans = default end
    local lower = ans:lower()
    if lower == 'y' or lower == 'yes' then
        return {allowed = true, reason = nil}
    elseif lower == 'n' or lower == 'no' then
        return {allowed = false, reason = 'User declined'}
    else
        return {allowed = false, reason = strings.trim(ans)}
    end
end
function M.select_from_options(prompt, options)
    print(colors.cyan .. prompt .. colors.reset)
    for i, opt in ipairs(options) do print(string.format('  %d. %s', i, opt)) end
    local choice = M.read_line('Select option number: ')
    local idx = tonumber(choice)
    if idx and idx >= 1 and idx <= #options then return idx, options[idx] end
    return nil, nil
end

return M