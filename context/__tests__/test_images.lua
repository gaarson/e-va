-- ============================================================
-- Tests for image pipeline: trim, inject, load, compress
-- Requires: ffmpeg (for image generation in setup)
-- Run via: docker/Dockerfile.test or ./run_tests.sh
-- ============================================================
local images = require("context.images")
local utils_images = require("utils/images")
-- Helper: create mock ctx for context/images.lua functions
local function make_ctx(overrides)
    overrides = overrides or {}
    return {
        config = {
            IMAGE_CONFIG = overrides.IMAGE_CONFIG or {
                max_images_per_turn = 10,
                max_images_base64_bytes = 4 * 1024 * 1024,
                max_image_age_hours = 168,
                max_image_dimension = 1024,
                compression_quality = 85,
            }
        },
        images = overrides.images or {},
        images_loaded = overrides.images_loaded or false,
        last_sent_image_hashes = overrides.last_sent_image_hashes or {},
    }
end
-- Helper: create mock image entry
local function make_img(overrides)
    overrides = overrides or {}
    return {
        path = overrides.path or "/tmp/test.png",
        mime_type = overrides.mime_type or "image/png",
        base64_data = overrides.base64_data or string.rep("A", 1024),
        hash = overrides.hash or ("hash_" .. tostring(math.random(100000))),
        width = overrides.width or 100,
        height = overrides.height or 100,
    }
end
-- Helper: create a small valid PNG file using ffmpeg
local function create_small_png(path)
    os.execute(string.format(
        'ffmpeg -y -f lavfi -i color=c=white:s=1x1:d=1 -frames:v 1 %s 2>/dev/null', path))
end
-- ============================================================
-- TEST GROUP 1: trim_images() — 3 phases
-- ============================================================
describe("trim_images", function()
    it("Phase 2: trims to max_images_per_turn when count exceeded", function()
        local imgs = {}
        for i = 1, 15 do
            table.insert(imgs, make_img({ hash = "h" .. i }))
        end
        local ctx = make_ctx({ images = imgs })
        images.trim_images(ctx)
        assert.equals(10, #ctx.images, "Should trim to max_images_per_turn=10")
    end)
    it("Phase 2: keeps newest images (head of array, newest-first order)", function()
        local imgs = {}
        for i = 15, 1, -1 do
            table.insert(imgs, make_img({ hash = "h" .. i }))
        end
        -- imgs[1] = h15 (newest), imgs[15] = h1 (oldest)
        local ctx = make_ctx({ images = imgs })
        images.trim_images(ctx)
        assert.equals("h15", ctx.images[1].hash, "Newest image (head) should be kept")
        assert.equals("h6", ctx.images[#ctx.images].hash, "Oldest survivor should be h6 (tail)")
    end)
    it("Phase 3: trims by byte budget", function()
        local imgs = {}
        for i = 1, 10 do
            table.insert(imgs, make_img({
                hash = "h" .. i,
                base64_data = string.rep("B", 4096), -- 4KB each
            }))
        end
        local ctx = make_ctx({
            images = imgs,
            IMAGE_CONFIG = {
                max_images_per_turn = 10,
                max_images_base64_bytes = 20 * 1024,
                max_image_age_hours = 168,
                max_image_dimension = 1024,
                compression_quality = 85,
            }
        })
        images.trim_images(ctx)
        local total_bytes = 0
        for _, img in ipairs(ctx.images) do
            total_bytes = total_bytes + #img.base64_data
        end
        assert.is_true(total_bytes <= 20 * 1024,
            string.format("Total bytes %d should be <= 20480", total_bytes))
    end)
    it("Phase 1: removes already-sent images when count > 2x cap", function()
        local imgs = {}
        for i = 1, 25 do
            table.insert(imgs, make_img({ hash = "h" .. i }))
        end
        local sent_hashes = {}
        for i = 1, 15 do
            sent_hashes["h" .. i] = true
        end
        local ctx = make_ctx({
            images = imgs,
            last_sent_image_hashes = sent_hashes,
        })
        images.trim_images(ctx)
        assert.equals(10, #ctx.images, "Sent images should be removed in Phase 1")
    end)
    it("does nothing when count is within limits", function()
        local imgs = { make_img({ hash = "a" }), make_img({ hash = "b" }) }
        local ctx = make_ctx({ images = imgs })
        images.trim_images(ctx)
        assert.equals(2, #ctx.images, "No trimming needed")
    end)
end)
-- ============================================================
-- TEST GROUP 2: inject_images_into_messages()
-- ============================================================
describe("inject_images_into_messages", function()
    it("injects new images into last user message as multipart", function()
        local img = make_img({ hash = "new1", base64_data = "dGVzdA==" })
        local ctx = make_ctx({
            images = { img },
            images_loaded = true,
            last_sent_image_hashes = {},
        })
        local messages = {
            { role = "system", content = "You are helpful." },
            { role = "user", content = "Look at this" },
        }
        local result, tokens = images.inject_images_into_messages(ctx, messages)
        local last_user = result[#result]
        assert.is_true(type(last_user.content) == "table", "Content should be multipart array")
        local has_text, has_image = false, false
        for _, part in ipairs(last_user.content) do
            if part.type == "text" then has_text = true end
            if part.type == "image_url" then has_image = true end
        end
        assert.is_true(has_text, "Should contain text part")
        assert.is_true(has_image, "Should contain image_url part")
    end)
    it("does NOT re-inject images whose hash is in last_sent_image_hashes", function()
        local img = make_img({ hash = "sent1" })
        local ctx = make_ctx({
            images = { img },
            images_loaded = true,
            last_sent_image_hashes = { ["sent1"] = true },
        })
        local messages = { { role = "user", content = "Hello" } }
        local result, tokens = images.inject_images_into_messages(ctx, messages)
        assert.is_true(type(result[#result].content) == "string",
            "Content should stay string when no new images")
    end)
    it("returns pending hashes; caller marks after response", function()
        local img = make_img({ hash = "track_me" })
        local ctx = make_ctx({
            images = { img },
            images_loaded = true,
            last_sent_image_hashes = {},
        })
        local messages = { { role = "user", content = "Hi" } }
        local msgs, _, hashes = images.inject_images_into_messages(ctx, messages)
        assert.is_nil(ctx.last_sent_image_hashes["track_me"], "inject must NOT mark as sent")
        assert.equals("track_me", hashes[1], "inject must return pending hashes")
        ctx.last_sent_image_hashes[hashes[1]] = true  -- caller ack
        assert.is_true(ctx.last_sent_image_hashes["track_me"])
    end)
    it("returns 0 tokens when no images to inject", function()
        local ctx = make_ctx({
            images = {},
            images_loaded = false,
            last_sent_image_hashes = {},
        })
        local messages = { { role = "user", content = "Hi" } }
        local result, tokens = images.inject_images_into_messages(ctx, messages)
        assert.equals(0, tokens, "No images -> 0 tokens")
    end)
    it("estimates tokens using tile-based model for known dimensions (high-res)", function()
        -- 1024x1024: short side >= 768, long <= 2048 -> high-res
        -- tiles = ceil(1024/512) * ceil(1024/512) = 2*2 = 4
        -- tokens = 85 + 170*4 = 765
        local img = make_img({ hash = "tile_test", width = 1024, height = 1024 })
        local ctx = make_ctx({
            images = { img },
            images_loaded = true,
            last_sent_image_hashes = {},
        })
        local messages = { { role = "user", content = "Hi" } }
        local _, tokens = images.inject_images_into_messages(ctx, messages)
        assert.equals(765, tokens, "1024x1024 should be 85+170*4=765 tokens")
    end)
    it("estimates low-res flat 85 tokens for small images", function()
        -- 200x200: short side < 768, long <= 2048 -> low-res = 85 tokens
        local img = make_img({ hash = "lowres", width = 200, height = 200 })
        local ctx = make_ctx({
            images = { img },
            images_loaded = true,
            last_sent_image_hashes = {},
        })
        local messages = { { role = "user", content = "Hi" } }
        local _, tokens = images.inject_images_into_messages(ctx, messages)
        assert.equals(85, tokens, "200x200 should be 85 tokens (low-res)")
    end)
    it("caps tiles at 4x4=16 for very large images", function()
        -- 4096x4096: tiles would be 8*8=64, capped at 16
        -- tokens = 85 + 170*16 = 2805
        local img = make_img({ hash = "cap_test", width = 4096, height = 4096 })
        local ctx = make_ctx({
            images = { img },
            images_loaded = true,
            last_sent_image_hashes = {},
        })
        local messages = { { role = "user", content = "Hi" } }
        local _, tokens = images.inject_images_into_messages(ctx, messages)
        assert.equals(2805, tokens, "4096x4096 should cap at 16 tiles: 85+170*16=2805")
    end)
end)
-- ============================================================
-- TEST GROUP 3: load_images_from_dir() — with real small files
-- ============================================================
describe("load_images_from_dir", function()
    local test_dir = "/tmp/e-va_img_test"
    setup(function()
        os.execute("rm -rf " .. test_dir)
        os.execute("mkdir -p " .. test_dir)
        create_small_png(test_dir .. "/tiny.png")
    end)
    teardown(function()
        os.execute("rm -rf " .. test_dir)
    end)
    it("loads PNG files from directory", function()
        local result = utils_images.load_images_from_dir(test_dir, 1024, 85)
        assert.equals(1, #result, "Should find 1 image")
        assert.equals("tiny.png", result[1].path:match("([^/]+)$"))
        assert.equals("image/png", result[1].mime_type)
        assert.is_true(#result[1].base64_data > 0, "Should have base64 data")
        assert.is_true(#result[1].hash > 0, "Should have hash")
    end)
    it("returns empty table for non-existent directory", function()
        local result = utils_images.load_images_from_dir("/tmp/nonexistent_dir_xyz", 1024, 85)
        assert.equals(0, #result, "Non-existent dir -> empty")
    end)
    it("ignores non-image files", function()
        local f = io.open(test_dir .. "/notes.txt", "w")
        if f then f:write("hello"); f:close() end
        local result = utils_images.load_images_from_dir(test_dir, 1024, 85)
        assert.equals(1, #result, "Should only find the PNG, not .txt")
    end)
    it("respects max_dim and quality parameters (small file skip path)", function()
        local result = utils_images.load_images_from_dir(test_dir, 512, 60)
        assert.equals(1, #result, "Should still load with different params")
    end)
end)
-- ============================================================
-- TEST GROUP 4: compress_image() — with ffmpeg available
-- ============================================================
describe("compress_image", function()
    local test_dir = "/tmp/e-va_compress_test"
    local big_img_path = test_dir .. "/big.png"
    setup(function()
        os.execute("rm -rf " .. test_dir)
        os.execute("mkdir -p " .. test_dir)
        -- Generate a 2048x2048 red image using ffmpeg (> 200KB as PNG)
        os.execute(string.format(
            'ffmpeg -y -f lavfi -i nullsrc=s=2048x2048:d=1 -vf "geq=r=random(1)*255:g=random(1)*255:b=random(1)*255" -frames:v 1 %s 2>/dev/null',
            big_img_path))
    end)
    teardown(function()
        os.execute("rm -rf " .. test_dir)
    end)
    it("compresses large image to within max_dim", function()
        local ok, msg = utils_images.compress_image(big_img_path, 512, 85)
        assert.is_true(ok, string.format("Compression should succeed: %s", tostring(msg)))
        local w, h = utils_images.get_image_dimensions(big_img_path)
        if w and h then
            assert.is_true(w <= 512, string.format("Width %d should be <= 512", w))
            assert.is_true(h <= 512, string.format("Height %d should be <= 512", h))
        end
    end)
    it("skips small files (< 200KB)", function()
        local small_path = test_dir .. "/small.png"
        create_small_png(small_path)
        local ok, msg = utils_images.compress_image(small_path, 512, 85)
        assert.is_true(ok, "Small file should return success (skipped)")
    end)
    it("returns false for non-existent file", function()
        local ok, msg = utils_images.compress_image("/tmp/nonexistent_img_xyz.png", 512, 85)
        assert.is_false(ok, "Non-existent file should fail")
    end)
end)
-- ============================================================
-- TEST GROUP 5: Config parameter binding (our new change)
-- ============================================================
describe("config parameter binding", function()
    it("load_images_from_dir compresses with specified max_dim", function()
        local test_dir = "/tmp/e-va_config_test"
        os.execute("rm -rf " .. test_dir)
        os.execute("mkdir -p " .. test_dir)
        -- Generate 1024x1024 image (will be > 200KB as PNG)
        local img_path = test_dir .. "/test.png"
        os.execute(string.format(
            'ffmpeg -y -f lavfi -i nullsrc=s=1024x1024:d=1 -vf "geq=r=random(1)*255:g=random(1)*255:b=random(1)*255" -frames:v 1 %s 2>/dev/null',
            img_path))
        -- Call with max_dim=256 (should compress down)
        local result = utils_images.load_images_from_dir(test_dir, 256, 85)
        assert.equals(1, #result, "Should load 1 image")
        local w, h = utils_images.get_image_dimensions(img_path)
        if w and h then
            assert.is_true(w <= 256, string.format("Width %d should be <= 256 after compression", w))
        end
        os.execute("rm -rf " .. test_dir)
    end)
end)
-- ============================================================
-- TEST GROUP 6: BUG REGRESSION — trim order & hash consistency
-- ============================================================
describe("BUG: trim removes OLDEST (tail) not NEWEST (head)", function()
    it("when array is newest-first (as produced by load_images), trim keeps head", function()
        -- Simulate post-load_images state: index 1 = newest, last = oldest
        local imgs = {}
        for i = 15, 1, -1 do
            table.insert(imgs, make_img({ hash = "img_" .. i }))
        end
        -- imgs[1].hash == "img_15" (newest), imgs[15].hash == "img_1" (oldest)
        local ctx = make_ctx({ images = imgs })
        images.trim_images(ctx, 10)
        -- After trim to 10: should keep newest (img_15..img_6), drop oldest (img_5..img_1)
        assert.equals("img_15", ctx.images[1].hash,
            "Newest image (head) must survive trim")
        assert.equals("img_6", ctx.images[#ctx.images].hash,
            "Oldest surviving image should be img_6 (tail)")
    end)
end)
describe("BUG: add_image hash matches _compute_image_hash (cross-dedup)", function()
    it("same base64 data produces identical hash via both code paths (>512 bytes)", function()
        -- Synthetic data: 1000 bytes with varying values so sampling patterns diverge
        local b64 = {}
        for i = 1, 1000 do
            b64[i] = string.char((i * 7) % 255 + 1)
        end
        local data = table.concat(b64)
        assert.equals(1000, #data, "Test data must be 1000 bytes")
        -- Path A: hash from _compute_image_hash (loader algorithm)
        local hash_from_loader = utils_images._compute_image_hash(data)
        -- Path B: hash from add_image (inline algorithm)
        local ctx = make_ctx({ images = {} })
        images.add_image(ctx, data, "image/png")
        local hash_from_add = ctx.images[1] and ctx.images[1].hash or nil
        assert.is_not_nil(hash_from_add, "add_image should produce a hash")
        assert.equals(hash_from_loader, hash_from_add,
            string.format("Hash mismatch: loader=%s, add_image=%s — cross-dedup broken",
                tostring(hash_from_loader), tostring(hash_from_add)))
    end)
end)