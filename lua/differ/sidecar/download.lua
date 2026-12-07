-- fetching a published differ-sidecar release into the cache under stdpath("data").
-- the binary lands in a temp file beside its final path and is renamed into place only
-- once its sha256 matches checksums.txt, so the final path is always a whole, verified
-- binary even when nvim exits mid-download

local M = {}

-- the release download root; specs point it at a file:// fixture dir
M.base_url = "https://github.com/undont/differ.nvim/releases/download"

-- a temp file older than this belongs to a run that died
local STALE_TEMP_S = 3600

local OS = { Darwin = "darwin", Linux = "linux" }
local ARCH = { x86_64 = "amd64", amd64 = "amd64", arm64 = "arm64", aarch64 = "arm64" }

-- the release asset suffix for this machine, e.g. "darwin-arm64"
---@return string|nil platform
---@return string|nil err
function M.platform()
    local uname = vim.uv.os_uname()
    local os, arch = OS[uname.sysname], ARCH[uname.machine]
    if not (os and arch) then
        return nil, ("no prebuilt sidecar for %s %s"):format(uname.sysname, uname.machine)
    end
    return os .. "-" .. arch
end

-- why nothing can be downloaded on this machine, or nil when a download can run
---@return string|nil
function M.unavailable()
    local _, err = M.platform()
    if err then
        return err
    end
    if vim.fn.executable("curl") ~= 1 then
        return "curl is not on PATH, so the sidecar can't be downloaded"
    end
    return nil
end

---@param hash string
---@return string
function M.cache_bin(hash)
    return vim.fs.joinpath(vim.fn.stdpath("data"), "differ", "sidecar", hash, "differ-sidecar")
end

local function read_bytes(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local bytes = f:read("*a")
    f:close()
    return bytes
end

-- the hex digest checksums.txt lists for `name`, in sha256sum's `<hex>  <name>` lines
local function listed_sum(sums, name)
    for line in sums:gmatch("[^\n]+") do
        local hex, file = line:match("^(%x+)%s+%*?(%S+)%s*$")
        if file == name then
            return hex:lower()
        end
    end
    return nil
end

local function remove_stale_temps(dir)
    local now = os.time()
    for name, kind in vim.fs.dir(dir) do
        local path = vim.fs.joinpath(dir, name)
        local stat = kind == "file" and name:find("%.part$") and vim.uv.fs_stat(path)
        if stat and now - stat.mtime.sec > STALE_TEMP_S then
            os.remove(path)
        end
    end
end

-- curl `url` into `out`. cb(err, missing): missing is true when the url doesn't exist
-- (an http 404, or an absent file:// path)
local function curl(url, out, cb)
    vim.system(
        { "curl", "-fsSL", "-w", "%{http_code}", "-o", out, url },
        { text = true },
        vim.schedule_wrap(function(res)
            if res.code == 0 then
                return cb(nil, false)
            end
            local missing = res.code == 37 or vim.trim(res.stdout or "") == "404"
            cb(vim.trim(res.stderr or ""), missing)
        end)
    )
end

-- download, verify and cache the release binary for `hash`. cb(err, path, unpublished)
-- runs on the main loop; unpublished is true when no release exists for `hash`
---@param hash string
---@param cb fun(err: string|nil, path: string|nil, unpublished: boolean|nil)
function M.fetch(hash, cb)
    local why = M.unavailable()
    if why then
        return cb(why)
    end
    local asset = "differ-sidecar-" .. M.platform()
    local release = ("%s/sidecar-%s"):format(M.base_url, hash)
    local final = M.cache_bin(hash)
    local dir = vim.fs.dirname(final)
    vim.fn.mkdir(dir, "p")
    remove_stale_temps(dir)
    local temp = ("%s.%d.%d.part"):format(final, vim.uv.os_getpid(), vim.uv.hrtime())
    local sums_temp = temp .. ".sums.part"

    local function fail(err, unpublished)
        os.remove(temp)
        os.remove(sums_temp)
        vim.uv.fs_rmdir(dir) -- only succeeds when nothing else is cached there
        cb(err, nil, unpublished)
    end

    curl(release .. "/checksums.txt", sums_temp, function(err, missing)
        if err then
            return fail(("couldn't fetch checksums for sidecar-%s: %s"):format(hash, err), missing)
        end
        local want = listed_sum(read_bytes(sums_temp) or "", asset)
        os.remove(sums_temp)
        if not want then
            return fail(("sidecar-%s lists no checksum for %s"):format(hash, asset), true)
        end
        curl(release .. "/" .. asset, temp, function(err2, missing2)
            if err2 then
                return fail(("couldn't download %s: %s"):format(asset, err2), missing2)
            end
            local got = vim.fn.sha256(read_bytes(temp) or "")
            if got ~= want then
                return fail(
                    ("checksum mismatch for %s (sidecar-%s); not using it"):format(asset, hash)
                )
            end
            vim.uv.fs_chmod(temp, tonumber("755", 8))
            local ok, rerr = vim.uv.fs_rename(temp, final)
            if not ok then
                return fail(("couldn't move the sidecar into %s: %s"):format(dir, rerr))
            end
            cb(nil, final)
        end)
    end)
end

return M
