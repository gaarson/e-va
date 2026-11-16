-- Standalone: shared utf8 truncate never cuts a multibyte char.
local utils = require("utils")
local s = "aбвгд" -- a + 4 cyrillic (2 bytes each) = 9 bytes
local t = utils.utf8_safe_truncate(s, 4)
assert(#t <= 4, "FAIL: length exceeded max_len")
assert(t == "aб", "FAIL: expected 'aб', got '" .. t .. "'")
local t2 = utils.utf8_safe_truncate(s, 2)
assert(t2 == "a", "FAIL: lead byte at boundary must be excluded, got '" .. t2 .. "'")
assert(utils.utf8_safe_truncate("abc", 10) == "abc", "FAIL: short string passthrough")
assert(utils.utf8_safe_truncate(nil, 5) == nil, "FAIL: nil passthrough")
print("PASSED: test_utils_utf8_truncate")