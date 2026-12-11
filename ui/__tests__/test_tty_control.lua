-- ui/__tests__/test_tty_control.lua
-- ============================================================================
-- COVERAGE FOR ui/input/tty_control.lua
-- ============================================================================
local tty = require('ui.tty')
local tc  = require('ui.input.tty_control')

describe('ui/input/tty_control.lua', function()
    local orig_os_execute, orig_popen, orig_is_tty, orig_read
    local executed

    local function joined()
        return table.concat(executed, '\n')
    end

    local function fake_popen(payload)
        return function()
            return {
                read  = function(_, fmt) return payload end,
                close = function() end,
            }
        end
    end

    before_each(function()
        orig_os_execute = os.execute
        orig_popen      = io.popen
        orig_is_tty     = tty.is_tty
        orig_read       = io.read
        executed        = {}
        tc.saved_settings = nil

        os.execute = function(cmd)
            table.insert(executed, tostring(cmd))
            return 0
        end
    end)

    after_each(function()
        os.execute = orig_os_execute
        io.popen   = orig_popen
        tty.is_tty = orig_is_tty
        io.read    = orig_read
        tc.saved_settings = nil
    end)

    describe('raw_enable', function()
        it('captures prior settings', function()
            io.popen = fake_popen('some_saved_string')
            tc.raw_enable()
            assert.equals('some_saved_string', tc.saved_settings)
        end)

        it('strips trailing whitespace from captured settings', function()
            io.popen = fake_popen('abc123\n')
            tc.raw_enable()
            assert.equals('abc123', tc.saved_settings)
        end)

        it('leaves saved_settings nil when popen yields nothing', function()
            io.popen = function() return nil end
            tc.raw_enable()
            assert.is_nil(tc.saved_settings)
        end)

        it('applies raw mode', function()
            io.popen = fake_popen('abc123')
            tc.raw_enable()
            assert.is_true(joined():find('stty raw', 1, true) ~= nil)
        end)
    end)

    describe('raw_restore', function()
        it('uses saved settings when present', function()
            tc.saved_settings = 'abc123'
            tc.raw_restore()
            assert.is_true(joined():find('abc123', 1, true) ~= nil)
        end)

        it('falls back to stty sane', function()
            tc.saved_settings = nil
            tc.raw_restore()
            assert.is_true(joined():find('stty sane', 1, true) ~= nil)
        end)

        it('clears saved_settings', function()
            tc.saved_settings = 'abc123'
            tc.raw_restore()
            assert.is_nil(tc.saved_settings)
        end)

        it('single-quotes the saved settings', function()
            tc.saved_settings = 'abc123'
            tc.raw_restore()
            assert.is_true(joined():find("'abc123'", 1, true) ~= nil)
        end)

        it('escapes embedded single quotes', function()
            tc.saved_settings = "abc'def"
            tc.raw_restore()
            assert.is_true(joined():find("'abc'\\''def'", 1, true) ~= nil)
        end)

        it('does not fall back to sane when settings were saved', function()
            tc.saved_settings = 'abc123'
            tc.raw_restore()
            assert.is_nil(joined():find('stty sane', 1, true))
        end)
    end)

    describe('flush_input', function()
        it('is a no-op when not a TTY', function()
            tty.is_tty = false
            tc.flush_input()
            assert.equals(0, #executed)
        end)

        it('restores the terminal', function()
            tty.is_tty = true
            io.read = function() return nil end
            tc.flush_input()
            assert.is_true(joined():find('stty sane', 1, true) ~= nil)
        end)

        it('drains buffered bytes', function()
            tty.is_tty = true
            local n = 0
            io.read = function()
                n = n + 1
                if n <= 2 then return 'x' end
                return nil
            end
            tc.flush_input()
            assert.is_true(n >= 2)
        end)
    end)

    describe('get_term_size', function()
        it('parses rows and columns', function()
            io.popen = fake_popen('24 80')
            local cols, rows = tc.get_term_size()
            assert.equals(80, cols)
            assert.equals(24, rows)
        end)

        it('falls back to 80x24 when unavailable', function()
            io.popen = function() return nil end
            local cols, rows = tc.get_term_size()
            assert.equals(80, cols)
            assert.equals(24, rows)
        end)

        it('falls back to 80x24 on garbage output', function()
            io.popen = fake_popen('not-a-size')
            local cols, rows = tc.get_term_size()
            assert.equals(80, cols)
            assert.equals(24, rows)
        end)
    end)
end)