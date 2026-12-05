-- Tests for Batch TASKS functionality:
-- 1. agent/task.lua: setup_and_run_task
-- 2. tools/task_complete.lua: execution plan progression
-- 3. Pipeline max_turns behavior

describe("agent/task.lua - setup_and_run_task", function()

    local calls = {}

    package.loaded["ui"] = {
        printer = {
            pipe_marker = function(_) end,
            line = function(_) end,
            banner = function(_, _) end,
            highlight = function(_, _) end,
            auto_loop_message = function(_, _) end,
        },
        input = { read_line = function(_) return nil end },
        pipeline_ui = {
            start_hitl_session = function(_) end,
            get_user_input = function(_) return nil end,
            print_help = function() end,
        },
        colors = { blue = "b", cyan = "c" },
        diagnostics = { print_startup_diagnostics = function(_, _) end },
        crash_report = { print_crash_report = function(_, _) end, print_signal_received = function(_) end },
        progress = { batch_task_header = function(_, _, _) end },
    }
    package.loaded["ui.command_parser"] = {
        parse = function(input, _)
            local t = (input or ""):gsub("^%s*(.-)%s*$", "%1")
            if t == "/go" then return { action = "NEXT_STAGE", message = "ok" }
            elseif t == "/exit" then return { action = "ABORT", message = "bye" }
            else return { action = "MESSAGE", message = t } end
        end,
        HELP_TEXT = "",
    }
    package.loaded["logger"] = {
        info = function() end, warn = function() end, error = function() end,
        log_final_dump = function() end, set_debug = function(_) end,
    }

    local mock_utils = {
        explore_directory = function(_, _, _) return "file1.lua (10 lines)\nREADME.md (5 lines)\n" end,
        read_file_range = function(path)
            if path:find("README.md") then return "# Project README\nSome docs." end
            if path:find("TARGET_FILE") then return "-- target file content" end
            return nil
        end,
        normalize_path = function(root, p) return p end,
        trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        deep_merge = function(a, b)
            local r = {}
            for k, v in pairs(a) do r[k] = v end
            for k, v in pairs(b) do r[k] = v end
            return r
        end,
    }

    local function make_ctx()
        local files_added = {}
        local messages = {}
        local pinned = {}
        return {
            files_added = files_added,
            messages = messages,
            pinned = pinned,
            file_tree = nil,
            reset = function(self)
                for k in pairs(files_added) do files_added[k] = nil end
                for i = #messages, 1, -1 do table.remove(messages) end
                for k in pairs(pinned) do pinned[k] = nil end
                self.file_tree = nil
            end,
            add_file = function(self, path, content) files_added[path] = content end,
            pin_file = function(self, path) pinned[path] = true end,
            add_message = function(self, agent, role, content)
                table.insert(messages, { agent = agent, role = role, content = content })
            end,
        }
    end

    local function make_config(overrides)
        local cfg = {
            PROJECT_ROOT = "/tmp/test_project",
            PIPELINE = {
                { stage = "ARCH", mode = "interactive", agents = {"ARCHITECT"} },
                { stage = "CODE", mode = "interactive", agents = {"CODER"} },
            },
            PIPELINE_SETTINGS = { MAX_TURNS = 100 },
            AGENTS = {
                ARCHITECT = { name = "ARCHITECT" },
                CODER = { name = "CODER" },
            },
        }
        if overrides then
            for k, v in pairs(overrides) do cfg[k] = v end
        end
        return cfg
    end

    local logger = { info = function() end, warn = function() end, error = function() end }

    before_each(function()
        calls = {}
        package.loaded["agent.task"] = nil
    end)

    it("passes instruction as initial user message to first pipeline agent", function()
        local ctx = make_ctx()
        local config = make_config()
        local execute_pipeline_fn = function(c, cfg, lg, run_fn, sf)
            table.insert(calls, { fn = "execute_pipeline" })
        end
        local run_agent_turn_fn = function() return nil end

        local task_mod = require("agent.task")
        task_mod.setup_and_run_task(nil, "Fix the bug in main.lua", nil, ctx, config, mock_utils, logger, execute_pipeline_fn, run_agent_turn_fn, "/tmp/state.json")

        assert.equals(1, #calls, "execute_pipeline_fn should be called once")
        assert.equals(1, #ctx.messages, "One message should be added")
        assert.equals("ARCHITECT", ctx.messages[1].agent)
        assert.equals("user", ctx.messages[1].role)
        assert.truthy(ctx.messages[1].content:find("Fix the bug in main.lua"))
        assert.truthy(ctx.messages[1].content:find("^TASK: "))
    end)

    it("includes README content in initial message when present", function()
        local ctx = make_ctx()
        local config = make_config()
        local task_mod = require("agent.task")
        task_mod.setup_and_run_task(nil, "Do something", nil, ctx, config, mock_utils, logger, function() end, function() return nil end, "/tmp/state.json")

        assert.truthy(ctx.messages[1].content:find("# Project README"))
        assert.truthy(ctx.files_added["README.md"])
    end)

    it("includes task_file content in initial message when provided", function()
        local ctx = make_ctx()
        local config = make_config()
        local task_mod = require("agent.task")
        task_mod.setup_and_run_task("TARGET_FILE.lua", "Modify this file", nil, ctx, config, mock_utils, logger, function() end, function() return nil end, "/tmp/state.json")

        assert.truthy(ctx.messages[1].content:find("-- target file content"))
        assert.truthy(ctx.messages[1].content:find("TARGET_FILE.lua"))
    end)

    it("handles nil instruction gracefully", function()
        local ctx = make_ctx()
        local config = make_config()
        local task_mod = require("agent.task")
        task_mod.setup_and_run_task(nil, nil, nil, ctx, config, mock_utils, logger, function() end, function() return nil end, "/tmp/state.json")

        assert.truthy(ctx.messages[1].content:find("No task instruction provided"))
    end)

    it("handles empty string instruction gracefully", function()
        local ctx = make_ctx()
        local config = make_config()
        local task_mod = require("agent.task")
        task_mod.setup_and_run_task(nil, "", nil, ctx, config, mock_utils, logger, function() end, function() return nil end, "/tmp/state.json")

        assert.truthy(ctx.messages[1].content:find("No task instruction provided"))
    end)

    it("resets context before building initial state", function()
        local ctx = make_ctx()
        ctx:add_file("stale.lua", "old content")
        ctx:add_message("OLD_AGENT", "user", "old message")

        local config = make_config()
        local task_mod = require("agent.task")
        task_mod.setup_and_run_task(nil, "New task", nil, ctx, config, mock_utils, logger, function() end, function() return nil end, "/tmp/state.json")

        assert.is_nil(ctx.files_added["stale.lua"])
        assert.equals(1, #ctx.messages)
        assert.truthy(ctx.messages[1].content:find("^TASK: New task"))
    end)

    it("applies max_turns override and restores after", function()
        local ctx = make_ctx()
        local config = make_config()
        local captured = nil
        local task_mod = require("agent.task")
        task_mod.setup_and_run_task(nil, "Test", 42, ctx, config, mock_utils, logger,
            function(c, cfg) captured = cfg.PIPELINE_SETTINGS.MAX_TURNS end,
            function() return nil end, "/tmp/state.json")

        assert.equals(42, captured)
        assert.equals(100, config.PIPELINE_SETTINGS.MAX_TURNS)
    end)

    it("uses first agent from PIPELINE config", function()
        local ctx = make_ctx()
        local config = make_config({
            PIPELINE = { { stage = "X", mode = "interactive", agents = {"CUSTOM_AGENT"} } },
        })
        local task_mod = require("agent.task")
        task_mod.setup_and_run_task(nil, "Hello", nil, ctx, config, mock_utils, logger, function() end, function() return nil end, "/tmp/state.json")

        assert.equals("CUSTOM_AGENT", ctx.messages[1].agent)
    end)
end)


describe("tools/task_complete.lua - execution plan progression", function()

    -- Load the module via loadfile to avoid require path issues
    local function load_task_complete()
        local path = "tools/task_complete.lua"
        local chunk, err = loadfile(path)
        if not chunk then
            -- Try absolute path
            local abs = os.getenv("PROJECT_ROOT") or "."
            chunk, err = loadfile(abs .. "/tools/task_complete.lua")
        end
        assert.is_not_nil(chunk, "Cannot load task_complete.lua: " .. tostring(err))
        return chunk()
    end

    local function make_registry()
        local registered = {}
        local reg = { registered = registered }
        function reg.register(name, desc, syntax, handler, extra, manifest, no_arg_ok)
            registered[name] = { handler = handler }
        end
        return reg
    end

    local function get_handler()
        local mod = load_task_complete()
        local reg = make_registry()
        mod.register(reg)
        local entry = reg.registered["task_complete"]
        assert.is_not_nil(entry, "task_complete should be registered")
        return entry.handler
    end

    local function make_ctx(plan, current_idx)
        return {
            execution_plan = plan or {},
            current_task_index = current_idx or 1,
            file_states = {},
            clear_ms_executed = function(self) end,
        }
    end

    it("returns PIPELINE_NEXT_STAGE when no execution_plan exists", function()
        local handler = get_handler()
        local ctx = make_ctx({}, 1)
        local result = handler(nil, ctx, "CODER")

        assert.equals("PIPELINE_NEXT_STAGE", result.signal)
        assert.truthy(result.output:find("Task marked as complete"))
    end)

    it("advances to next step when current_task_index < total", function()
        local plan = {
            { file = "step1.lua", instruction = "Do step 1" },
            { file = "step2.lua", instruction = "Do step 2" },
            { file = "step3.lua", instruction = "Do step 3" },
        }
        local handler = get_handler()
        local ctx = make_ctx(plan, 1)
        local result = handler(nil, ctx, "CODER")

        assert.is_nil(result.signal)
        assert.equals(2, ctx.current_task_index)
        assert.truthy(result.output:find("Step 1/3 complete"))
        assert.truthy(result.output:find("step2.lua"))
    end)

    it("signals PIPELINE_NEXT_STAGE at last step with completion report", function()
        local plan = {
            { file = "a.lua", instruction = "Task A" },
            { file = "b.lua", instruction = "Task B" },
        }
        local handler = get_handler()
        local ctx = make_ctx(plan, 2)
        ctx.file_states = {
            ["a.lua"] = "MODIFIED",
            ["b.lua"] = "CREATED",
            ["c.lua"] = "READ_ONLY",
        }
        local result = handler(nil, ctx, "CODER")

        assert.equals("PIPELINE_NEXT_STAGE", result.signal)
        assert.truthy(result.output:find("ALL TASKS COMPLETE"))
        assert.truthy(result.output:find("a.lua"))
        assert.truthy(result.output:find("b.lua"))
        assert.falsy(result.output:find("c.lua"))
        assert.equals(3, ctx.current_task_index)
    end)

    it("handles single-step plan correctly", function()
        local plan = { { file = "only.lua", instruction = "Only task" } }
        local handler = get_handler()
        local ctx = make_ctx(plan, 1)
        local result = handler(nil, ctx, "CODER")

        assert.equals("PIPELINE_NEXT_STAGE", result.signal)
        assert.truthy(result.output:find("ALL TASKS COMPLETE"))
    end)

    it("initializes execution_plan if nil (defensive)", function()
        local handler = get_handler()
        local ctx = {
            execution_plan = nil,
            current_task_index = 1,
            file_states = {},
            clear_ms_executed = function(self) end,
        }
        local result = handler(nil, ctx, "CODER")

        assert.equals("PIPELINE_NEXT_STAGE", result.signal)
        assert.is_table(ctx.execution_plan)
    end)
end)


describe("Pipeline max_turns → task boundary", function()

    package.loaded["status_server"] = {
        poll = function() end,
        update_status = function(_) end,
    }

    local entered_stages = {}
    local fatal_state = { called = false, data = nil }

    local mock_ui = {
        pipeline_ui = {
            start_hitl_session = function(_) end,
            get_user_input = function(_) return nil end,
            print_help = function() end,
        },
        printer = {
            banner = function(_, _) end,
            line = function(_) end,
            highlight = function(_, _) end,
            auto_loop_message = function(_, _) end,
        },
        colors = { blue = "b", cyan = "c" },
        print_stage_header = function(idx, total, name)
            table.insert(entered_stages, { idx = idx, name = name })
        end,
        print_success = function(_) end,
        print_warning = function(_) end,
        print_error = function(_) end,
        print_fatal_block = function(data)
            fatal_state.called = true
            fatal_state.data = data
        end,
    }
    package.loaded["ui"] = mock_ui
    package.loaded["utils.strings"] = {
        trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
    }

    local original_os_exit = os.exit

    local function make_ctx()
        return {
            history = {},
            knowledge_base = {},
            snapshot = function() return "{}" end,
            generate_handoff_memo = function(_, _) return "memo" end,
            set_handoff_memo = function(_, _) end,
            clear_history_for_stage = function(_, _) end,
            get_handoff_files = function(_) end,
            inject_handoff_files = function(_, _) end,
        }
    end

    before_each(function()
        for k in pairs(entered_stages) do entered_stages[k] = nil end
        fatal_state.called = false
        fatal_state.data = nil
        package.loaded["agent.pipeline"] = nil
        os.exit = function(code)
            error("__EXIT_CODE_" .. tostring(code) .. "__")
        end
    end)

    after_each(function()
        os.exit = original_os_exit
    end)

    it("exits with fatal error when MAX_TURNS is reached (sequential mode)", function()
        local config = {
            PIPELINE = {
                { stage = "ARCH", mode = "sequential", agents = {"ARCHITECT"} },
            },
            PIPELINE_SETTINGS = { MAX_TURNS = 3, ABORT_ON_FATAL = true },
            AGENTS = { ARCHITECT = {} },
            HANDOFF = { enabled = false },
        }
        local logger = { info = function() end, warn = function() end, error = function() end }
        local run_agent_turn_fn = function() return nil end

        local ctx = make_ctx()
        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_state_maxturns.json")

        assert.is_falsy(ok, "Should exit when max turns reached")
        assert.truthy(tostring(err):find("__EXIT_CODE_1__"),
            "Should exit with code 1, got: " .. tostring(err))
        assert.truthy(fatal_state.called, "Fatal block should be printed")
        assert.truthy(tostring(fatal_state.data.Error):find("Max turns"))
    end)

    it("completes normally when stages finish before MAX_TURNS", function()
        local config = {
            PIPELINE = {
                { stage = "ARCH", mode = "interactive", agents = {"ARCHITECT"} },
                { stage = "CODE", mode = "interactive", agents = {"CODER"} },
            },
            PIPELINE_SETTINGS = { MAX_TURNS = 50, ABORT_ON_FATAL = true },
            AGENTS = { ARCHITECT = {}, CODER = {} },
            HANDOFF = { enabled = false },
        }
        local logger = { info = function() end, warn = function() end, error = function() end }

        local input_queue = { "/go", "/go", nil }
        local input_idx = 0
        mock_ui.pipeline_ui.get_user_input = function(_)
            input_idx = input_idx + 1
            return input_queue[input_idx]
        end

        local run_agent_turn_fn = function() return nil end
        local ctx = make_ctx()

        local ok, err = pcall(require("agent.pipeline").execute_pipeline,
            ctx, config, logger, run_agent_turn_fn, "/tmp/test_state_ok.json")

        if not ok then
            assert.truthy(tostring(err):find("__EXIT_CODE_0__"),
                "Should exit cleanly with code 0, got: " .. tostring(err))
        end
        assert.is_truthy(#entered_stages >= 2,
            "Both stages should be entered, got " .. #entered_stages)
    end)
end)


describe("Batch mode - global context from task.txt", function()

    -- This tests the logic in agent/init.lua batch mode:
    -- task.txt is read once and prepended to each task's instruction.
    -- We simulate the batch loop logic directly.

    local mock_utils = {
        read_file_range = function(path)
            if path:find("task%.txt") then return "  Always follow our coding standards.  \n" end
            if path:find("instruction_file") then return "Specific task instruction here" end
            return nil
        end,
        trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
    }

    it("prepends task.txt content to each task instruction", function()
        -- Simulate the batch loop logic from init.lua
        local config = { PROJECT_ROOT = "/tmp/proj" }
        local logger = { info = function() end, error = function() end }

        -- Load global context (same logic as init.lua)
        local global_context = ""
        local task_txt_path = config.PROJECT_ROOT .. "/.e-va-conf/task.txt"
        local task_txt_content = mock_utils.read_file_range(task_txt_path)
        if task_txt_content and task_txt_content ~= "" then
            global_context = mock_utils.trim(task_txt_content)
        end

        assert.equals("Always follow our coding standards.", global_context,
            "task.txt should be trimmed")

        -- Simulate a task with its own instruction
        local task = { instruction = "Fix the parser bug" }
        local instr = task.instruction

        -- Prepend global context (same logic as init.lua)
        if global_context ~= "" then
            instr = "[GLOBAL CONTEXT]\n" .. global_context .. "\n[/GLOBAL CONTEXT]\n\n" .. instr
        end

        assert.truthy(instr:find("%[GLOBAL CONTEXT%]"))
        assert.truthy(instr:find("Always follow our coding standards%."))
        assert.truthy(instr:find("%[%/GLOBAL CONTEXT%]"))
        assert.truthy(instr:find("Fix the parser bug"))
        -- Global context comes BEFORE task instruction
        local gc_pos = instr:find("GLOBAL CONTEXT")
        local ti_pos = instr:find("Fix the parser bug")
        assert.is_truthy(gc_pos < ti_pos, "Global context should appear before task instruction")
    end)

    it("does not prepend when task.txt is empty or missing", function()
        local config = { PROJECT_ROOT = "/tmp/proj_empty" }

        -- Simulate missing task.txt
        local mock_utils_empty = {
            read_file_range = function(_) return nil end,
            trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        }

        local global_context = ""
        local task_txt_content = mock_utils_empty.read_file_range(config.PROJECT_ROOT .. "/.e-va-conf/task.txt")
        if task_txt_content and task_txt_content ~= "" then
            global_context = mock_utils_empty.trim(task_txt_content)
        end

        assert.equals("", global_context)

        local instr = "Just do the thing"
        if global_context ~= "" then
            instr = "[GLOBAL CONTEXT]\n" .. global_context .. "\n[/GLOBAL CONTEXT]\n\n" .. instr
        end

        assert.equals("Just do the thing", instr, "Instruction should be unchanged when no task.txt")
    end)

    it("trims whitespace from task.txt content", function()
        local raw = "   \n  Leading and trailing spaces  \n\n  "
        local trimmed = (raw):gsub("^%s*(.-)%s*$", "%1")
        assert.equals("Leading and trailing spaces", trimmed)
    end)
end)


describe("agent/dispatch.lua - determine_mode", function()

    local dispatch = require("agent.dispatch")

    it("returns 'bootstrap' when is_bootstrap is true", function()
        assert.equals("bootstrap", dispatch.determine_mode({
            is_bootstrap = true,
            instruction = "ignored",
            tasks_count = 5,
        }))
    end)

    it("returns 'single_task' when instruction is provided", function()
        assert.equals("single_task", dispatch.determine_mode({
            instruction = "Fix the bug",
            tasks_count = 3,
        }))
    end)

    it("returns 'single_task' when target_agent is provided", function()
        assert.equals("single_task", dispatch.determine_mode({
            target_agent = "CODER",
            tasks_count = 2,
        }))
    end)

    it("returns 'batch' when no instruction but TASKS exist", function()
        assert.equals("batch", dispatch.determine_mode({
            instruction = nil,
            target_agent = nil,
            tasks_count = 3,
        }))
    end)

    it("returns 'usage_error' when nothing is provided", function()
        assert.equals("usage_error", dispatch.determine_mode({
            instruction = nil,
            target_agent = nil,
            tasks_count = 0,
        }))
    end)

    it("batch takes priority over task.txt fallback (the original bug)", function()
        -- This is the exact scenario that was broken:
        -- task.txt exists AND TASKS are defined → must enter batch mode.
        -- The fix ensures instruction stays nil when TASKS exist.
        local config = { PROJECT_ROOT = "/tmp/proj", TASKS = { { instruction = "A" }, { instruction = "B" } } }

        -- Simulate init.lua line 120: skip fallback when TASKS exist
        local instruction = nil
        if not instruction and not (config.TASKS and #config.TASKS > 0) then
            instruction = "Content from task.txt"
        end

        local mode = dispatch.determine_mode({
            instruction = instruction,
            tasks_count = config.TASKS and #config.TASKS or 0,
        })

        assert.is_nil(instruction, "instruction must remain nil when TASKS exist")
        assert.equals("batch", mode, "Must enter batch mode even if task.txt exists")
    end)
end)


describe("agent/dispatch.lua - load_global_context", function()

    local dispatch = require("agent.dispatch")

    it("returns trimmed content from task.txt", function()
        local mock_utils = {
            read_file_range = function(path)
                if path:find("task%.txt") then return "  Hello world  \n" end
                return nil
            end,
            trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        }
        local result = dispatch.load_global_context({ PROJECT_ROOT = "/proj" }, mock_utils)
        assert.equals("Hello world", result)
    end)

    it("returns empty string when task.txt is missing", function()
        local mock_utils = {
            read_file_range = function(_) return nil end,
            trim = function(s) return s end,
        }
        local result = dispatch.load_global_context({ PROJECT_ROOT = "/proj" }, mock_utils)
        assert.equals("", result)
    end)

    it("returns empty string when task.txt is empty", function()
        local mock_utils = {
            read_file_range = function(_) return "" end,
            trim = function(s) return s end,
        }
        local result = dispatch.load_global_context({ PROJECT_ROOT = "/proj" }, mock_utils)
        assert.equals("", result)
    end)
end)


describe("agent/dispatch.lua - prepend_global_context", function()

    local dispatch = require("agent.dispatch")

    it("wraps instruction with GLOBAL CONTEXT block", function()
        local result = dispatch.prepend_global_context("Rules here", "Do the thing")
        assert.equals("[GLOBAL CONTEXT]\nRules here\n[/GLOBAL CONTEXT]\n\nDo the thing", result)
    end)

    it("returns instruction unchanged when global_context is empty", function()
        local result = dispatch.prepend_global_context("", "Just do it")
        assert.equals("Just do it", result)
    end)
end)


describe("agent/dispatch.lua - resolve_task_instruction", function()

    local dispatch = require("agent.dispatch")

    it("returns inline instruction directly", function()
        local mock_utils = { read_file_range = function(_) return nil end, trim = function(s) return s end }
        local mock_logger = { error = function() end }
        local instr, err = dispatch.resolve_task_instruction(
            { instruction = "Fix bug" }, { PROJECT_ROOT = "/p" }, mock_utils, mock_logger)
        assert.equals("Fix bug", instr)
        assert.is_nil(err)
    end)

    it("reads from instruction_file when specified", function()
        local mock_utils = {
            read_file_range = function(path)
                if path:find("my_task.txt") then return "  File-based instruction  " end
                return nil
            end,
            trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        }
        local mock_logger = { error = function() end }
        local task = { instruction_file = "my_task.txt" }
        local instr, err = dispatch.resolve_task_instruction(task, { PROJECT_ROOT = "/p" }, mock_utils, mock_logger)
        assert.equals("File-based instruction", instr)
        assert.is_nil(err)
        assert.equals("File-based instruction", task.instruction, "Should cache resolved instruction back to task")
    end)

    it("returns error when instruction_file is missing", function()
        local mock_utils = { read_file_range = function(_) return nil end, trim = function(s) return s end }
        local logged_errors = {}
        local mock_logger = { error = function(msg) table.insert(logged_errors, msg) end }
        local instr, err = dispatch.resolve_task_instruction(
            { instruction_file = "nonexistent.txt" }, { PROJECT_ROOT = "/p" }, mock_utils, mock_logger)
        assert.is_nil(instr)
        assert.equals("Missing instruction_file mapping", err)
        assert.equals(1, #logged_errors, "Should log an error")
    end)

    it("returns nil when no instruction or instruction_file provided", function()
        local mock_utils = { read_file_range = function(_) return nil end, trim = function(s) return s end }
        local mock_logger = { error = function() end }
        local instr, err = dispatch.resolve_task_instruction({}, { PROJECT_ROOT = "/p" }, mock_utils, mock_logger)
        assert.is_nil(instr)
        assert.is_nil(err)
    end)
end)


describe("agent/dispatch.lua - run_batch_tasks (integration)", function()

    local dispatch = require("agent.dispatch")

    -- Mocks for dependencies passed into run_batch_tasks
    local mock_utils = {
        read_file_range = function(path)
            if path:find("task%.txt") then return "Global rules." end
            if path:find("README.md") then return "# README" end
            return nil
        end,
        trim = function(s) return (tostring(s):gsub("^%s*(.-)%s*$", "%1")) end,
        explore_directory = function() return "" end,
        normalize_path = function(_, p) return p end,
    }

    local mock_logger = { info = function() end, warn = function() end, error = function() end }

    local function make_ui()
        local headers = {}
        local lines = {}
        return {
            headers = headers,
            lines = lines,
            progress = { batch_task_header = function(idx, total, name) table.insert(headers, { idx = idx, total = total, name = name }) end },
            printer = { line = function(msg) table.insert(lines, msg) end },
        }
    end

    local function make_ctx(tasks)
        return { config = { TASKS = tasks } }
    end

    before_each(function()
        package.loaded["agent.task"] = nil
    end)

    it("calls setup_and_run_task for each task with global context prepended", function()
        local tasks = {
            { file = "a.lua", instruction = "Fix A" },
            { file = "b.lua", instruction = "Fix B" },
            { file = "c.lua", instruction = "Fix C" },
        }
        local ctx = make_ctx(tasks)
        local config = { PROJECT_ROOT = "/proj", PIPELINE_SETTINGS = {} }

        local captured_calls = {}
        local mock_task_module = {
            setup_and_run_task = function(file, instr, max_turns, c, cfg, u, l, pm, tm, sf)
                table.insert(captured_calls, { file = file, instruction = instr, max_turns = max_turns })
            end,
        }
        local mock_pipeline = { execute_pipeline = function() end }
        local mock_turn = { run_agent_turn = function() end }
        local ui = make_ui()

        dispatch.run_batch_tasks(ctx, config, mock_utils, mock_logger, ui, mock_task_module, mock_pipeline, mock_turn, "/tmp/state.json")

        -- All 3 tasks executed
        assert.equals(3, #captured_calls, "setup_and_run_task should be called 3 times")

        -- Each call has global context prepended
        for i, call in ipairs(captured_calls) do
            assert.truthy(call.instruction:find("%[GLOBAL CONTEXT%]"),
                "Task " .. i .. " should have GLOBAL CONTEXT block")
            assert.truthy(call.instruction:find("Global rules%."),
                "Task " .. i .. " should contain task.txt content")
        end

        -- Each task has its own instruction after global context
        assert.truthy(captured_calls[1].instruction:find("Fix A"))
        assert.truthy(captured_calls[2].instruction:find("Fix B"))
        assert.truthy(captured_calls[3].instruction:find("Fix C"))

        -- batch_task_header called for each task
        assert.equals(3, #ui.headers)
        assert.equals(1, ui.headers[1].idx)
        assert.equals(3, ui.headers[1].total)
        assert.equals("a.lua", ui.headers[1].name)
    end)

    it("prints FINISHED TASK marker after each task", function()
        local tasks = { { instruction = "T1" }, { instruction = "T2" } }
        local ctx = make_ctx(tasks)
        local config = { PROJECT_ROOT = "/proj", PIPELINE_SETTINGS = {} }

        local mock_task_module = { setup_and_run_task = function() end }
        local ui = make_ui()

        dispatch.run_batch_tasks(ctx, config, mock_utils, mock_logger, ui, mock_task_module,
            { execute_pipeline = function() end }, { run_agent_turn = function() end }, "/tmp/state.json")

        -- Should have "=== FINISHED TASK [1/2] ===" and "=== FINISHED TASK [2/2] ==="
        local finished_count = 0
        for _, line in ipairs(ui.lines) do
            if line:find("FINISHED TASK") then finished_count = finished_count + 1 end
        end
        assert.equals(2, finished_count, "Should print FINISHED marker for each task")
    end)

    it("continues to next task when one fails (ABORT_ON_FATAL=false)", function()
        local tasks = { { instruction = "T1" }, { instruction = "T2" }, { instruction = "T3" } }
        local ctx = make_ctx(tasks)
        local config = { PROJECT_ROOT = "/proj", PIPELINE_SETTINGS = { ABORT_ON_FATAL = false } }

        local call_count = 0
        local mock_task_module = {
            setup_and_run_task = function(file, instr, max_turns, c, cfg, u, l, pm, tm, sf)
                call_count = call_count + 1
                if call_count == 2 then error("Simulated crash") end
            end,
        }
        local ui = make_ui()

        dispatch.run_batch_tasks(ctx, config, mock_utils, mock_logger, ui, mock_task_module,
            { execute_pipeline = function() end }, { run_agent_turn = function() end }, "/tmp/state.json")

        assert.equals(3, call_count, "All 3 tasks should be attempted even if one crashes")
    end)

    it("calls os.exit(1) on fatal error when ABORT_ON_FATAL=true", function()
        local tasks = { { instruction = "T1" }, { instruction = "T2" } }
        local ctx = make_ctx(tasks)
        local config = { PROJECT_ROOT = "/proj", PIPELINE_SETTINGS = { ABORT_ON_FATAL = true } }

        local original_exit = os.exit
        local exit_called_with = nil
        os.exit = function(code) exit_called_with = code; error("__EXIT__") end

        local mock_task_module = {
            setup_and_run_task = function() error("Crash!") end,
        }
        local ui = make_ui()

        local ok = pcall(dispatch.run_batch_tasks, ctx, config, mock_utils, mock_logger, ui,
            mock_task_module, { execute_pipeline = function() end }, { run_agent_turn = function() end }, "/tmp/state.json")

        os.exit = original_exit

        assert.equals(1, exit_called_with, "Should call os.exit(1) on fatal with ABORT_ON_FATAL=true")
    end)

    it("works without task.txt (no global context prepended)", function()
        local tasks = { { instruction = "Do stuff" } }
        local ctx = make_ctx(tasks)
        local config = { PROJECT_ROOT = "/proj_no_tasktxt", PIPELINE_SETTINGS = {} }

        local mock_utils_no_file = {
            read_file_range = function(_) return nil end,
            trim = function(s) return s end,
        }

        local captured_instr = nil
        local mock_task_module = {
            setup_and_run_task = function(file, instr) captured_instr = instr end,
        }
        local ui = make_ui()

        dispatch.run_batch_tasks(ctx, config, mock_utils_no_file, mock_logger, ui, mock_task_module,
            { execute_pipeline = function() end }, { run_agent_turn = function() end }, "/tmp/state.json")

        assert.equals("Do stuff", captured_instr, "Instruction should be unchanged without task.txt")
    end)
end)
