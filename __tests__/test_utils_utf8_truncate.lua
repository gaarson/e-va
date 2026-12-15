-- Busted: shared utf8 truncate never cuts a multibyte char.
local utils = require("utils")
describe("utf8_safe_truncate", function()
  local s = "aбвгд" -- a + 4 cyrillic (2 bytes each) = 9 bytes
  it("truncates to max_len without cutting multibyte chars", function()
    local t = utils.utf8_safe_truncate(s, 4)
    assert.is_true(#t <= 4, "length exceeded max_len")
    assert.equals("aб", t)
  end)
  it("excludes lead byte at boundary", function()
    local t2 = utils.utf8_safe_truncate(s, 2)
    assert.equals("a", t2)
  end)
  it("passes through short strings unchanged", function()
    assert.equals("abc", utils.utf8_safe_truncate("abc", 10))
  end)
  it("passes through nil", function()
    assert.is_nil(utils.utf8_safe_truncate(nil, 5))
  end)
  -- Structural UTF-8 validator. Rejects lone continuation bytes, truncated lead
  -- bytes, over-long forms (0xC0/0xC1) and out-of-range leads (0xF5+). Used to
  -- assert the real invariant: a cut never leaves a dangling byte sequence.
  local function is_valid_utf8(s)
    local i, n = 1, #s
    while i <= n do
      local b = s:byte(i)
      local need
      if b < 0x80 then need = 0
      elseif b >= 0xC2 and b <= 0xDF then need = 1
      elseif b >= 0xE0 and b <= 0xEF then need = 2
      elseif b >= 0xF0 and b <= 0xF4 then need = 3
      else return false end
      if i + need > n then return false end
      for k = 1, need do
        local c = s:byte(i + k)
        if not c or c < 0x80 or c >= 0xC0 then return false end
      end
      i = i + need + 1
    end
    return true
  end
  -- [UTF8-BOUNDARY] Boundary cases the audit found uncovered (AUDIT.md A3).
  -- Every expectation below was MEASURED against utils/strings.lua, not assumed.
  describe("EXACT BOUNDARY", function()
    local cyr = "абвгд" -- 10 bytes, 2 per char
    it("includes a multibyte char that fits exactly at max_len", function()
      assert.equals("аб", utils.utf8_safe_truncate(cyr, 4))
    end)
    it("drops a char that would cross max_len", function()
      assert.equals("аб", utils.utf8_safe_truncate(cyr, 5))
    end)
    it("never exceeds max_len at any offset", function()
      for n = 1, 10 do
        local t = utils.utf8_safe_truncate(cyr, n)
        assert.is_true(#t <= n, "length exceeded max_len at n=" .. n)
        assert.is_true(is_valid_utf8(t), "invalid UTF-8 tail at n=" .. n)
      end
    end)
  end)
  describe("4-BYTE EMOJI", function()
    local emoji = "a\240\159\152\128" -- 'a' + U+1F600 = 5 bytes
    it("keeps the whole emoji when it fits exactly", function()
      assert.equals(emoji, utils.utf8_safe_truncate(emoji, 5))
    end)
    it("drops the emoji rather than splitting it", function()
      for n = 1, 4 do
        assert.equals("a", utils.utf8_safe_truncate(emoji, n))
      end
    end)
    it("never ends on a lone continuation byte", function()
      for n = 0, 6 do
        local t = utils.utf8_safe_truncate(emoji, n)
        assert.is_true(#t <= math.max(n, 0), "length exceeded max_len at n=" .. n)
        assert.is_true(is_valid_utf8(t), "invalid UTF-8 tail at n=" .. n)
      end
    end)
  end)
  describe("ZWJ SEQUENCE", function()
    -- Family emoji: U+1F468 ZWJ U+1F469 ZWJ U+1F467 = 18 bytes.
    local zwj = "\240\159\145\168\226\128\141"
             .. "\240\159\145\169\226\128\141"
             .. "\240\159\145\167"
    it("is 18 bytes as expected", function()
      assert.equals(18, #zwj)
    end)
    it("cuts only at codepoint boundaries", function()
      for _, n in ipairs({ 0, 4, 7, 8, 10, 11, 13, 14, 17, 18, 19 }) do
        local t = utils.utf8_safe_truncate(zwj, n)
        assert.is_true(#t <= n, "length exceeded max_len at n=" .. n)
        assert.is_true(is_valid_utf8(t), "invalid UTF-8 tail at n=" .. n)
      end
    end)
    it("returns the sequence intact when it fits", function()
      assert.equals(zwj, utils.utf8_safe_truncate(zwj, 18))
    end)
  end)
  describe("DEGENERATE max_len", function()
    it("returns an empty string for max_len = 0", function()
      assert.equals("", utils.utf8_safe_truncate("abc", 0))
    end)
    it("returns an empty string for an empty input", function()
      assert.equals("", utils.utf8_safe_truncate("", 5))
    end)
    it("returns the input unchanged when max_len equals its length", function()
      assert.equals("abc", utils.utf8_safe_truncate("abc", 3))
    end)
    -- [UTF8-BOUNDARY:KNOWN-HAZARD] SNAPSHOT OF CURRENT BEHAVIOUR, NOT A SPEC.
    -- A NEGATIVE max_len returns the WHOLE string, exceeding the requested limit.
    -- Mechanism: string.byte(s, -1) reads the LAST byte (Lua negative indexing),
    -- so the lead-byte check misses, and s:sub(1, -1) then returns everything.
    -- At -10 the result is "" instead, so the behaviour is also inconsistent.
    -- Unreachable today (all seven call sites pass constants, and
    -- preserve_diff_truncate clamps head_budget to >= 0), but it is a live trap
    -- for any future computed budget. Desired behaviour: clamp to 0 and return "".
    -- This test is the regression anchor for whoever fixes it -- update it then.
    it("KNOWN HAZARD: negative max_len leaks the full string", function()
      assert.equals("abc", utils.utf8_safe_truncate("abc", -1))
    end)
  end)
  describe("INVALID UTF-8 INPUT", function()
    -- Garbage in, garbage out: the function is not required to validate its
    -- input, only to survive it without raising.
    it("does not error on stray high bytes", function()
      local ok, t = pcall(utils.utf8_safe_truncate, "\255\254", 1)
      assert.is_true(ok, "must not raise on invalid input")
      assert.is_string(t)
    end)
    it("does not error on a run of continuation bytes", function()
      local ok, t = pcall(utils.utf8_safe_truncate, "\128\129\130", 1)
      assert.is_true(ok, "must not raise on invalid input")
      assert.is_string(t)
    end)
    it("does not error on a lead byte truncated at end of string", function()
      local ok, t = pcall(utils.utf8_safe_truncate, "a\228", 1)
      assert.is_true(ok, "must not raise on invalid input")
      assert.equals("a", t)
    end)
  end)
end)