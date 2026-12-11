-- ui/input/render.lua
-- ============================================================================
-- REDRAW HELPERS (RELATIVE COORDINATES)
-- ============================================================================
local utf8 = require('ui.input.utf8')

local M = {}

-- Маркер в начале строки-продолжения, по образцу showbreak в vim: показывает,
-- что строка является продолжением логической строки выше, а не новой строкой.
-- Ширина считается в колонках отображения и вычитается из ёмкости переноса.
M.WRAP_MARKER       = "↪ "
M.WRAP_MARKER_WIDTH = 2
--- Physical rows a single logical line occupies at the given terminal width.
-- The prompt + hint line is written above the redraw window; if it wraps, the
-- window must shrink by the same amount, otherwise the frame reaches the bottom
-- of the pane, the terminal scrolls itself and the relative cursor accounting
-- (drawn_rows / drawn_cursor_row) desynchronises.
function M.prompt_rows(text, term_width)
    if not text or text == '' then return 1 end
    local w = term_width or 0
    if w <= 0 then return 1 end
    return math.max(1, math.ceil(utf8.char_count(text) / w))
end
--- True when the previous frame's cursor accounting can no longer be trusted.
-- A tmux split/zoom resizes the pane underneath us: the terminal reflows and
-- scrolls, so moving up state.drawn_cursor_row - 1 rows lands somewhere else
-- entirely and ESC[J leaves the old frame behind as duplicated text.
-- Before the first frame there is nothing to invalidate, so return false.
function M.needs_hard_reset(state, term_width, term_height)
    if not state.frame_width or not state.frame_height then return false end
    return state.frame_width ~= term_width or state.frame_height ~= term_height
end
--- Absolute clear: wipes the whole pane and homes the cursor. Used when the
-- pane geometry changed and relative erasure can no longer be trusted.
function M.hard_clear()
    io.write('\27[2J\27[H')
    io.stdout:flush()
end
-- reserved_rows: сколько нижних строк занято чем-то ещё (например, строкой
-- промпта). Окно отрисовки ограничивается avail = term_height - reserved_rows,
-- иначе область перерисовки вылезает за низ панели, терминал скроллит сам,
-- и относительный учёт курсора (drawn_rows/drawn_cursor_row) рассинхронизируется.
function M.full_redraw(state, term_width, term_height, reserved_rows)
    local avail = math.max(1, term_height - (reserved_rows or 0))
    local all_lines = {}
    for _, l in ipairs(state.lines) do table.insert(all_lines, l) end
    local cur_line_idx = #all_lines + 1
    table.insert(all_lines, state.cur_line)
    for _, l in ipairs(state.lines_below) do table.insert(all_lines, l) end

    -- Продолжающиеся строки несут маркер, поэтому вмещают меньше колонок.
    local marker_width = M.WRAP_MARKER_WIDTH
    if term_width <= marker_width + 1 then marker_width = 0 end
    local cont_capacity = term_width - marker_width

    local screen_lines = {}
    local screen_widths = {}
    local screen_cont   = {}
    local cursor_screen_row = 1
    local cursor_screen_col = 1

    local function push(text, width, is_cont)
        table.insert(screen_lines, text)
        table.insert(screen_widths, width)
        table.insert(screen_cont, is_cont)
    end
    
    for i, line in ipairs(all_lines) do
        local chars = {}
        local bpos = 1
        while bpos <= #line do
            local clen = utf8.char_len_at(line, bpos)
            table.insert(chars, line:sub(bpos, bpos + clen - 1))
            bpos = bpos + clen
        end
        
        if #chars == 0 then
            push("", 0, false)
            if i == cur_line_idx then
                cursor_screen_row = #screen_lines
                cursor_screen_col = 1
            end
        else
            local current_chunk = ""
            local chunk_len = 0
            local is_first_row = true

            for c_idx = 1, #chars + 1 do
                local cap = is_first_row and term_width or cont_capacity
                if i == cur_line_idx and c_idx == state.cur_pos then
                    cursor_screen_row = #screen_lines + 1
                    cursor_screen_col = chunk_len + 1 + (is_first_row and 0 or marker_width)
                end
                
                if c_idx <= #chars then
                    current_chunk = current_chunk .. chars[c_idx]
                    chunk_len = chunk_len + 1
                    
                    if chunk_len == cap then
                        push(current_chunk, chunk_len, not is_first_row)
                        current_chunk = ""
                        chunk_len = 0
                        is_first_row = false
                    end
                end
            end
            
            if chunk_len > 0 then
                push(current_chunk, chunk_len, not is_first_row)
            elseif current_chunk == "" and (i == cur_line_idx and state.cur_pos == #chars + 1) then
                push("", 0, not is_first_row)
            end
        end
    end

    local total_rows = #screen_lines
    state.scroll_top = state.scroll_top or 1

    if total_rows <= avail then
        state.scroll_top = 1
    else
        if cursor_screen_row < state.scroll_top then
            state.scroll_top = cursor_screen_row
        elseif cursor_screen_row >= state.scroll_top + avail then
            state.scroll_top = cursor_screen_row - avail + 1
        end
    end
    local start_idx = state.scroll_top
    local end_idx = math.min(total_rows, state.scroll_top + avail - 1)
    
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
        -- На слишком узких терминалах marker_width обнулён: маркер не пишем.
        if marker_width > 0 and screen_cont[i] then io.write(M.WRAP_MARKER) end
        io.write(screen_lines[i])
        -- Полная строка оставляет курсор на последней колонке: EL стёр бы этот символ.
        if screen_widths[i] + (screen_cont[i] and marker_width or 0) < term_width then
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
    -- Геометрия кадра: по ней следующий вызов решает, можно ли стирать старый
    -- кадр относительными переходами или нужен полный сброс экрана.
    state.frame_width  = term_width
    state.frame_height = term_height
end

return M