-- Busted: image injection appends a trailing message; historical messages stay byte-identical.
local images = require("context.images")
describe("MSV6 KV-safe image injection", function()
  it("historical messages are not rewritten; ack leaves prefix stable", function()
    local ctx = { images = { { base64_data = "aGVsbG8=", mime_type = "image/png", hash = "h1" } },
      images_loaded = true, last_sent_image_hashes = {}, config = { IMAGE_CONFIG = {} } }
    local msgs = {
      { role = "system", content = "SYS" },
      { role = "user", content = "TASK: demo" },
      { role = "assistant", content = "resp" },
    }
    local out, _, hashes = images.inject_images_into_messages(ctx, msgs)
    assert.equals("SYS", out[1].content)
    assert.equals("TASK: demo", out[2].content)
    assert.equals("resp", out[3].content)
    assert.equals(4, #out)
    assert.equals("user", out[4].role)
    assert.equals("table", type(out[4].content))
    -- ack, then rebuild: no new images -> messages untouched
    ctx.last_sent_image_hashes[hashes[1]] = true
    local msgs2 = {
      { role = "system", content = "SYS" },
      { role = "user", content = "TASK: demo" },
      { role = "assistant", content = "resp" },
    }
    local out2 = images.inject_images_into_messages(ctx, msgs2)
    assert.equals(3, #out2)
    assert.equals("string", type(out2[2].content))
  end)
end)