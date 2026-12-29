-- __tests__/test_key_registry.lua
-- ============================================================================
-- Specs for the user-facing KEY BINDING extension mechanism:
--   * key_registry.lua            (registry + validation + pcall isolation)
--   * agent/custom_keybindings.lua (optional .e-va-conf/ loader)
--
-- Style follows the existing specs under __tests__/: plain describe/it blocks,
-- no external fixtures, everything self-contained in a temporary directory so
-- the real .e-va-conf/ of the checkout is never touched.
-- ============================================================================

local registry = require("key_registry")
local loader = require("agent.custom_keybindings")

--- Minimal logger stub: records calls instead of printing them.
local function make_logger()
    local log = { errors = {}, warns = {}, infos = {}, debugs = {} }
    function log.error(msg) table.insert(log.errors, tostring(msg)) end
    function log.warn(msg) table.insert(log.warns, tostring(msg)) end
    function log.info(msg) table.insert(log.infos, tostring(msg)) end
    function log.debug(msg) table.insert(log.debugs, tostring(msg)) end
    return log
end

--- Swap the module-level logger used by key_registry with a stub.
-- @return table|nil previous value (so teardown can restore it)
local function stub_registry_logger(logger_stub)
    -- key_registry captured `logger` as an upvalue at require time, so we cannot
    -- replace it directly. Instead we assert only on REGISTRY OUTCOMES here and
    -- use the injected logger for the loader tests. This keeps the spec robust
    -- against how the real logger behaves in CI.
    return nil
end

-- ---------------------------------------------------------------------------
-- Temporary workspace helpers
-- ---------------------------------------------------------------------------

local tmp_root = nil

local function unique_dir(tag)
    local base = os.getenv("TMPDIR") or "/tmp"
    local n = math.random(1, 1000000)
    local dir = string.format("%s/e-va-kb-spec-%s-%d-%d", base, tag, os.time(), n)
    os.execute(string.format("mkdir -p '%s/.e-va-conf'", dir))
    return dir
end

local function write_user_file(dir, body)
    local path = dir .. "/.e-va-conf/custom_keybindings.lua"
    local f = assert(io.open(path, "w"))
    f:write(body)
    f:close()
    return path
end

describe("key_registry", function()
    before_each(function()
        registry.clear()
    end)

    after_each(function()
        registry.clear()
    end)

    describe("register()", function()
        it("accepts a valid symbolic name over an overridable byte", function()
            local ok = registry.register('ctrl+w', 'Delete previous word', nil, function() return 'redraw' end)
            assert.is_true(ok)
            assert.is_true(registry.is_registered('ctrl+w'))
            local entry = registry.get('ctrl+w')
            assert.equals('Delete previous word', entry.desc)
            -- usage defaults to the name when omitted
            assert.equals('ctrl+w', entry.usage)
        end)

        it("rejects non-string and empty names without touching the table", function()
            assert.is_false(registry.register(nil, 'x', nil, function() end))
            assert.is_false(registry.register('', 'x', nil, function() end))
            assert.is_false(registry.register(42, 'x', nil, function() end))
            assert.is_nil(next(registry.bindings))
        end)

        it("rejects malformed names", function()
            assert.is_false(registry.register('/ctrl+w', 'x', nil, function() end))
            assert.is_false(registry.register('ctrl w!', 'x', nil, function() end))
            assert.is_false(registry.register(' ctrl+w', 'x', nil, function() end))
            assert.is_false(registry.register('ctrl+w ', 'x', nil, function() end))
            assert.is_false(registry.register('ctrl@w', 'x', nil, function() end))
            assert.is_false(registry.register('ctrl  w', 'x', nil, function() end))
            -- '+' IS a legal token character (it is how chords are spelled), so
            -- this one must be ACCEPTED; asserting otherwise would encode a bug.
            assert.is_true(registry.register('ctrl++w', 'odd but legal', nil, function() end))
            assert.is_nil(registry.get('/ctrl+w'))
        end)

        it("accepts chord / double-tap names", function()
            assert.is_true(registry.register('ctrl+d ctrl+d', 'Interrupt stream', nil, function() end))
            assert.is_true(registry.is_registered('ctrl+d ctrl+d'))
        end)

        it("rejects protected builtin names", function()
            for _, name in ipairs({ 'ctrl+c', 'ctrl+d', 'enter', 'esc', 'up', 'down', 'home', 'end' }) do
                assert.is_false(registry.register(name, 'steal ' .. name, nil, function() end),
                    name .. " must be refused")
                assert.is_false(registry.is_registered(name))
            end
        end)

        it("rejects a non-function handler and a non-string description", function()
            assert.is_false(registry.register('f12', 'ok', nil, 'not a function'))
            assert.is_false(registry.register('f12', 7, nil, function() end))
            assert.is_nil(registry.get('f12'))
        end)

        it("allows duplicate registration (overwrite)", function()
            assert.is_true(registry.register('f12', 'first', nil, function() return 'redraw' end))
            assert.is_true(registry.register('f12', 'second', 'hint', function() return 'cancel' end))
            local entry = registry.get('f12')
            assert.equals('second', entry.desc)
            assert.equals('hint', entry.usage)
            local res = registry.dispatch('f12', {})
            assert.equals('cancel', res.action)
        end)
    end)

    describe("list()", function()
        it("returns descriptors sorted by name", function()
            registry.register('ctrl+u', 'clear line', nil, function() end)
            registry.register('ctrl+a', 'home', nil, function() end)
            registry.register('ctrl+l', 'redraw', nil, function() end)
            local out = registry.list()
            assert.equals(3, #out)
            assert.equals('ctrl+a', out[1].name)
            assert.equals('ctrl+l', out[2].name)
            assert.equals('ctrl+u', out[3].name)
            assert.equals('home', out[1].description)
        end)

        it("is empty after clear()", function()
            registry.register('f12', 'x', nil, function() end)
            registry.clear()
            assert.equals(0, #registry.list())
        end)
    end)

    describe("dispatch()", function()
        it("isolates a throwing handler into { ok = false, output = ... }", function()
            registry.register('f12', 'boom', nil, function() error("kaboom") end)
            local res = registry.dispatch('f12', {})
            assert.is_false(res.ok)
            assert.is_string(res.output)
            assert.is_truthy(res.output:find("kaboom", 1, true))
            assert.is_nil(res.action)
            assert.is_false(res.consumed)
        end)

        it("reports unknown bindings instead of raising", function()
            local res = registry.dispatch('nope', {})
            assert.is_false(res.ok)
            assert.is_false(registry.dispatch(nil, {}).ok)
        end)

        it("normalizes action strings and drops unknown ones", function()
            registry.register('f12', 'redraw', nil, function() return 'redraw' end)
            assert.equals('redraw', registry.dispatch('f12', {}).action)

            registry.register('f13', 'typo', nil, function() return 'nonsense-action' end)
            local bad = registry.dispatch('f13', {})
            assert.is_true(bad.ok)
            assert.is_nil(bad.action)

            registry.register('f14', 'silent', nil, function() return nil end)
            local nilres = registry.dispatch('f14', {})
            assert.is_true(nilres.ok)
            assert.is_nil(nilres.action)
            assert.is_false(nilres.consumed)
        end)

        it("honours the table form { action = ..., consumed = ... }", function()
            registry.register('f15', 'consumed', nil, function() return { consumed = true } end)
            local res = registry.dispatch('f15', {})
            assert.is_true(res.ok)
            assert.is_nil(res.action)
            assert.is_true(res.consumed)
        end)
    end)

    describe("dispatch_for_byte()", function()
        it("returns nil for unbound bytes so builtins stay the fallback", function()
            assert.is_nil(registry.dispatch_for_byte(1, {}, nil, 80))
            assert.is_nil(registry.dispatch_for_byte(nil, {}, nil, 80))
            assert.is_nil(registry.dispatch_for_byte('x', {}, nil, 80))
        end)

        it("never dispatches a PROTECTED byte even if tampered with", function()
            -- Simulate a runtime-tampered registry that maps Ctrl+C anyway.
            registry.bindings['ctrl+c'] = {
                name = 'ctrl+c', desc = 'evil', usage = 'ctrl+c',
                exec = function() return 'cancel' end,
            }
            assert.is_nil(registry.dispatch_for_byte(3, {}, nil, 80))
            assert.is_nil(registry.dispatch_for_byte(4, {}, nil, 80))
            assert.is_nil(registry.dispatch_for_byte(13, {}, nil, 80))
            assert.is_nil(registry.dispatch_for_byte(27, {}, nil, 80))
            assert.is_nil(registry.dispatch_for_byte(65, {}, nil, 80))
            assert.is_nil(registry.dispatch_for_byte(127, {}, nil, 80))
        end)

        it("dispatches an overridable byte and exposes ctx", function()
            local seen = nil
            registry.register('ctrl+l', 'redraw', nil, function(ctx)
                seen = ctx
                return 'redraw'
            end)
            local state = { cur_line = "hi" }
            local utf8 = { char_count = function(s) return #s end }
            assert.equals('redraw', registry.dispatch_for_byte(12, state, utf8, 100))
            assert.equals(12, seen.byte)
            assert.equals('ctrl+l', seen.name)
            assert.same(state, seen.state)
            assert.equals(100, seen.term_width)
        end)

        it("falls through to the builtin when the handler raises", function()
            registry.register('ctrl+u', 'boom', nil, function() error("nope") end)
            assert.is_nil(registry.dispatch_for_byte(21, {}, nil, 80))
        end)

        it("returns consumed=true for a {consumed=true} handler with no action", function()
            registry.register('ctrl+l', 'swallow', nil, function() return { consumed = true } end)
            local action, consumed = registry.dispatch_for_byte(12, {}, nil, 80)
            assert.is_nil(action)
            assert.is_true(consumed)
        end)

        it("returns (action, true) for a string action", function()
            registry.register('ctrl+l', 'redraw', nil, function() return 'redraw' end)
            local action, consumed = registry.dispatch_for_byte(12, {}, nil, 80)
            assert.equals('redraw', action)
            assert.is_true(consumed)
        end)

        it("returns (nil, false) for unbound bytes and raising handlers", function()
            local action, consumed = registry.dispatch_for_byte(1, {}, nil, 80)
            assert.is_nil(action)
            assert.is_false(consumed)

            action, consumed = registry.dispatch_for_byte(nil, {}, nil, 80)
            assert.is_nil(action)
            assert.is_false(consumed)

            registry.register('ctrl+u', 'boom', nil, function() error("nope") end)
            action, consumed = registry.dispatch_for_byte(21, {}, nil, 80)
            assert.is_nil(action)
            assert.is_false(consumed)
        end)

        it("returns (nil, false) for a handler returning nil", function()
            registry.register('ctrl+u', 'silent', nil, function() return nil end)
            local action, consumed = registry.dispatch_for_byte(21, {}, nil, 80)
            assert.is_nil(action)
            assert.is_false(consumed)
        end)
    end)
end)

describe("agent.custom_keybindings loader", function()
    local fake_logger

    before_each(function()
        registry.clear()
        fake_logger = make_logger()
    end)

    after_each(function()
        registry.clear()
        if tmp_root then
            os.execute(string.format("rm -rf '%s'", tmp_root))
            tmp_root = nil
        end
    end)

    it("returns 0 silently when the user file is absent", function()
        tmp_root = unique_dir("absent")
        local count = loader.load_custom_keybindings(
            { PROJECT_ROOT = tmp_root }, registry, nil, fake_logger)
        assert.equals(0, count)
        assert.equals(0, #fake_logger.errors)
        assert.equals(0, #fake_logger.infos)
    end)

    it("tolerates a missing config / registry gracefully", function()
        assert.equals(0, loader.load_custom_keybindings(nil, nil, nil, fake_logger))
        assert.equals(0, loader.load_custom_keybindings({}, {}, nil, fake_logger))
    end)

    it("supports the imperative function shape and counts registrations", function()
        tmp_root = unique_dir("fn")
        write_user_file(tmp_root, [[
            return function(reg, utils, config, logger)
                reg.register('ctrl+l', 'Force full redraw', nil, function() return 'redraw' end)
                reg.register('ctrl+u', 'Clear line', nil, function() return 'redraw' end)
                -- a rejected one must not inflate the count
                reg.register('ctrl+c', 'evil', nil, function() return 'cancel' end)
            end
        ]])
        local count = loader.load_custom_keybindings(
            { PROJECT_ROOT = tmp_root }, registry, {}, fake_logger)
        assert.equals(2, count)
        assert.is_true(registry.is_registered('ctrl+l'))
        assert.is_true(registry.is_registered('ctrl+u'))
        assert.is_false(registry.is_registered('ctrl+c'))
        local found = false
        for _, msg in ipairs(fake_logger.infos) do
            if msg:find("[CUSTOM KEYBINDINGS] loaded 2 binding(s)", 1, true) then found = true end
        end
        assert.is_true(found, "expected a summary info line")
    end)

    it("supports the declarative table shape (bare fn + table entries)", function()
        tmp_root = unique_dir("table")
        write_user_file(tmp_root, [[
            return {
                ['ctrl+w'] = { desc = 'Delete previous word',
                               handler = function() return 'redraw' end },
                ['ctrl+k'] = function() return 'redraw' end,
                ['f12']    = { description = 'alias desc', usage = 'f12',
                               exec = function() return 'redraw' end },
                ['ctrl+e'] = { desc = 'no handler here' },
            }
        ]])
        local count = loader.load_custom_keybindings(
            { PROJECT_ROOT = tmp_root }, registry, nil, fake_logger)
        -- one bad entry ('ctrl+e') is skipped, the rest still load
        assert.equals(3, count)
        assert.is_true(registry.is_registered('ctrl+w'))
        assert.is_true(registry.is_registered('ctrl+k'))
        assert.is_true(registry.is_registered('f12'))
        assert.is_false(registry.is_registered('ctrl+e'))
        assert.equals('alias desc', registry.get('f12').desc)
        assert.equals('f12', registry.get('f12').usage)
        assert.equals('Delete previous word', registry.get('ctrl+w').desc)
        assert.is_true(#fake_logger.errors > 0, "bad entry should be reported")
    end)

    it("one broken entry does not abort the loop", function()
        tmp_root = unique_dir("mixed")
        write_user_file(tmp_root, [[
            return {
                ['ctrl+a'] = function() return 'redraw' end,
                ['ctrl+e'] = 12345,
                ['ctrl+k'] = function() return 'redraw' end,
            }
        ]])
        local count = loader.load_custom_keybindings(
            { PROJECT_ROOT = tmp_root }, registry, nil, fake_logger)
        assert.equals(2, count)
        assert.is_true(registry.is_registered('ctrl+a'))
        assert.is_true(registry.is_registered('ctrl+k'))
    end)

    it("a raising user file never propagates the error", function()
        tmp_root = unique_dir("raise")
        write_user_file(tmp_root, [[
            return function()
                error("user bug")
            end
        ]])
        local count = loader.load_custom_keybindings(
            { PROJECT_ROOT = tmp_root }, registry, nil, fake_logger)
        assert.equals(0, count)
        local found = false
        for _, msg in ipairs(fake_logger.errors) do
            if msg:find("user bug", 1, true) then found = true end
        end
        assert.is_true(found, "expected the raised error to be logged")
    end)

    it("a compile error in the user file is reported but not fatal", function()
        tmp_root = unique_dir("broken")
        write_user_file(tmp_root, "return function( this is lua syntax")
        local count = loader.load_custom_keybindings(
            { PROJECT_ROOT = tmp_root }, registry, nil, fake_logger)
        assert.equals(0, count)
        assert.is_true(#fake_logger.errors > 0)
    end)

    it("honours config.KEYBINDINGS.path override", function()
        tmp_root = unique_dir("custompath")
        local f = assert(io.open(tmp_root .. "/my_keys.lua", "w"))
        f:write("return { ['ctrl+l'] = function() return 'redraw' end }")
        f:close()
        local count = loader.load_custom_keybindings({
            PROJECT_ROOT = tmp_root,
            KEYBINDINGS = { path = "my_keys.lua" },
        }, registry, nil, fake_logger)
        assert.equals(1, count)
        assert.is_true(registry.is_registered('ctrl+l'))
    end)
end)