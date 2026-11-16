-- Busted: idempotent add_image, byte budgets, single-ownership queueing, observe cap.
local images = require("context.images")
local cmd_flow = require("context.command_flow")
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {} })
describe("MSV6 image pipeline", function()
  it("add_image is idempotent for identical data", function()
    local ctx = { images = {}, config = { IMAGE_CONFIG = { max_images_per_turn = 10, max_images_base64_bytes = 1e9 } } }
    assert.is_true(images.add_image(ctx, "aGVsbG8=", "image/png"))
    assert.is_true(images.add_image(ctx, "aGVsbG8=", "image/png"))
    assert.equals(1, #ctx.images)
  end)
  it("add_image rejects over byte budget", function()
    local ctx = { images = {}, config = { IMAGE_CONFIG = { max_images_per_turn = 10, max_images_base64_bytes = 100 } } }
    assert.is_true(images.add_image(ctx, string.rep("A", 60)))
    assert.is_false(images.add_image(ctx, string.rep("B", 60)))
    assert.equals(1, #ctx.images)
  end)
  it("inject enforces byte budget", function()
    local ctx = { images = {
      { base64_data = string.rep("A", 60), mime_type = "image/png", hash = "h1" },
      { base64_data = string.rep("B", 60), mime_type = "image/png", hash = "h2" },
    }, images_loaded = true, last_sent_image_hashes = {},
      config = { IMAGE_CONFIG = { max_images_base64_bytes = 100 } } }
    local msgs = { { role = "user", content = "hi" } }
    local out = images.inject_images_into_messages(ctx, msgs)
    local count = 0
    for _, m in ipairs(out) do
      if type(m.content) == "table" then
        for _, p in ipairs(m.content) do
          if p.type == "image_url" then count = count + 1 end
        end
      end
    end
    assert.equals(1, count)
  end)
  it("direct lane queues tool images exactly once", function()
    registry.register("img_tool", "d", "u", function()
      return { output = "ok", images = { { base64_data = "aGVsbG8=", mime_type = "image/png" } } }
    end)
    local ctx = { history = { A = {} }, images = {}, executed_commands = {},
      flow_config = { command_flow = { auto_squash_on_mutation = false, max_retries = 3 } },
      config = { PROJECT_ROOT = ".", IMAGE_CONFIG = { max_images_per_turn = 10, max_images_base64_bytes = 1e9 },
        AGENTS = { A = { allowed_tools = { "img_tool" } } } },
      current_turn = 1, circuit_breaker_state = {}, consecutive_recoveries = 0 }
    function ctx:add_message(a, r, c, k) table.insert(self.history[a], { role = r, content = c, kind = k }) end
    function ctx:add_image(b, m) return images.add_image(self, b, m) end
    local executor = { parse_command = function() return "img_tool:x" end, validate_command = function() return true end }
    cmd_flow.process_turn_response(ctx, "A", "||| COMMAND |||\nimg_tool:x\n||| END_COMMAND |||", executor)
    assert.equals(1, #ctx.images)
  end)
end)