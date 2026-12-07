-- the download path, run in a child nvim against a read-only copy of lua/ (no bin/,
-- no .git, no Makefile) so the repo's own bin/differ-sidecar can't win the lookup.
-- releases come from a file:// fixture dir through the download module's base_url
local HASH = require("differ.sidecar.hash")
local download = require("differ.sidecar.download")

-- the child: point the download at `base`, run `body`, print what it collected as json
local CHILD = [[
local plugin, base, body = arg[1], arg[2], arg[3]
vim.opt.rtp:prepend(plugin)
vim.o.termguicolors = true
local notes = {}
vim.notify = function(msg) notes[#notes + 1] = msg end
require("differ.sidecar.download").base_url = base
require("differ").setup({})
local sidecar = require("differ.sidecar")
local out = { notes = notes }
local pending = 0
local function track(key)
    pending = pending + 1
    return function(err, res)
        out[key] = { err = type(err) == "table" and err.message or err, res = res }
        pending = pending - 1
    end
end
assert(loadstring(body))(sidecar, track)
vim.wait(10000, function() return pending == 0 end)
sidecar.stop()
io.stdout:write(vim.json.encode(out))
]]

local FAKE = table.concat({
    "#!/bin/sh",
    "while IFS= read -r line; do",
    '  id=$(printf %s "$line" | sed \'s/.*"id":\\([0-9]*\\).*/\\1/\')',
    '  printf \'{"id":%s,"result":{"protocol":1,"binary":"fake"}}\\n\' "$id"',
    "done",
}, "\n") .. "\n"

local function sha256_file(path)
    local cmd = vim.fn.executable("sha256sum") == 1 and { "sha256sum", path }
        or { "shasum", "-a", "256", path }
    return vim.fn.system(cmd):match("^(%x+)")
end

describe("differ.sidecar download", function()
    local tmp, plugin, data, releases, script

    -- publish `bin` as this machine's asset under sidecar-<HASH>, listing `sum` (or
    -- its real digest) in checksums.txt
    local function publish(bin, sum)
        local dir = vim.fs.joinpath(releases, "sidecar-" .. HASH)
        vim.fn.mkdir(dir, "p")
        local asset = "differ-sidecar-" .. assert(download.platform())
        local path = vim.fs.joinpath(dir, asset)
        local f = assert(io.open(path, "wb"))
        f:write(bin)
        f:close()
        vim.fn.writefile({
            ("%s  differ-sidecar-plan9-mips"):format(("0"):rep(64)),
            ("%s  %s"):format(sum or sha256_file(path), asset),
        }, vim.fs.joinpath(dir, "checksums.txt"))
    end

    local function run(body, base, env)
        local res = vim.system({
            vim.v.progpath,
            "--clean",
            "-l",
            script,
            plugin,
            base or ("file://" .. releases),
            body,
        }, {
            env = vim.tbl_extend("force", { XDG_DATA_HOME = data }, env or {}),
            text = true,
        }):wait(20000)
        assert.are.equal(0, res.code, res.stderr)
        return vim.json.decode(res.stdout)
    end

    local function cache_dir()
        return vim.fs.joinpath(data, "nvim", "differ", "sidecar", HASH)
    end

    local function cache_entries()
        local names = {}
        for name in vim.fs.dir(cache_dir()) do
            names[#names + 1] = name
        end
        table.sort(names)
        return names
    end

    local PING = 'local s, t = ... s.ping(t("ping"))'

    before_each(function()
        tmp = vim.fn.tempname()
        plugin = vim.fs.joinpath(tmp, "plugin")
        data = vim.fs.joinpath(tmp, "data")
        releases = vim.fs.joinpath(tmp, "releases")
        script = vim.fs.joinpath(tmp, "child.lua")
        vim.fn.mkdir(plugin, "p")
        vim.fn.mkdir(releases, "p")
        vim.fn.system({ "cp", "-R", vim.fn.getcwd() .. "/lua", plugin })
        vim.fn.system({ "chmod", "-R", "a-w", plugin })
        vim.fn.writefile(vim.split(CHILD, "\n"), script)
    end)

    after_each(function()
        vim.fn.system({ "chmod", "-R", "u+w", tmp })
        vim.fn.delete(tmp, "rf")
    end)

    it("downloads into the data dir, verifies it, and reuses the cache", function()
        publish(FAKE)
        local out = run(PING)
        assert.is_nil(out.ping.err)
        assert.are.equal("fake", out.ping.res.binary)
        assert.are.same({ "differ-sidecar" }, cache_entries())
        assert.are.equal(
            "rwxr-xr-x",
            vim.fn.getfperm(vim.fs.joinpath(cache_dir(), "differ-sidecar"))
        )

        -- nothing left to download from, so only the cached binary can answer
        vim.fn.delete(releases, "rf")
        local again = run(PING)
        assert.is_nil(again.ping.err)
        assert.are.equal("fake", again.ping.res.binary)
        assert.are.same({}, again.notes)
    end)

    it("shares one download between concurrent requests and install", function()
        publish(FAKE)
        local out = run([[
            local s, t = ...
            s.install(t("install"))
            s.ping(t("a"))
            s.ping(t("b"))
        ]])
        assert.are.equal(vim.fs.joinpath(cache_dir(), "differ-sidecar"), out.install.res)
        assert.are.equal("fake", out.a.res.binary)
        assert.are.equal("fake", out.b.res.binary)
        assert.are.equal(1, #out.notes)
        assert.matches("downloading the sidecar for " .. HASH, out.notes[1], 1, true)
    end)

    it("refuses a binary whose checksum doesn't match and caches nothing", function()
        publish(FAKE, ("ab"):rep(32))
        local out = run(PING)
        assert.matches("checksum mismatch", out.ping.err, 1, true)
        assert.is_nil(vim.uv.fs_stat(cache_dir()))
    end)

    it("says an unpublished hash isn't published yet when it can't build", function()
        local out = run(PING)
        assert.matches(
            ("the sidecar for this version (%s) isn't published yet"):format(HASH),
            out.ping.err,
            1,
            true
        )
        assert.matches("make go-build", out.ping.err, 1, true)
        assert.is_nil(vim.uv.fs_stat(cache_dir()))
    end)

    it("builds from source when nothing is published and the plugin dir is writable", function()
        vim.fn.system({ "chmod", "-R", "u+w", plugin })
        vim.fn.writefile({}, vim.fs.joinpath(plugin, "Makefile"))
        local fake = vim.fs.joinpath(tmp, "fake-sidecar")
        vim.fn.writefile(vim.split(FAKE, "\n"), fake)
        local tools = vim.fs.joinpath(tmp, "tools")
        vim.fn.mkdir(tools, "p")
        vim.fn.writefile({ "#!/bin/sh" }, tools .. "/go")
        vim.fn.writefile({
            "#!/bin/sh",
            '[ "$1" = go-build ] || exit 2',
            "mkdir -p bin && cp " .. fake .. " bin/differ-sidecar && chmod 755 bin/differ-sidecar",
        }, tools .. "/make")
        vim.fn.setfperm(tools .. "/go", "rwxr-xr-x")
        vim.fn.setfperm(tools .. "/make", "rwxr-xr-x")

        local out = run(PING, nil, { PATH = tools .. ":" .. vim.env.PATH })
        assert.is_nil(out.ping.err)
        assert.are.equal("fake", out.ping.res.binary)
        assert.matches("building it with `make go-build`", out.notes[#out.notes], 1, true)
        assert.is_nil(vim.uv.fs_stat(cache_dir()))
    end)

    -- a bin/ answering as "bundled", its mtime `offset` seconds from hash.lua's
    local function bundled_bin(offset)
        vim.fn.system({ "chmod", "-R", "u+w", plugin })
        local bin = vim.fs.joinpath(plugin, "bin", "differ-sidecar")
        vim.fn.mkdir(vim.fs.dirname(bin), "p")
        vim.fn.writefile(vim.split(FAKE:gsub('"fake"', '"bundled"'), "\n"), bin)
        vim.fn.setfperm(bin, "rwxr-xr-x")
        local hashed = vim.uv.fs_stat(vim.fs.joinpath(plugin, "lua/differ/sidecar/hash.lua"))
        local t = hashed.mtime.sec + offset
        vim.uv.fs_utime(bin, t, t)
    end

    it("skips a bin/ older than hash.lua for the download", function()
        publish(FAKE)
        bundled_bin(-60)
        local out = run(PING)
        assert.is_nil(out.ping.err)
        assert.are.equal("fake", out.ping.res.binary)
        assert.are.same({ "differ-sidecar" }, cache_entries())
    end)

    it("uses a bin/ built since hash.lua last changed", function()
        publish(FAKE)
        bundled_bin(60)
        local out = run(PING)
        assert.is_nil(out.ping.err)
        assert.are.equal("bundled", out.ping.res.binary)
        assert.are.same({}, out.notes)
        assert.is_nil(vim.uv.fs_stat(cache_dir()))
    end)

    it("ignores a temp file a killed download left behind", function()
        publish(FAKE)
        vim.fn.mkdir(cache_dir(), "p")
        vim.fn.writefile({ "partial" }, vim.fs.joinpath(cache_dir(), "differ-sidecar.1.1.part"))
        local out = run(PING)
        assert.is_nil(out.ping.err)
        assert.are.equal("fake", out.ping.res.binary)
    end)
end)
