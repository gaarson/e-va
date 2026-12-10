-- ui/__tests__/test_render.lua
-- ============================================================================
-- DEDICATED COVERAGE FOR ui/input/render.lua
-- ============================================================================
local render = require('ui.input.render')
local utf8   = require('ui.input.utf8')

-- Full state shape as constructed by ui/input.lua read_text()
local function make_state(overrides)
    local state = {
        lines       = {},
        lines_below = {},
        cur_line    = '',
        cur_pos     = 1,
        esc_state   = 0,
        esc_buf     = '',
        hist_idx    = 0,
        hist_branch = nil,
        scroll_top  = 1,
        last_byte   = nil,
        is_pasting  = false,
        drawn_rows  = 0,
        drawn_cursor_row = 1,
    }
    for k, v in pairs(overrides or {}) do state[k] = v end
    return state
end

-- Strips ANSI escape sequences so plain text can be asserted on.
local function strip_escapes(s)
    return (s:gsub('\27%[[%d;?]*[%a@]', ''))
end

describe('ui/input/render.lua', function()
    local captured
    local orig_write, orig_stdout

    local function output()
        return table.concat(captured)
    end

    before_each(function()
        captured = {}
        orig_write  = io.write
        orig_stdout = io.stdout
        io.write = function(chunk)
            table.insert(captured, tostring(chunk))
            return #tostring(chunk)
        end
        io.stdout = { flush = function() end }
    end)

    after_each(function()
        io.write  = orig_write
        io.stdout = orig_stdout
    end)

    it('renders a single short line', function()
        local state = make_state({ cur_line = 'hello', cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        assert.is_true(output():find('hello', 1, true) ~= nil)
    end)

    it('hides and shows the cursor', function()
        local state = make_state({ cur_line = 'hello', cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        local out = output()
        assert.is_true(out:find('\27[?25l', 1, true) ~= nil)
        assert.is_true(out:find('\27[?25h', 1, true) ~= nil)
    end)

    it('clears to end of line', function()
        local state = make_state({ cur_line = 'hello', cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        assert.is_true(output():find('\27[K', 1, true) ~= nil)
    end)

    it('joins lines with newlines', function()
        local state = make_state({ lines = { 'a', 'b' }, cur_line = 'c', cur_pos = 2 })
        render.full_redraw(state, 80, 24)
        local plain = strip_escapes(output())
        assert.is_true(plain:find('a\r\nb\r\nc', 1, true) ~= nil)
    end)

    it('tracks drawn_cursor_row and drawn_rows', function()
        local state = make_state({
            lines    = { 'first', 'second' },
            cur_line = 'third',
            cur_pos  = 4,
        })
        render.full_redraw(state, 80, 24)
        assert.equals(3, state.drawn_cursor_row)
        assert.equals(3, state.drawn_rows)
        assert.is_true(state.drawn_rows > 0)
    end)

    it('wraps long lines at term_width', function()
        local state = make_state({ cur_line = string.rep('x', 100), cur_pos = 1 })
        render.full_redraw(state, 40, 24)
        assert.is_true(state.drawn_rows > 1)
    end)

    it('scrolls when content exceeds height', function()
        local lines = {}
        for i = 1, 40 do lines[i] = 'line' .. i end
        local state = make_state({ lines = lines, cur_line = 'last', cur_pos = 5 })
        render.full_redraw(state, 80, 5)
        assert.is_true(state.scroll_top > 1)
    end)

    it('handles empty state without error', function()
        local state = make_state()
        assert.has_no.errors(function()
            render.full_redraw(state, 80, 24)
        end)
    end)

    it('multi-byte characters do not break wrapping', function()
        local state = make_state({ cur_line = 'Привет мир', cur_pos = 12 })
        render.full_redraw(state, 80, 24)
        assert.is_true(output():find('Привет мир', 1, true) ~= nil)
    end)

    it('counts multi-byte characters, not bytes, when wrapping', function()
        -- 11 visible chars must fit inside a 20-column terminal as one row.
        local state = make_state({ cur_line = 'Привет мир', cur_pos = 12 })
        render.full_redraw(state, 20, 24)
        assert.equals(1, state.drawn_rows)
    end)

    it('keeps scroll_top at 1 when content fits', function()
        local state = make_state({ cur_line = 'short', cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        assert.equals(1, state.scroll_top)
    end)

    it('positions the cursor column for multi-byte prefixes', function()
        local state = make_state({ cur_line = 'Привет', cur_pos = 4 })
        render.full_redraw(state, 80, 24)
        -- Cursor sits after 3 visible chars => column 4.
        assert.is_true(output():find('\27[4G', 1, true) ~= nil)
    end)

    it('exposes the utf8 helpers it depends on', function()
        assert.equals(6, utf8.char_count('Привет'))
    end)
end)

describe("ui/input/render.lua - autowrap handling", function()
    local captured
    local orig_write, orig_stdout

    local function output()
        return table.concat(captured)
    end

    before_each(function()
        captured = {}
        orig_write  = io.write
        orig_stdout = io.stdout
        io.write = function(chunk)
            table.insert(captured, tostring(chunk))
            return #tostring(chunk)
        end
        io.stdout = { flush = function() end }
    end)

    after_each(function()
        io.write  = orig_write
        io.stdout = orig_stdout
    end)

    it("disables autowrap before drawing", function()
        local state = make_state({ cur_line = "hello", cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        assert.is_true(output():find("\27[?7l", 1, true) ~= nil)
    end)

    it("restores autowrap after drawing", function()
        local state = make_state({ cur_line = "hello", cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        local out = output()
        local off = out:find("\27[?7l", 1, true)
        local on  = out:find("\27[?7h", 1, true)
        assert.is_not_nil(off)
        assert.is_not_nil(on)
        assert.is_true(on > off)
    end)

    it("restores autowrap only after all row content is written", function()
        local state = make_state({ cur_line = "hello", cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        local out = output()
        assert.is_true(out:find("\27[?7h", 1, true) > out:find("hello", 1, true))
    end)

    it("clears the screen before drawing rows", function()
        local state = make_state({ cur_line = "hello", cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        local out = output()
        assert.is_true(out:find("\27[J", 1, true) < out:find("hello", 1, true))
    end)

    it("does not erase a full-width row", function()
        -- A row of exactly term_width chars leaves the cursor on the last
        -- column; emitting EL there would delete the character just drawn.
        local state = make_state({
            lines    = { string.rep("x", 20) },
            cur_line = "hi",
            cur_pos  = 3,
        })
        render.full_redraw(state, 20, 24)
        local el = 0
        for _ in output():gmatch("\27%[K") do el = el + 1 end
        assert.equals(1, el)
    end)

    it("erases a partial row", function()
        local state = make_state({ cur_line = "hello", cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        assert.is_true(output():find("\27[K", 1, true) ~= nil)
    end)

    it("keeps the last character of a wrapped full row", function()
        local state = make_state({ cur_line = string.rep("x", 25), cur_pos = 26 })
        render.full_redraw(state, 20, 24)
        local el = 0
        for _ in output():gmatch("\27%[K") do el = el + 1 end
        assert.equals(1, el)
    end)
end)

describe("ui/input/render.lua - wrap marker", function()
    local captured
    local orig_write, orig_stdout
    local ESC = string.char(27)

    local function output()
        return table.concat(captured)
    end

    before_each(function()
        captured = {}
        orig_write  = io.write
        orig_stdout = io.stdout
        io.write = function(chunk)
            table.insert(captured, tostring(chunk))
            return #tostring(chunk)
        end
        io.stdout = { flush = function() end }
    end)

    after_each(function()
        io.write  = orig_write
        io.stdout = orig_stdout
    end)

    it("declares a marker whose width matches its display width", function()
        assert.equals(utf8.char_count(render.WRAP_MARKER), render.WRAP_MARKER_WIDTH)
    end)

    it("marks continuation rows", function()
        local state = make_state({ cur_line = string.rep("x", 25), cur_pos = 26 })
        render.full_redraw(state, 20, 24)
        assert.is_true(output():find(render.WRAP_MARKER .. string.rep("x", 5), 1, true) ~= nil)
    end)

    it("does not mark a line that fits", function()
        local state = make_state({ cur_line = "hello", cur_pos = 6 })
        render.full_redraw(state, 80, 24)
        assert.is_nil(output():find(render.WRAP_MARKER, 1, true))
    end)

    it("fits term_width minus marker width on continuation rows", function()
        local state = make_state({ cur_line = string.rep("x", 45), cur_pos = 46 })
        render.full_redraw(state, 20, 24)
        local out = output()
        local cont = 20 - render.WRAP_MARKER_WIDTH
        assert.is_true(out:find(render.WRAP_MARKER .. string.rep("x", cont), 1, true) ~= nil)
        assert.is_true(out:find(render.WRAP_MARKER .. string.rep("x", 7), 1, true) ~= nil)
        assert.equals(3, state.drawn_rows)
    end)

    it("suppresses the marker on very narrow terminals", function()
        local state = make_state({ cur_line = string.rep("x", 10), cur_pos = 11 })
        render.full_redraw(state, 3, 24)
        assert.is_nil(output():find(render.WRAP_MARKER, 1, true))
    end)

    it("offsets the cursor column by the marker width", function()
        local state = make_state({ cur_line = string.rep("x", 25), cur_pos = 21 })
        render.full_redraw(state, 20, 24)
        local col = 1 + render.WRAP_MARKER_WIDTH
        assert.is_true(output():find(ESC .. "[" .. col .. "G", 1, true) ~= nil)
    end)

    it("keeps every wrapped character", function()
        local state = make_state({ cur_line = string.rep("x", 45), cur_pos = 46 })
        render.full_redraw(state, 20, 24)
        local total = 0
        for seg in output():gmatch("x+") do total = total + #seg end
        assert.equals(45, total)
    end)
end)
describe("ui/input/render.lua - vertical budget", function()
    local captured
    local orig_write, orig_stdout
    local function output()
        return table.concat(captured)
    end
    before_each(function()
        captured = {}
        orig_write  = io.write
        orig_stdout = io.stdout
        io.write = function(chunk)
            table.insert(captured, tostring(chunk))
            return #tostring(chunk)
        end
        io.stdout = { flush = function() end }
    end)
    after_each(function()
        io.write  = orig_write
        io.stdout = orig_stdout
    end)
    -- Rows actually painted between hiding the cursor and restoring autowrap.
    local function drawn_row_count()
        local out = output()
        local from = out:find("\27[?25l", 1, true)
        local to   = out:find("\27[?7h", 1, true)
        assert.is_not_nil(from)
        assert.is_not_nil(to)
        local window = out:sub(from, to)
        local crlf = 0
        for _ in window:gmatch("\r\n") do crlf = crlf + 1 end
        return crlf + 1
    end
    it("never draws more than term_height - reserved_rows", function()
        local lines = {}
        for i = 1, 20 do lines[i] = "l" .. i end
        local state = make_state({ lines = lines, cur_line = "last", cur_pos = 5 })
        render.full_redraw(state, 80, 10, 1)
        assert.is_true(drawn_row_count() <= 9)
        assert.equals(9, state.drawn_rows)
    end)
    it("keeps the cursor row inside the reserved budget", function()
        local lines = {}
        for i = 1, 20 do lines[i] = "l" .. i end
        local state = make_state({ lines = lines, cur_line = "last", cur_pos = 5 })
        render.full_redraw(state, 80, 10, 1)
        assert.is_true(state.drawn_cursor_row <= 9)
    end)
    it("produces identical output when reserved_rows is omitted or 0", function()
        local lines = {}
        for i = 1, 20 do lines[i] = "l" .. i end
        local a = make_state({ lines = lines, cur_line = "last", cur_pos = 5 })
        render.full_redraw(a, 80, 10)
        local omitted = output()
        captured = {}
        local b = make_state({ lines = lines, cur_line = "last", cur_pos = 5 })
        render.full_redraw(b, 80, 10, 0)
        assert.equals(omitted, output())
    end)
    it("renders every row when content fits the available space", function()
        local state = make_state({ lines = { "a", "b" }, cur_line = "c", cur_pos = 2 })
        render.full_redraw(state, 80, 10, 1)
        assert.equals(1, state.scroll_top)
        assert.equals(3, state.drawn_rows)
        local plain = strip_escapes(output())
        assert.is_true(plain:find("a\r\nb\r\nc", 1, true) ~= nil)
    end)
    it("clamps the window to a single row when reserved_rows eats the screen", function()
        local lines = {}
        for i = 1, 20 do lines[i] = "l" .. i end
        local state = make_state({ lines = lines, cur_line = "last", cur_pos = 5 })
        render.full_redraw(state, 80, 1, 5)
        assert.equals(1, state.drawn_rows)
    end)
end)
describe("ui/input/render.lua - resize recovery", function()
    local captured
    local orig_write, orig_stdout
    local function output()
        return table.concat(captured)
    end
    before_each(function()
        captured = {}
        orig_write  = io.write
        orig_stdout = io.stdout
        io.write = function(chunk)
            table.insert(captured, tostring(chunk))
            return #tostring(chunk)
        end
        io.stdout = { flush = function() end }
    end)
    after_each(function()
        io.write  = orig_write
        io.stdout = orig_stdout
    end)
    it("reports no hard reset before the first frame", function()
        local state = make_state({ cur_line = 'hi', cur_pos = 3 })
        assert.is_false(render.needs_hard_reset(state, 80, 24))
    end)
    it("records the geometry of the frame it drew", function()
        local state = make_state({ cur_line = 'hi', cur_pos = 3 })
        render.full_redraw(state, 80, 24)
        assert.equals(80, state.frame_width)
        assert.equals(24, state.frame_height)
    end)
    it("reports no hard reset when geometry is unchanged", function()
        local state = make_state({ cur_line = 'hi', cur_pos = 3 })
        render.full_redraw(state, 80, 24)
        assert.is_false(render.needs_hard_reset(state, 80, 24))
    end)
    it("reports a hard reset when the width changes", function()
        local state = make_state({ cur_line = 'hi', cur_pos = 3 })
        render.full_redraw(state, 80, 24)
        assert.is_true(render.needs_hard_reset(state, 40, 24))
    end)
    it("reports a hard reset when the height changes", function()
        local state = make_state({ cur_line = 'hi', cur_pos = 3 })
        render.full_redraw(state, 80, 24)
        assert.is_true(render.needs_hard_reset(state, 80, 10))
    end)
    it("emits an absolute clear and homes the cursor", function()
        render.hard_clear()
        local out = output()
        assert.is_true(out:find("\27[2J", 1, true) ~= nil)
        assert.is_true(out:find("\27[H", 1, true) ~= nil)
    end)
    it("counts one prompt row when the line fits", function()
        assert.equals(1, render.prompt_rows("> (Ctrl+D submit, Ctrl+C cancel)", 80))
    end)
    it("counts wrapped prompt rows on a narrow pane", function()
        assert.equals(4, render.prompt_rows(string.rep("a", 38), 10))
    end)
    it("never returns fewer than one prompt row", function()
        assert.equals(1, render.prompt_rows("", 80))
        assert.equals(1, render.prompt_rows(nil, 80))
        assert.equals(1, render.prompt_rows("abc", 0))
    end)
end)