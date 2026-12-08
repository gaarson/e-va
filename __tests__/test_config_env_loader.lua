local config = require('config')

-- Regression coverage for the "Is a directory" startup crash: on Linux/glibc fopen(dir, "r")
-- succeeds and EISDIR only surfaces while READING, so a directory-valued ENV_PATH used to raise
-- inside f:lines() and abort the agent at require time. config._load_env_file must never raise.
describe("config._load_env_file", function()
    local tmp_dir = "/tmp/eva_test_env_loader"
    local dir_path = tmp_dir .. "/a_directory"
    local env_file = tmp_dir .. "/.env"

    local function clear_cache_keys()
        config._env_cache.EVA_TEST_KEY = nil
        config._env_cache.QUOTED = nil
    end

    before_each(function()
        os.execute('mkdir -p "' .. dir_path .. '"')
        clear_cache_keys()
    end)

    after_each(function()
        clear_cache_keys()
        os.execute('rm -rf "' .. tmp_dir .. '"')
    end)

    it("does not raise when given a directory path", function()
        assert.has_no.errors(function()
            local ok = config._load_env_file(dir_path)
            assert.is_nil(ok)
        end)
    end)

    it("does not raise for nil or an empty path", function()
        assert.has_no.errors(function()
            assert.is_nil(config._load_env_file(nil))
            assert.is_nil(config._load_env_file(''))
        end)
    end)

    it("does not raise for a non-existent path", function()
        assert.has_no.errors(function()
            assert.is_nil(config._load_env_file('/definitely/not/here/.env'))
        end)
    end)

    it("parses KEY=VALUE pairs, skipping comments and blank lines", function()
        local f = assert(io.open(env_file, "w"))
        f:write("# a comment\n")
        f:write("\n")
        f:write("EVA_TEST_KEY=hello\n")
        f:write('QUOTED="world"\n')
        f:close()

        assert.has_no.errors(function()
            assert.is_true(config._load_env_file(env_file))
        end)
        assert.equals('hello', config._env_cache.EVA_TEST_KEY)
        assert.equals('world', config._env_cache.QUOTED)
    end)

    it("leaves the cache untouched when the path is a directory", function()
        config._load_env_file(dir_path)
        assert.is_nil(config._env_cache.EVA_TEST_KEY)
        assert.is_nil(config._env_cache.QUOTED)
    end)
end)