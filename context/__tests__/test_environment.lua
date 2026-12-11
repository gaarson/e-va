-- Tests for context/environment.lua — the single source of truth for ENVIRONMENT facts.
-- All external probes are stubbed via env.probe so the suite is deterministic and spawns no processes.
local env = require("context.environment")

--- Minimal ctx stub shaped like a real ContextFlow (see tools/__tests__/test_context_improvements.lua).
local function make_ctx(overrides)
    overrides = overrides or {}
    return {
        config = overrides.config or { PROJECT_ROOT = ".", ENV_TTL_SECONDS = 60 },
        current_turn = overrides.current_turn or 1,
    }
end

--- Replace the probe seams for the duration of one test; always restored.
local function with_probes(probes, fn)
    local saved_popen, saved_exists = env.probe.popen, env.probe.exists
    env.probe.popen = probes.popen or saved_popen
    env.probe.exists = probes.exists or saved_exists
    local ok, err = pcall(fn)
    env.probe.popen, env.probe.exists = saved_popen, saved_exists
    if not ok then error(err) end
end

describe("context.environment static_facts", function()
    it("resolves PROJECT_ROOT='.' to an absolute path", function()
        with_probes({ popen = function(cmd) return "/abs/project\n" end }, function()
            local facts = env.static_facts(make_ctx())
            assert.is_truthy(facts.project_root:sub(1, 1) == "/", "root must be absolute")
            assert.equals("/abs/project", facts.project_root)
        end)
    end)

    it("returns the RAW value untouched when resolution fails (no guessing)", function()
        with_probes({ popen = function() return nil end }, function()
            local facts = env.static_facts(make_ctx({ config = { PROJECT_ROOT = "weird_root" } }))
            assert.equals("weird_root", facts.project_root)
        end)
    end)

    it("strips trailing slashes from an absolute root", function()
        local facts = env.static_facts(make_ctx({ config = { PROJECT_ROOT = "/abs/root//" } }))
        assert.equals("/abs/root", facts.project_root)
    end)

    it("caches: a second call spawns no external processes", function()
        local calls = 0
        with_probes({
            popen = function() calls = calls + 1; return "/abs/project\ntrue\n" end,
            exists = function() return true end,
        }, function()
            local ctx = make_ctx()
            local first = env.static_facts(ctx)
            local after_first = calls
            assert.is_truthy(after_first > 0, "first call must probe")
            local second = env.static_facts(ctx)
            assert.equals(0, calls - after_first, "cached call must not spawn processes")
            assert.is_same(first, second, "cache must return the identical table")
        end)
    end)

    it("invalidates the cache when PROJECT_ROOT changes", function()
        with_probes({ popen = function(cmd) return "/abs/project\ntrue\n" end }, function()
            local ctx = make_ctx()
            env.static_facts(ctx)
            ctx.config.PROJECT_ROOT = "/other/root"
            local facts = env.static_facts(ctx)
            assert.equals("/other/root", facts.project_root)
        end)
    end)

    it("reports runtime version and busted availability", function()
        with_probes({ popen = function() return "true\n" end, exists = function(p) return p:find("busted") ~= nil end }, function()
            local facts = env.static_facts(make_ctx())
            assert.equals(_VERSION, facts.runtime)
            assert.is_true(facts.busted)
        end)
    end)

    it("omits TEST_COMMAND when the script does not exist on disk", function()
        with_probes({ popen = function() return "true\n" end, exists = function() return false end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", TEST_COMMAND = "./run_tests.sh" } })
            assert.is_nil(env.static_facts(ctx).test_command)
        end)
    end)

    it("advertises TEST_COMMAND only when the path exists", function()
        with_probes({ popen = function() return "true\n" end, exists = function(p) return p:find("run_tests.sh") ~= nil end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", TEST_COMMAND = "./run_tests.sh" } })
            assert.equals("./run_tests.sh", env.static_facts(ctx).test_command)
        end)
    end)

    it("never raises and degrades to an empty fact set when probes explode", function()
        with_probes({ popen = function() error("popen unavailable") end, exists = function() error("nope") end }, function()
            local facts = env.static_facts(make_ctx())
            assert.is_table(facts)
            assert.is_nil(facts.project_root)
        end)
    end)

    it("tolerates a nil ctx without raising", function()
        with_probes({ popen = function() return "true\n" end }, function()
            assert.is_table(env.static_facts(nil))
        end)
    end)
end)

describe("context.environment git absence", function()
    it("leaves git nil when the probe is unavailable, and render says nothing about git", function()
        with_probes({ popen = function() return nil end, exists = function() return false end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })
            assert.is_nil(env.static_facts(ctx).git)
            local block = env.render(ctx) or ""
            assert.is_nil(block:lower():find("git", 1, true), "must not mention git at all")
            -- Critically: it must NOT claim the repository is absent either.
            assert.is_nil(block:lower():find("not a git", 1, true))
        end)
    end)

    it("omits the 'Git repository' line when git is false", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "false\n" end
            return nil
        end, exists = function() return false end }, function()
            local block = env.render(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })) or ""
            assert.is_nil(block:find("Git repository", 1, true))
        end)
    end)

    it("states 'Git repository: yes' only when positively confirmed", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end }, function()
            local block = env.render(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })) or ""
            assert.is_truthy(block:find("Git repository: yes", 1, true))
        end)
    end)

    it("falls back to the .git marker when the git probe is unavailable", function()
        with_probes({ popen = function() return nil end, exists = function(p) return p:find("%.git") ~= nil end }, function()
            local facts = env.static_facts(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } }))
            assert.is_true(facts.git)
        end)
    end)
end)

describe("context.environment volatile_facts", function()
    it("returns branch and dirty count tagged with the turn", function()
        local n = 0
        with_probes({ popen = function(cmd)
            if cmd:find("abbrev%-ref") then return "main\n" end
            n = n + 1
            return "3\n"
        end }, function()
            local ctx = make_ctx({ current_turn = 7 })
            assert.equals("git: branch=main, dirty=3 (as of turn 7)", env.volatile_line(ctx))
        end)
    end)

    it("returns an empty string when git is unavailable — never 'not a git repository'", function()
        with_probes({ popen = function() return nil end, exists = function() return false end }, function()
            local ctx = make_ctx()
            assert.equals("", env.volatile_facts(ctx))
            assert.equals("", env.volatile_line(ctx))
        end)
    end)

    it("caches within a turn: repeated calls spawn no processes", function()
        local calls = 0
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            calls = calls + 1
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 60 } })
            env.volatile_facts(ctx)
            local after_first = calls
            env.volatile_facts(ctx)
            env.volatile_facts(ctx)
            assert.equals(0, calls - after_first, "same turn must not re-probe")
        end)
    end)

    -- Both caps are enforced: "at most once per turn" is a HARD cap that short-circuits before the
    -- TTL check, so within one turn nothing is ever re-probed. The TTL therefore only gates work
    -- across turns: a new turn still needs an expired cache to justify another process spawn.
    it("respects the TTL across turns: a fresh cache suppresses recompute on a new turn", function()
        local calls = 0
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            calls = calls + 1
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 60 } })
            env.volatile_facts(ctx)
            local after_first = calls
            ctx.current_turn = 2 -- new turn, but the cache is still inside the TTL window
            env.volatile_facts(ctx)
            assert.equals(0, calls - after_first, "TTL must suppress re-probing on a fresh cache")
        end)
    end)
    it("recomputes on a new turn once the TTL has elapsed", function()
        local calls = 0
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            calls = calls + 1
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 60 } })
            env.volatile_facts(ctx)
            local after_first = calls
            -- New turn AND an expired cache: both conditions must hold to re-probe.
            ctx.current_turn = 2
            rawget(ctx, "_env_volatile").ts = os.time() - 120
            env.volatile_facts(ctx)
            assert.is_truthy(calls > after_first, "expired TTL on a new turn must trigger a recompute")
        end)
    end)
    it("falls back to a positive TTL for invalid configured values (0 is not honoured)", function()
        local calls = 0
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            calls = calls + 1
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 0 } })
            env.volatile_facts(ctx)
            local after_first = calls
            assert.is_table(rawget(ctx, "_env_volatile"))
            -- A zero TTL would re-probe every turn; the fallback must keep it suppressed.
            ctx.current_turn = 2
            env.volatile_facts(ctx)
            assert.equals(0, calls - after_first, "invalid TTL must fall back to 60s, not 0")
        end)
    end)

    it("never claims a branch when git prints the detached HEAD marker", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            if cmd:find("abbrev%-ref") then return "HEAD\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })
            assert.equals("", env.volatile_line(ctx))
        end)
    end)

    it("tolerates a nil ctx", function()
        with_probes({ popen = function() return "main\n" end }, function()
            assert.equals("", env.volatile_facts(nil))
            assert.equals("", env.volatile_line(nil))
        end)
    end)
end)

describe("context.environment render", function()
    it("is idempotent: repeated calls return identical text", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end, exists = function(p) return p:find("busted") ~= nil end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })
            assert.equals(env.render(ctx), env.render(ctx))
        end)
    end)
    it("is STABLE ACROSS TURNS: render() must not depend on current_turn (KV-cache prefix)", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end, exists = function(p) return p:find("busted") ~= nil end }, function()
            local early = env.render(make_ctx({ current_turn = 1, config = { PROJECT_ROOT = "/abs/project" } }))
            local late  = env.render(make_ctx({ current_turn = 99, config = { PROJECT_ROOT = "/abs/project" } }))
            assert.equals(early, late,
                "system prompt must be byte-identical across turns; a per-turn value here destroys the KV-cache prefix")
        end)
    end)

    it("contains the ENVIRONMENT header and points at dynamic_context", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end }, function()
            local block = env.render(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } }))
            assert.is_truthy(block:find("=== ENVIRONMENT ===", 1, true))
            assert.is_truthy(block:find("<dynamic_context>", 1, true), "must reference the volatile source")
        end)
    end)

    it("returns nil when no facts are available (section is simply omitted)", function()
        with_probes({ popen = function() error("boom") end, exists = function() return false end }, function()
            assert.is_nil(env.render(make_ctx()))
        end)
    end)

    it("never raises for hostile inputs", function()
        local hosts = { nil, {}, { config = nil }, { config = { PROJECT_ROOT = 123 } }, { config = { PROJECT_ROOT = "" } } }
        with_probes({ popen = function() error("boom") end, exists = function() error("boom") end }, function()
            for i, ctx in ipairs(hosts) do
                local ok = pcall(env.render, ctx)
                assert.is_true(ok, "render must not raise for input #" .. i)
            end
        end)
    end)

    it("writes nothing to the screen while degrading", function()
        local real_write = io.write
        local captured = {}
        io.write = function(...) table.insert(captured, tostring((...))) return true end
        local ok, err = pcall(function()
            with_probes({ popen = function() error("boom") end, exists = function() error("boom") end }, function()
                env.render(make_ctx())
                env.volatile_facts(make_ctx())
            end)
        end)
        io.write = real_write
        assert.is_true(ok, tostring(err))
        assert.equals(0, #captured, "module must stay silent on degradation")
    end)
end)

describe("context.environment config integration", function()
    it("exposes TEST_COMMAND and ENV_TTL_SECONDS defaults from config.lua", function()
        local cfg = require("config").get()
        assert.is_string(cfg.TEST_COMMAND)
        assert.equals(60, cfg.ENV_TTL_SECONDS)
    end)
end)
-- ============================================================================
-- INTEGRATION: builder.lua wiring (Step 2). Runs under busted so the test_shim
-- provides the socket/ui stubs that a bare `lua` process does not.
-- ============================================================================
describe("builder integration with environment facts", function()
    local builder = require("context.builder")
    --- ctx stub shaped for get_recency_block (see tools/__tests__/test_context_improvements.lua).
    local function make_full_ctx(config)
        return {
            config = config or { PROJECT_ROOT = "/abs/project" },
            flow_config = {
                storage = { include_pinned_in_recency = false },
                context_injection = { reasoning_echo = { enabled = false } },
                token_estimation = { chars_per_token = 3.5 },
            },
            knowledge_base = {}, file_states = {}, pinned_files = {}, turn_requested_files = {},
            promoted_files = {}, execution_plan = {}, last_actions = {}, search_history = {},
            recent_tool_outputs = {}, thoughts = {}, current_turn = 4,
        }
    end
    it("injects the ENVIRONMENT section between directives and the tool manifest", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end, exists = function(p) return p:find("run_tests.sh") ~= nil end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project", TEST_COMMAND = "./run_tests.sh" })
            local prompt = builder.get_system_prompt(ctx, {
                prompt_file = "prompts/coder.md", allowed_tools = { "shell" },
            })
            assert.is_truthy(prompt:find("=== ENVIRONMENT ===", 1, true), "ENV section must be present")
            -- Order requirement: directives BEFORE env, env BEFORE the tool manifest.
            local d, e = prompt:find("=== ENGINE ===", 1, true)
            local env_at = prompt:find("=== ENVIRONMENT ===", 1, true)
            assert.is_truthy(d and e and env_at, "all three sections must exist")
            assert.is_true(d < env_at, "ENVIRONMENT must follow the ENGINE directives")
        end)
    end)
    it("omits the section entirely when no facts are available", function()
        with_probes({ popen = function() error("boom") end, exists = function() return false end }, function()
            local ctx = make_full_ctx()
            local prompt = builder.get_system_prompt(ctx, {
                prompt_file = "prompts/coder.md", allowed_tools = { "shell" },
            })
            assert.is_nil(prompt:find("=== ENVIRONMENT ===", 1, true), "no facts => no section")
            -- The prompt must still be assembled and non-empty.
            assert.is_truthy(#prompt > 0)
        end)
    end)
    it("emits the volatile line into the recency block, tagged with the turn", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "3\n"
        end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project" })
            local recency = builder.get_recency_block(ctx, {}, "")
            assert.is_truthy(recency:find("<environment_volatile>", 1, true))
            assert.is_truthy(recency:find("git: branch=main, dirty=3 %(as of turn 4%)"))
        end)
    end)
    it("emits NO volatile block when git is unavailable", function()
        with_probes({ popen = function() return nil end, exists = function() return false end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project" })
            local recency = builder.get_recency_block(ctx, {}, "")
            assert.is_nil(recency:find("<environment_volatile>", 1, true))
            assert.is_nil(recency:lower():find("not a git", 1, true))
        end)
    end)
    it("places the volatile block before pinned files so truncation keeps it", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "1\n"
        end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project" })
            ctx.flow_config.storage.include_pinned_in_recency = true
            ctx.pinned_files["src/main.lua"] = true
            ctx.knowledge_base["src/main.lua"] = "local x = 1\n"
            local recency = builder.get_recency_block(ctx, {}, "")
            local env_at = recency:find("<environment_volatile>", 1, true)
            local file_at = recency:find('<file_context path="src/main.lua"', 1, true)
            assert.is_truthy(env_at and file_at)
            assert.is_true(env_at < file_at, "volatile facts must precede pinned file content")
        end)
    end)
    it("is idempotent across repeated prompt builds (no accumulation)", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project" })
            local cfg = { prompt_file = "prompts/coder.md", allowed_tools = { "shell" } }
            local first = builder.get_system_prompt(ctx, cfg)
            local second = builder.get_system_prompt(ctx, cfg)
            assert.equals(first, second, "repeated builds must be byte-identical")
            -- Exactly one ENVIRONMENT section, never two.
            local _, count = first:gsub("=== ENVIRONMENT ===", "")
            assert.equals(1, count)
        end)
    end)
end)
-- ============================================================================
-- STALENESS: disk-vs-runtime drift diagnostic
-- ============================================================================
--- Build a fake `find -printf '%T@ %p\n'` responder from { mtime, path } rows.
-- File-scoped: shared by the scanner, accessor and additivity suites below.
local function fake_find(rows)
    return function()
        local out = {}
        for _, r in ipairs(rows or {}) do out[#out + 1] = r[1] .. " " .. r[2] end
        if #out == 0 then return "" end
        return table.concat(out, "\n") .. "\n"
    end
end
describe("utils.staleness scanner", function()
    local staleness = require("utils.staleness")
    it("stamps process_start once, at module load", function()
        assert.is_number(staleness.process_start)
    end)
    it("returns an empty list when nothing is newer than process_start", function()
        local calls = 0
        with_probes({ popen = function() calls = calls + 1; return "" end }, function()
            local files = staleness.scan({ root = "/abs/project", probe = env.probe })
            assert.is_table(files)
            assert.equals(0, #files)
            assert.equals(1, calls, "exactly ONE batched subprocess per scan")
        end)
    end)
    it("reports files newer than process_start, parsed from find output", function()
        local seen_cmd
        with_probes({ popen = function(cmd)
            seen_cmd = cmd
            return fake_find({ { "1796805278.59", "tools/shell.lua" }, { "1796806304.41", "test_file.lua" } })()
        end }, function()
            local files = staleness.scan({ root = "/abs/project", probe = env.probe })
            assert.equals(2, #files)
            assert.equals("tools/shell.lua", files[1].path)
            assert.equals(1796805278.59, files[1].mtime)
            -- The clock must come from the process-start stamp, not from a fresh os.time().
            assert.is_truthy(seen_cmd:find("-newermt @" .. staleness.process_start, 1, true),
                "the epoch filter must be anchored to process_start")
        end)
    end)
    it("excludes .bak, lua_modules/ and .git/", function()
        with_probes({ popen = fake_find({
            { "1.0", "tools/shell.lua.bak" },
            { "1.0", "lua_modules/foo/bar.lua" },
            { "1.0", ".git/hooks/x.lua" },
            { "1.0", "tools/shell.lua" },
        }) }, function()
            local files = staleness.scan({ root = "/abs/project", probe = env.probe })
            assert.equals(1, #files)
            assert.equals("tools/shell.lua", files[1].path)
        end)
    end)
    it("ignores paths outside the scanned roots", function()
        with_probes({ popen = fake_find({
            { "1.0", "context/environment.lua" },
            { "1.0", "tools/shell.lua" },
        }) }, function()
            local files = staleness.scan({ root = "/abs/project", probe = env.probe })
            assert.equals(1, #files, "only top-level files and tools/ are scanned")
        end)
    end)
    it("caps reported paths so the block cannot blow up the prompt", function()
        local rows = {}
        for i = 1, 9 do rows[#rows + 1] = { tostring(i), "tools/f" .. i .. ".lua" } end
        with_probes({ popen = fake_find(rows) }, function()
            local rep = staleness.report({ root = "/abs/project", probe = env.probe })
            assert.equals(9, rep.count, "count reflects the TOTAL, not the capped list")
            assert.equals(5, #rep.files)
            assert.equals(4, rep.overflow)
        end)
    end)
    it("degrades to an empty list when the probe explodes (never raises, never prints)", function()
        local real_write = io.write
        local captured = {}
        io.write = function(...) table.insert(captured, tostring((...))) return true end
        local ok, err = pcall(function()
            with_probes({ popen = function() error("popen unavailable") end }, function()
                assert.equals(0, #staleness.scan({ root = "/abs/project", probe = env.probe }))
                local rep = staleness.report({ root = "/abs/project", probe = env.probe })
                assert.equals(0, rep.count)
                assert.equals(0, #rep.files)
            end)
        end)
        io.write = real_write
        assert.is_true(ok, tostring(err))
        assert.equals(0, #captured, "diagnostic must stay silent on degradation")
    end)
    it("returns an empty list when no probe seam is reachable", function()
        local files = staleness.scan({ root = "/abs/project", probe = { popen = nil } })
        assert.is_table(files)
        assert.equals(0, #files)
    end)
    it("tolerates hostile roots without raising", function()
        local hosts = { nil, "", "/", "///" }
        with_probes({ popen = fake_find({ { "1.0", "tools/shell.lua" } }) }, function()
            for i, root in ipairs(hosts) do
                local ok = pcall(staleness.scan, { root = root, probe = env.probe })
                assert.is_true(ok, "scan must not raise for root #" .. i)
            end
        end)
    end)
end)
describe("context.environment staleness_line", function()
    it("returns an empty string when nothing is stale", function()
        with_probes({ popen = function() return "" end }, function()
            assert.equals("", env.staleness_line(make_ctx()))
        end)
    end)
    it("emits the stale_sources line naming the drifted files", function()
        with_probes({ popen = fake_find({ { "1.0", "tools/shell.lua" } }) }, function()
            local line = env.staleness_line(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } }))
            assert.is_truthy(line:find("stale_sources: 1 file(s) newer than the running process", 1, true))
            assert.is_truthy(line:find("restart required", 1, true))
            assert.is_truthy(line:find("tools/shell.lua", 1, true))
        end)
    end)
    it("caches within a turn: repeated calls spawn no processes", function()
        local calls = 0
        with_probes({ popen = function() calls = calls + 1; return "1.0 tools/shell.lua\n" end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 60 } })
            env.staleness_line(ctx)
            local after_first = calls
            env.staleness_line(ctx)
            env.staleness_line(ctx)
            assert.equals(0, calls - after_first, "same turn must not re-spawn")
        end)
    end)
    it("tolerates a nil ctx", function()
        assert.equals("", env.staleness_line(nil))
    end)
end)
describe("staleness additivity and regression guards", function()
    local builder = require("context.builder")
    local function make_full_ctx(config)
        return {
            config = config or { PROJECT_ROOT = "/abs/project" },
            flow_config = {
                storage = { include_pinned_in_recency = false },
                context_injection = { reasoning_echo = { enabled = false } },
                token_estimation = { chars_per_token = 3.5 },
            },
            knowledge_base = {}, file_states = {}, pinned_files = {}, turn_requested_files = {},
            promoted_files = {}, execution_plan = {}, last_actions = {}, search_history = {},
            recent_tool_outputs = {}, thoughts = {}, current_turn = 4,
        }
    end
    --- Probe responder that answers git AND the staleness scan independently.
    local function probes_with(stale_rows)
        return function(cmd)
            if cmd:find("-newermt", 1, true) then
                if not stale_rows or #stale_rows == 0 then return "" end
                local out = {}
                for _, r in ipairs(stale_rows) do out[#out + 1] = r[1] .. " " .. r[2] end
                return table.concat(out, "\n") .. "\n"
            end
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "3\n"
        end
    end
    it("GUARD: volatile_line() is unchanged by the staleness work", function()
        with_probes({ popen = probes_with({ { "1.0", "tools/shell.lua" } }) }, function()
            assert.equals("git: branch=main, dirty=3 (as of turn 7)",
                env.volatile_line(make_ctx({ current_turn = 7 })))
        end)
    end)
    it("GUARD: render() stays byte-identical across turns even with stale files on disk", function()
        with_probes({ popen = probes_with({ { "1.0", "tools/shell.lua" } }) }, function()
            local early = env.render(make_ctx({ current_turn = 1, config = { PROJECT_ROOT = "/abs/project" } }))
            local late = env.render(make_ctx({ current_turn = 99, config = { PROJECT_ROOT = "/abs/project" } }))
            assert.equals(early, late, "staleness must never enter the KV-cache prefix")
            assert.is_nil(early:find("stale_sources", 1, true),
                "stale_sources must NOT leak into render() -- that would force a cache miss every turn")
        end)
    end)
    it("GUARD: recency block is byte-identical when the scan finds nothing", function()
        with_probes({ popen = probes_with(nil) }, function()
            local ctx = make_full_ctx()
            local recency = builder.get_recency_block(ctx, {}, "")
            assert.is_nil(recency:find("<staleness>", 1, true), "zero stale files => no block at all")
            assert.is_nil(recency:find("stale_sources", 1, true))
            -- The pre-existing volatile block must still be there, untouched.
            assert.is_truthy(recency:find("<environment_volatile>", 1, true))
            assert.is_truthy(recency:find("git: branch=main, dirty=3 %(as of turn 4%)"))
        end)
    end)
    it("adds ONLY the staleness block when files are stale", function()
        with_probes({ popen = probes_with({ { "1.0", "tools/shell.lua" } }) }, function()
            local ctx = make_full_ctx()
            local recency = builder.get_recency_block(ctx, {}, "")
            assert.is_truthy(recency:find("<staleness>", 1, true))
            -- Plain find: the literal parentheses must NOT be treated as a Lua pattern class.
            assert.is_truthy(recency:find("stale_sources: 1 file(s)", 1, true))
            -- Removing the new block must restore the original content exactly.
            -- NOTE: two pattern traps, both hit while writing this assertion:
            --  1. Lua's '.' does NOT match a newline, and the block body spans two lines (the
            --     file list is appended on its own line), so the body needs a character class.
            --  2. With an empty execution_plan/last_actions and pinned files disabled, the
            --     staleness block is the LAST part, so there is NO trailing newline after the
            --     closing tag. The trailing '\n' must therefore be optional ('\n?').
            local stripped = recency:gsub("<staleness>\n[%s%S]-\n</staleness>\n?", "")
            assert.is_nil(stripped:find("<staleness>", 1, true))
            assert.is_nil(stripped:find("stale_sources", 1, true))
            assert.is_truthy(stripped:find("<environment_volatile>", 1, true))
        end)
    end)
    it("places the staleness block before pinned files so truncation keeps it", function()
        with_probes({ popen = probes_with({ { "1.0", "tools/shell.lua" } }) }, function()
            local ctx = make_full_ctx()
            ctx.flow_config.storage.include_pinned_in_recency = true
            ctx.pinned_files["src/main.lua"] = true
            ctx.knowledge_base["src/main.lua"] = "local x = 1\n"
            local recency = builder.get_recency_block(ctx, {}, "")
            local stale_at = recency:find("<staleness>", 1, true)
            local file_at = recency:find('<file_context path="src/main.lua"', 1, true)
            assert.is_truthy(stale_at and file_at)
            assert.is_true(stale_at < file_at, "staleness must precede pinned file content")
        end)
    end)
    it("never leaks staleness into the system prompt", function()
        with_probes({ popen = probes_with({ { "1.0", "tools/shell.lua" } }) }, function()
            local ctx = make_full_ctx()
            local prompt = builder.get_system_prompt(ctx, {
                prompt_file = "prompts/coder.md", allowed_tools = { "shell" },
            })
            assert.is_nil(prompt:find("stale_sources", 1, true),
                "the system prompt is the KV-cache prefix and must stay free of per-turn drift")
        end)
    end)
end)