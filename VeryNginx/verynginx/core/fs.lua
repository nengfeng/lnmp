-- -*- coding: utf-8 -*-
-- @Date    : 2026-12-23
-- @Disc    : Filesystem helpers with lfs -> ffi -> shell fallbacks.
--
-- nginx workers run with umask 0, so io.open(path, "w") creates 0666 files.
-- The runtime contract is 0640 for JSON state (0600 for secrets) and 0644
-- for read-only data such as the GeoIP mmdb. These helpers let callers set
-- the mode explicitly even when lua-filesystem (lfs) is not installed for
-- the worker's LuaJIT (only the Lua 5.3 lfs.so exists on some hosts).

local _M = {}

local ffi_ok, ffi = pcall(require, "ffi")
if ffi_ok then
    pcall(ffi.cdef, [[
        int mkdir(const char *pathname, unsigned int mode);
        int chmod(const char *pathname, unsigned int mode);
        void *opendir(const char *name);
        int closedir(void *dir);
        int open(const char *pathname, int flags, int mode);
        long write(int fd, const void *buf, unsigned long count);
        int fsync(int fd);
        int close(int fd);
        int unlink(const char *pathname);
    ]])
end

local function quote_shell(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function shell_ok(cmd)
    local rc = os.execute(cmd)
    return rc == true or rc == 0
end

local function lfs_dir(path, lfs)
    if lfs and lfs.attributes then
        return lfs.attributes(path, "mode") == "directory"
    end
    return nil
end

local function is_dir(path, lfs)
    local via_lfs = lfs_dir(path, lfs)
    if via_lfs ~= nil then return via_lfs end
    if ffi_ok then
        local dir = ffi.C.opendir(path)
        if dir ~= nil then
            ffi.C.closedir(dir)
            return true
        end
        return false
    end
    return shell_ok("test -d " .. quote_shell(path))
end

-- chmod(path, mode_number) -> ok, err
-- mode_number is decimal (e.g. 416 = 0640, 420 = 0644, 448 = 0700).
function _M.chmod(path, mode)
    if type(path) ~= "string" or path == "" then
        return false, "empty_path"
    end
    mode = mode or 416

    local lfs_ok, lfs = pcall(require, "lfs")
    if lfs_ok and lfs.chmod then
        local ok, res, err = pcall(lfs.chmod, path, mode)
        if not ok then return false, tostring(res) end
        if res then return true end
        return false, tostring(err or "chmod_failed")
    end

    if ffi_ok then
        local ok, rc = pcall(function()
            return ffi.C.chmod(path, mode)
        end)
        if ok and rc == 0 then
            return true
        end
        return false, "chmod_failed"
    end

    -- Last resort: shell. Paths come from config/install roots; quote safely.
    local cmd = "chmod " .. string.format("%o", mode) .. " " .. quote_shell(path)
    if shell_ok(cmd) then
        return true
    end
    return false, "chmod_failed"
end

local function make_dir(d, mode, lfs)
    if lfs and lfs.mkdir then
        local ok, res, err = pcall(lfs.mkdir, d)
        if not ok then
            return false, tostring(res)
        end
        if not res then
            -- Another worker may have created it between is_dir and mkdir.
            if is_dir(d, lfs) then
                return false, nil
            end
            return false, tostring(err or "mkdir_failed")
        end
    elseif ffi_ok then
        local ok, rc = pcall(function()
            return ffi.C.mkdir(d, mode)
        end)
        if not (ok and rc == 0) then
            -- EEXIST: another worker won the race; never chmod an existing dir.
            if ok and ffi.errno() == 17 and is_dir(d, lfs) then
                return false, nil
            end
            if is_dir(d, lfs) then
                return false, nil
            end
            return false, "mkdir_failed"
        end
    else
        if not shell_ok("mkdir -- " .. quote_shell(d) .. " 2>/dev/null") then
            if is_dir(d, lfs) then
                return false, nil
            end
            return false, "mkdir_failed"
        end
    end

    local cok, cerr = _M.chmod(d, mode)
    if not cok then
        return false, "chmod failed: " .. tostring(cerr)
    end
    return true, nil
end

-- mkdir_p(path, mode_number) -> ok, err
-- Creates every missing component, sets mode on each created directory only.
-- Existing ancestors keep their mode (sticky/setgid bits included).
function _M.mkdir_p(path, mode)
    if type(path) ~= "string" or path == "" then
        return true
    end
    path = path:gsub("/+$", "")
    if path == "" then return true end
    mode = mode or 493  -- 0755

    local lfs_ok, lfs = pcall(require, "lfs")
    if not lfs_ok then lfs = nil end

    local absolute = path:sub(1, 1) == "/"
    local current = nil
    for seg in path:gmatch("[^/]+") do
        if seg ~= "." then
            if absolute then
                if current then current = current .. "/" .. seg
                else current = "/" .. seg end
            else
                if current then current = current .. "/" .. seg
                else current = seg end
            end
            if seg ~= ".." and not is_dir(current, lfs) then
                local ok, err = make_dir(current, mode, lfs)
                if not ok then
                    if err then
                        return false, tostring(err) .. ": " .. current
                    end
                    -- Lost a creation race; the directory now exists.
                end
            end
        end
    end
    return true
end

local tmp_seq = 0
local function temp_path(path)
    tmp_seq = tmp_seq + 1
    local pid = "0"
    if ngx and ngx.worker and ngx.worker.pid then
        local ok, value = pcall(ngx.worker.pid)
        if ok and value then pid = tostring(value) end
    end
    return string.format("%s.tmp.%s.%d.%d", path, pid, os.time(), tmp_seq)
end

local function write_all_fd(fd, data)
    local buf = ffi.cast("const char *", data)
    local len = #data
    local off = 0
    while off < len do
        local n = ffi.C.write(fd, buf + off, len - off)
        if n < 0 then
            if ffi.errno() ~= 4 then -- not EINTR
                return false, "write failed"
            end
            -- EINTR: retry
        elseif n == 0 then
            return false, "short write"
        else
            off = off + tonumber(n)
        end
    end
    return true
end

local function fsync_parent_dir(path)
    if not ffi_ok then return true end
    local dir = path:match("^(.*)/[^/]*$")
    if not dir or dir == "" then return true end
    local ok, result = pcall(function()
        local fd = ffi.C.open(dir, 0, 0)  -- O_RDONLY
        if not fd or fd < 0 then return false end
        local synced = ffi.C.fsync(fd) == 0
        local closed = ffi.C.close(fd) == 0
        return synced and closed
    end)
    return ok and result == true
end

-- write_atomic(path, data, mode_number, opts) -> ok, err
-- Creates a unique temp file with mode 0600 (O_EXCL on the ffi path), writes
-- all bytes, applies the final mode BEFORE rename, then atomically renames.
-- opts.fsync syncs file data; opts.dir_sync syncs the destination directory.
function _M.write_atomic(path, data, mode, opts)
    if type(path) ~= "string" or path == "" then
        return false, "empty_path"
    end
    if type(data) ~= "string" then
        return false, "data must be a string"
    end
    mode = mode or 416
    opts = opts or {}
    local tmp_path = temp_path(path)

    if ffi_ok then
        local ok, success, errmsg = pcall(function()
            -- O_WRONLY(1) | O_CREAT(64) | O_EXCL(128) = 193 ; mode 0600 = 384
            local fd = ffi.C.open(tmp_path, 193, 384)
            if not fd or fd < 0 then return false, "open temporary file failed" end
            local wrote, werr = write_all_fd(fd, data)
            if not wrote then
                ffi.C.close(fd)
                return false, werr
            end
            local cok, cerr = _M.chmod(tmp_path, mode)
            if not cok then
                ffi.C.close(fd)
                return false, "chmod failed: " .. tostring(cerr)
            end
            if opts.fsync then
                if ffi.C.fsync(fd) ~= 0 then
                    ffi.C.close(fd)
                    return false, "fsync failed"
                end
            end
            if ffi.C.close(fd) ~= 0 then return false, "close failed" end
            local renamed, rename_err = os.rename(tmp_path, path)
            if not renamed then return false, rename_err or "rename failed" end
            if opts.dir_sync and not fsync_parent_dir(path) then
                return false, "directory fsync failed"
            end
            return true, nil
        end)
        if ok and success then return true end
        pcall(function() ffi.C.unlink(tmp_path) end)
        -- ok=true: the inner block returned false with the real error in errmsg.
        -- ok=false: pcall caught a Lua/ffi error; success holds the message.
        if ok then return false, tostring(errmsg or "write failed") end
        return false, tostring(success)
    end

    -- Fallback when FFI is unavailable (e.g. Lua 5.3 test runner). Pre-create
    -- the temp file under umask 077 so it is never world-readable, then open
    -- without changing its mode and set the final mode before rename.
    shell_ok("umask 077 && : > " .. quote_shell(tmp_path) .. " 2>/dev/null")
    local f, ferr = io.open(tmp_path, "w")
    if not f then return false, tostring(ferr or "open temporary file failed") end
    local cok, cerr = _M.chmod(tmp_path, 384)  -- 0600
    if not cok then
        f:close()
        os.remove(tmp_path)
        return false, "chmod failed: " .. tostring(cerr)
    end
    local wrote, werr = f:write(data)
    if opts.fsync then f:flush() end
    local closed, close_err = f:close()
    if not wrote or not closed then
        os.remove(tmp_path)
        return false, tostring(werr or close_err or "write/close failed")
    end
    local cok2, cerr2 = _M.chmod(tmp_path, mode)
    if not cok2 then
        os.remove(tmp_path)
        return false, "chmod failed: " .. tostring(cerr2)
    end
    local renamed, rename_err = os.rename(tmp_path, path)
    if not renamed then
        os.remove(tmp_path)
        return false, tostring(rename_err or "rename failed")
    end
    if opts.dir_sync and not fsync_parent_dir(path) then
        return false, "directory fsync failed"
    end
    return true
end

return _M
