-- Busted: the two copies of the marker patterns must never drift.
local ce = require("command_executor")
local syntax = require("command_syntax")

describe("marker pattern contract", function()
  it("command_executor owns non-nil patterns", function()
    assert.is_string(ce.START_MARKER_PAT)
    assert.is_string(ce.END_MARKER_PAT)
  end)

  it("command_syntax patterns are identical", function()
    assert.equals(ce.START_MARKER_PAT, syntax.START_MARKER_PAT)
    assert.equals(ce.END_MARKER_PAT, syntax.END_MARKER_PAT)
  end)

  it("both match the same marker lines", function()
    for _, line in ipairs({ "||| COMMAND |||", "|||| COMMAND ||||", "|| COMMAND ||\\" }) do
      assert.is_truthy(line:match(ce.START_MARKER_PAT), "ce: " .. line)
      assert.is_truthy(line:match(syntax.START_MARKER_PAT), "syntax: " .. line)
    end
    for _, line in ipairs({ "||| END_COMMAND |||", "|||| END_COMMAND ||||\\" }) do
      assert.is_truthy(line:match(ce.END_MARKER_PAT), "ce: " .. line)
      assert.is_truthy(line:match(syntax.END_MARKER_PAT), "syntax: " .. line)
    end
  end)
end)
