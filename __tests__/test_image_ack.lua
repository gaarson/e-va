-- Busted: image send-ack after real response; honest queue counter.
local images = require("context.images")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
describe("MSV5 image ack", function()
    it("add_image returns false when cap reached", function()
        local ctx = {
            images = {},
            images_loaded = false,
            last_sent_image_hashes = {},
            config = { IMAGE_CONFIG = { max_images_per_turn = 1 } },
        }
        -- First image: should succeed
        local ok1 = images.add_image(ctx, "aGVsbG8=", "image/png")
        assert.is_true(ok1, "first image should be accepted")
        -- Second image: cap reached (max=1)
        local ok2 = images.add_image(ctx, "d29ybGQ=", "image/png")
        assert.is_false(ok2, "second image must be rejected at cap")
    end)
    it("inject returns pending hashes; does NOT mark as sent", function()
        local ctx = {
            images = { { base64_data = "aGVsbG8=", mime_type = "image/png", hash = "abc123" } },
            images_loaded = true,
            last_sent_image_hashes = {},
            config = { IMAGE_CONFIG = {} },
        }
        local messages = { { role = "user", content = "Hi" } }
        local msgs, tokens, hashes = images.inject_images_into_messages(ctx, messages)
        assert.is_nil(ctx.last_sent_image_hashes["abc123"], "must NOT mark as sent during injection")
        assert.equals(1, #hashes, "should return 1 pending hash")
        assert.equals("abc123", hashes[1])
    end)
    it("crystallize reports honest queued count (0 when nothing queued)", function()
        local executor_mod = require("multi_stage_executor.executor")
        local ctx = {
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = {"shell"} } }, LIMITS = {} },
            knowledge_base = {},
            thoughts = {},
        }
        local ex = executor_mod.new(ctx, "A", {})
        ex._visual_images = 2
        ex._visual_queued = 0 -- nothing actually queued (cap reached)
        ex.execution_results = { { output = "done" } }
        ex.observations = {}
        local result = ex:get_crystallized()
        assert.is_truthy(result:find("worker-only; not queued", 1, true),
            "crystallize must say 'not queued' when _visual_queued=0")
    end)
    it("crystallize reports honest queued count (N when N queued)", function()
        local executor_mod = require("multi_stage_executor.executor")
        local ctx = {
            config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = {"shell"} } }, LIMITS = {} },
            knowledge_base = {},
            thoughts = {},
        }
        local ex = executor_mod.new(ctx, "A", {})
        ex._visual_images = 3
        ex._visual_queued = 2 -- only 2 actually queued
        ex.execution_results = { { output = "done" } }
        ex.observations = {}
        local result = ex:get_crystallized()
        assert.is_truthy(result:find("2 queued for the main lane", 1, true),
            "crystallize must report actual queued count")
    end)
end)