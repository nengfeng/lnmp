-- -*- coding: utf-8 -*-
-- core.fs: mkdir_p / chmod / write_atomic with lfs -> ffi -> shell fallbacks.
-- All fixtures live under a private directory; existing ancestors keep their
-- mode (historically the lfs-less fallback chmod'ed /tmp to 0755).

local lfs = require "lfs"
local fs = require "core.fs"

local function with_lfs_disabled(fn)
    local saved_loaded = package.loaded.lfs
    local saved_preload = package.preload.lfs
    package.loaded.lfs = nil
    package.preload.lfs = function() error("lfs disabled for test") end
    local ok, a, b = pcall(fn)
    package.loaded.lfs = saved_loaded
    package.preload.lfs = saved_preload
    if not ok then error(a) end
    return a, b
end

describe("core.fs", function()
    local base

    setup(function()
        lfs.mkdir("/tmp/opencode")
        base = "/tmp/opencode/fs_spec_" .. tostring(os.time()) .. "_"
            .. tostring(math.random(1000000))
        assert(lfs.mkdir(base))
        assert(fs.chmod(base, 448))  -- 0700 existing fixture root
    end)

    teardown(function()
        os.execute("rm -rf " .. base)
    end)

    it("mkdir_p creates nested directories with the requested mode", function()
        local dir = base .. "/a/b/c"
        assert.is_true(fs.mkdir_p(dir, 493))  -- 0755
        local attr = lfs.attributes(dir)
        assert.are.same("directory", attr.mode)
        assert.are.same("rwxr-xr-x", attr.permissions)
    end)

    it("mkdir_p leaves existing ancestors' permissions untouched", function()
        local existing = base .. "/existing"
        assert(lfs.mkdir(existing))
        assert(fs.chmod(existing, 448))  -- 0700

        assert.is_true(fs.mkdir_p(existing .. "/new/leaf", 493))

        assert.are.same("rwx------", lfs.attributes(base).permissions)
        assert.are.same("rwx------", lfs.attributes(existing).permissions)
        assert.are.same("rwxr-xr-x", lfs.attributes(existing .. "/new").permissions)
        assert.are.same("rwxr-xr-x", lfs.attributes(existing .. "/new/leaf").permissions)
    end)

    it("mkdir_p returns an error when a path component cannot be created", function()
        local blocker = base .. "/blocker"
        local f = assert(io.open(blocker, "w"))
        f:write("x")
        f:close()

        local ok, err = fs.mkdir_p(blocker .. "/child/grandchild", 493)
        assert.is_false(ok)
        assert.truthy(err)
        assert.are.same("file", lfs.attributes(blocker).mode)
    end)

    it("chmod reports failure for a missing path", function()
        local ok, err = fs.chmod(base .. "/does-not-exist", 416)
        assert.is_false(ok)
        assert.truthy(err)
    end)

    it("chmod sets 0640 even though nginx runs with umask 0", function()
        local file = base .. "/x/y/f.txt"
        assert.is_true(fs.mkdir_p(base .. "/x/y", 493))
        local f = assert(io.open(file, "w"))
        f:write("x")
        f:close()
        assert.is_true(fs.chmod(file, 416))  -- 0640
        assert.are.same("rw-r-----", lfs.attributes(file).permissions)
    end)

    it("mkdir_p works when lfs is unavailable without widening ancestors", function()
        local existing = base .. "/fb-existing"
        assert(lfs.mkdir(existing))
        assert(fs.chmod(existing, 448))  -- 0700

        local ok, err = with_lfs_disabled(function()
            return fs.mkdir_p(existing .. "/fallback/a/b", 493)
        end)

        assert.is_true(ok, tostring(err))
        local attr = lfs.attributes(existing .. "/fallback/a/b")
        assert.are.same("directory", attr.mode)
        assert.are.same("rwxr-xr-x", attr.permissions)
        assert.are.same("rwx------", lfs.attributes(existing).permissions)
        assert.are.same("rwx------", lfs.attributes(base).permissions)
    end)

    it("mkdir_p reports failure when lfs is unavailable and parent is a file", function()
        local blocker = base .. "/fb-blocker"
        local f = assert(io.open(blocker, "w"))
        f:write("x")
        f:close()

        local ok, err = with_lfs_disabled(function()
            return fs.mkdir_p(blocker .. "/child", 493)
        end)
        assert.is_false(ok)
        assert.truthy(err)
    end)

    it("chmod works when lfs is unavailable", function()
        local file = base .. "/fb.txt"
        local f = assert(io.open(file, "w"))
        f:write("x")
        f:close()

        local ok, err = with_lfs_disabled(function()
            return fs.chmod(file, 416)
        end)
        assert.is_true(ok, tostring(err))
        assert.are.same("rw-r-----", lfs.attributes(file).permissions)
    end)

    it("write_atomic applies the final mode before rename and uses a unique temp", function()
        local file = base .. "/state.json"
        -- A legacy fixed .tmp with 0666 must never be reused or overwritten.
        local legacy = file .. ".tmp"
        local lf = assert(io.open(legacy, "wb"))
        lf:write("stale")
        lf:close()
        assert(fs.chmod(legacy, 438))  -- 0666

        assert.is_true(fs.write_atomic(file, "fresh", 416))  -- 0640
        assert.are.same("rw-r-----", lfs.attributes(file).permissions)
        local rf = assert(io.open(file, "rb"))
        assert.are.same("fresh", rf:read("*a"))
        rf:close()

        local lrf = assert(io.open(legacy, "rb"))
        assert.are.same("stale", lrf:read("*a"))
        lrf:close()

        for name in lfs.dir(base) do
            assert.is_nil(name:match("state%.json%.tmp%."), "leftover temp file: " .. name)
        end
    end)

    it("write_atomic overwrites an existing target with the requested mode", function()
        local file = base .. "/existing.json"
        local f = assert(io.open(file, "wb"))
        f:write("old")
        f:close()
        assert(fs.chmod(file, 438))  -- 0666

        assert.is_true(fs.write_atomic(file, "new", 416))
        assert.are.same("rw-r-----", lfs.attributes(file).permissions)
        local rf = assert(io.open(file, "rb"))
        assert.are.same("new", rf:read("*a"))
        rf:close()
    end)
end)
