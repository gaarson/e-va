-- Busted: command body must survive parse_command byte-for-byte (blank lines, backslashes).
local ce = require("command_executor")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {}, CREATE_BACKUPS = false })
describe("MSV6 command body integrity", function()
  it("preserves blank lines inside create_file payload", function()
    local parser = ce.new({}, "A")
    local text = "||| COMMAND |||\ncreate_file:a.txt\nline1\n\nline3\n||| END_COMMAND |||"
    local cmd = parser:parse_command(text)
    assert.equals("create_file:a.txt\nline1\n\nline3", cmd)
  end)
  it("preserves multiple consecutive blank lines", function()
    local parser = ce.new({}, "A")
    local text = "||| COMMAND |||\ncreate_file:a.txt\na\n\n\nb\n||| END_COMMAND |||"
    local cmd = parser:parse_command(text)
    assert.equals("create_file:a.txt\na\n\n\nb", cmd)
  end)
  it("preserves trailing backslash (shell continuation)", function()
    local parser = ce.new({}, "A")
    local text = "||| COMMAND |||\nshell:echo hi \\\n||| END_COMMAND |||"
    local cmd = parser:parse_command(text)
    assert.equals("shell:echo hi \\", cmd)
  end)
  it("markers with trailing backslash still parse", function()
    local parser = ce.new({}, "A")
    local text = "||| COMMAND |||\\\nshell:ls\n||| END_COMMAND |||\\"
    local cmd = parser:parse_command(text)
    assert.equals("shell:ls", cmd)
  end)
  it("create_file writes blank lines to disk (end-to-end)", function()
    local dir = os.tmpname(); os.remove(dir); os.execute("mkdir -p '" .. dir .. "'")
    local ctx = { config = { PROJECT_ROOT = dir, CREATE_BACKUPS = false, AGENTS = { A = { allowed_tools = { "create_file" } } } },
      knowledge_base = {}, file_states = {} }
    function ctx:add_file(p, c) self.knowledge_base[p] = c end
    local content = "line1\n\nline3\n"
    local cmd = "create_file:t.txt\n" .. content
    local res = registry.execute(cmd, ctx, "A")
    assert.is_truthy(res.output:find("SUCCESS", 1, true))
    local f = assert(io.open(dir .. "/t.txt", "rb")); local disk = f:read("*a"); f:close()
    assert.is_truthy(disk:find("line1\n\nline3", 1, true), "blank line must survive to disk")
    os.execute("rm -rf '" .. dir .. "'")
  end)
end)