-- Test: delegate_plan's auto-load ceilings are driven by config.HANDOFF, not literals.
--
-- Before this change the module carried `local max_files = 15` and
-- `local max_tokens_per_file = 15000` inline. They now read
-- config.HANDOFF.max_delegate_files / max_delegate_file_tokens.
--
-- These specs exist because a knob nobody exercises rots: `auto_load_plan_files`
-- sat in the defaults for months and was read by a call site that discarded its
-- return value. Pinning the wiring here means the next refactor cannot silently
-- re-detach these two ceilings from the config.

describe("delegate_plan auto-load ceilings", function()
    local mod
    local FILES
    local PAYLOAD

    setup(function()
        package.loaded["utils"] = {
            trim = function(s) return (tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")) end,
            normalize_path = function(root, p) return p end,
            read_file_range = function(path) return FILES[path] end,
        }
        package.loaded["JSON"] = {
            -- decode ignores the raw text; each spec installs the payload it wants.
            decode = function() return PAYLOAD end,
            encode = function() return "{}" end,
        }
        package.loaded["logger"] = {
            warn = function() end,
            info = function() end,
            error = function() end,
            debug = function() end,
        }

        mod = require("delegate_plan")
    end)

    -- The handler is the 4th positional argument to registry.register().
    local function handler_of()
        local captured
        mod.register({
            register = function(name, desc, usage, fn) captured = fn end,
        })
        return captured
    end

    local ROOT = "/tmp/proj"

    local function make_ctx(handoff)
        local ctx = {
            config = { PROJECT_ROOT = ROOT, HANDOFF = handoff },
            knowledge_base = {},
            pinned = {},
        }
        function ctx:add_file(path, content) self.knowledge_base[path] = content end
        function ctx:pin_file(path) self.pinned[path] = true end
        function ctx:estimate_tokens(content) return math.floor(#tostring(content) / 3.5) end
        function ctx:clear_ms_executed() end
        return ctx
    end

    local function names(n)
        local out = {}
        for i = 1, n do
            local name = string.format("f%02d.lua", i)
            out[i] = name
            FILES[ROOT .. "/" .. name] = "local x = 1\n"
        end
        return out
    end

    local function plan_of(list)
        local plan = {}
        for _, n in ipairs(list) do
            table.insert(plan, { file = n, instruction = "touch " .. n })
        end
        return plan
    end


    before_each(function()
        FILES = {}
        PAYLOAD = { plan = {}, memo = "rich memo" }
    end)

    it("honours max_delegate_files as a hard cap on auto-loaded targets", function()
        local list = names(5)
        PAYLOAD.plan = plan_of(list)
        local ctx = make_ctx({ max_delegate_files = 2, max_delegate_file_tokens = 15000 })

        local res = handler_of()("{}", ctx, "ARCHITECT")

        local loaded = 0
        for _ in pairs(ctx.knowledge_base) do loaded = loaded + 1 end
        assert.are.equal(2, loaded, "only max_delegate_files targets may be auto-loaded")
        assert.are.equal("PIPELINE_NEXT_STAGE", res.signal)
    end)

    it("rejects files above max_delegate_file_tokens and warns", function()
        FILES[ROOT .. "/huge.lua"] = string.rep("x", 35000) -- ~10000 tokens
        PAYLOAD.plan = { { file = "huge.lua", instruction = "fix" } }
        local ctx = make_ctx({ max_delegate_files = 15, max_delegate_file_tokens = 100 })

        local res = handler_of()("{}", ctx, "ARCHITECT")

        assert.is_nil(ctx.knowledge_base["huge.lua"],
            "an oversized target must not enter the knowledge_base")
        assert.is_truthy(res.output:find("too large", 1, true),
            "the operator must be told which file was skipped and why")
    end)

    it("falls back to 15 files when HANDOFF is absent", function()
        local list = names(16)
        PAYLOAD.plan = plan_of(list)
        local ctx = make_ctx(nil) -- no HANDOFF table at all

        handler_of()("{}", ctx, "ARCHITECT")

        local loaded = 0
        for _ in pairs(ctx.knowledge_base) do loaded = loaded + 1 end
        assert.are.equal(15, loaded, "documented default ceiling must hold without config")
    end)

    it("accepts a target under the configured token ceiling", function()
        FILES[ROOT .. "/small.lua"] = "local y = 2\n"
        PAYLOAD.plan = { { file = "small.lua", instruction = "fix" } }
        local ctx = make_ctx({ max_delegate_files = 15, max_delegate_file_tokens = 15000 })

        handler_of()("{}", ctx, "ARCHITECT")

        assert.is_truthy(ctx.knowledge_base["small.lua"])
        assert.is_truthy(ctx.pinned["small.lua"], "auto-loaded targets are pinned")
    end)
end)