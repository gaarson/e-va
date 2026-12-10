-- ui/input/render.lua
-- ============================================================================
-- REDRAW HELPERS (RELATIVE COORDINATES)
-- ============================================================================
local utf8 = require('ui.input.utf8')

local M = {}

function M.full_redraw(state, term_width, term_height)
    local all_lines = {}
    for _, l in ipairs(state.lines) do table.insert(all_lines, l) end
    local cur_line_idx = #all_lines + 1
    table.insert(all_lines, state.cur_line)
    for _, l in ipairs(state.lines_below) do table.insert(all_lines, l) end

    local screen_lines = {}
    local cursor_screen_row = 1
    local cursor_screen_col = 1
    
    for i, line in ipairs(all_lines) do
        local chars = {}
        local bpos = 1
        while bpos <= #line do
            local clen = utf8.char_len_at(line, bpos)
            table.insert(chars, line:sub(bpos, bpos + clen - 1))
            bpos = bpos + clen
        end
        
        if #chars == 0 then
            table.insert(screen_lines, "")
            if i == cur_line_idx then
                cursor_screen_row = #screen_lines
                cursor_screen_col = 1
            end
        else
            local current_chunk = ""
            local chunk_len = 0
            
            for c_idx = 1, #chars + 1 do
                if i == cur_line_idx and c_idx == state.cur_pos then
                    cursor_screen_row = #screen_lines + 1
                    cursor_screen_col = chunk_len + 1
                end
                
                if c_idx <= #chars then
                    current_chunk = current_chunk .. chars[c_idx]
                    chunk_len = chunk_len + 1
                    
                    if chunk_len == term_width then
                        table.insert(screen_lines, current_chunk)
                        current_chunk = ""
                        chunk_len = 0
                    end
                end
            end
            
            if chunk_len > 0 then
                table.insert(screen_lines, current_chunk)
            elseif current_chunk == "" and (i == cur_line_idx and state.cur_pos == #chars + 1) then
                 table.insert(screen_lines, "")
            end
        end
    end

    local total_rows = #screen_lines
    state.scroll_top = state.scroll_top or 1

    if total_rows <= term_height then
        state.scroll_top = 1
    else
        if cursor_screen_row < state.scroll_top then
            state.scroll_top = cursor_screen_row
        elseif cursor_screen_row >= state.scroll_top + term_height then
            state.scroll_top = cursor_screen_row - term_height + 1
        end
    end

    local start_idx = state.scroll_top
    local end_idx = math.min(total_rows, state.scroll_top + term_height - 1)
    
    local visible_rows = end_idx - start_idx + 1
    local visible_cursor_row = cursor_screen_row - state.scroll_top + 1

    -- Отключаем автоперенос (DECAWM): терминал больше не переносит символы сам,
    -- единственный перенос - явный CRLF ниже. Иначе терминал уходит в состояние
    -- отложенного переноса, дублирует символы и ломает относительный учёт курсора.
    io.write("\27[?7l")

    io.write('\27[?25l') -- Прячем курсор от мерцания
    
    -- Поднимаемся к началу области отрисовки (относительное перемещение)
    if state.drawn_cursor_row and state.drawn_cursor_row > 1 then
        io.write(string.format('\27[%dA', state.drawn_cursor_row - 1))
    end
    io.write('\r') -- В первую колонку

    -- Зачищаем всё до конца экрана ДО отрисовки: окно перерисовывается поверх,
    -- остатки более высокого прошлого кадра снизу стираются. Курсор в начале строки,
    -- поэтому ED не может задеть уже нарисованное.
    io.write("\27[J")
    
    -- Рисуем все строки окна
    for i = start_idx, end_idx do
        local row = screen_lines[i]
        io.write(row)
        -- Полная строка оставляет курсор на последней колонке: EL стёр бы этот символ.
        if utf8.char_count(row) < term_width then
            io.write("\27[K")
        end
        if i < end_idx then
            io.write('\r\n')
        end
    end

    -- Курсор сейчас на последней отрисованной строке. Поднимаем его на нужное место
    local move_up = visible_rows - visible_cursor_row
    if move_up > 0 then
        io.write(string.format('\27[%dA', move_up))
    end
    
    -- Двигаем вправо
    if cursor_screen_col > 1 then
        io.write(string.format('\27[%dG', cursor_screen_col))
    else
        io.write('\r')
    end
    
    -- Возвращаем автоперенос для всего остального вывода.
    io.write("\27[?7h")
    io.write('\27[?25h') -- Возвращаем курсор
    io.stdout:flush()

    -- Запоминаем текущее состояние для следующей перерисовки
    state.drawn_rows = visible_rows
    state.drawn_cursor_row = visible_cursor_row
end

return M