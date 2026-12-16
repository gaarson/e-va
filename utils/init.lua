local M = {}
-- Load all sub-modules
local ui = require("ui")
local strings = require("utils.strings")
local config = require("utils.config")
local file_io = require("utils.file_io")
local directory = require("utils.directory")
local encoding = require("utils.encoding")
local images = require("utils.images")
local diff = require("utils.diff")
-- Re-export stream functions (delegated to ui/stream.lua)
M.stream_token_printer = ui.stream.stream_token_printer
M.flush_stream_buffer = ui.stream.flush_stream_buffer
-- Re-export string functions
M.trim = strings.trim
M.utf8_safe_truncate = strings.utf8_safe_truncate -- [MSV4:utf8-truncate]
-- [DIFF-AWARE-TRUNCATE] Unified diffs must survive truncation byte-intact: a hunk cut mid-line
-- makes "the diff is large" indistinguishable from "the patch only partly applied". Call sites
-- that may carry a diff section use these instead of a bare head slice.
M.split_off_diff = strings.split_off_diff
M.preserve_diff_truncate = strings.preserve_diff_truncate
M.normalize_path = strings.normalize_path
-- Re-export config functions
M.deep_merge = config.deep_merge
M.load_config = config.load_config
M.apply_agent_defaults = config.apply_agent_defaults
-- Re-export file_io functions
M.file_exists = file_io.file_exists
M.copy_file = file_io.copy_file
M.read_file_range = file_io.read_file_range
M.write_file = file_io.write_file
M.count_lines_fast = file_io.count_lines_fast
M.read_file_numbered = file_io.read_file_numbered
M.read_lines_raw = file_io.read_lines_raw
M.read_file_lines = file_io.read_file_lines
M.restore_backup = file_io.restore_backup
M.cleanup_backups = file_io.cleanup_backups
M.replace_lines = file_io.replace_lines
-- Re-export directory functions
M.list_files_recursive = directory.list_files_recursive
M.shell_quote = strings.shell_quote
M.explore_directory = directory.explore_directory
-- Re-export encoding functions
M.base64_encode = encoding.base64_encode
M.escape_json_string = encoding.escape_json_string
M.sanitize_for_json = encoding.sanitize_for_json
M.sanitize_utf8_only = encoding.sanitize_utf8_only
-- Re-export images functions and state
M.estimate_image_tokens = images.estimate_image_tokens
M.get_image_dimensions = images.get_image_dimensions
M.compress_image = images.compress_image
M.load_images_from_dir = images.load_images_from_dir
M._compute_image_hash = images._compute_image_hash
M._compress_stats = images._compress_stats
-- Re-export diff functions
M.compute_diff = diff.compute_diff
return M