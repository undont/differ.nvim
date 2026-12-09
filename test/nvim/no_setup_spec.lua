-- runs under headless nvim without ever calling setup(): every surface reads the
-- resolved defaults that get_config() falls back to
local helpers = require("test.nvim.git.helpers")
local sidecar = require("differ.sidecar")
local pr = require("differ.pr")

---@param buf integer
---@return table<string, string>
local function maps_of(buf)
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
        out[m.lhs] = m.desc or ""
    end
    return out
end

---@param responses table<string, { result: any }>
---@return fun() restore
local function stub_sidecar(responses)
    local real = sidecar.request
    sidecar.request = function(method, _params, cb)
        local r = responses[method]
        vim.schedule(function()
            cb(nil, r and r.result or {})
        end)
    end
    return function()
        sidecar.request = real
    end
end

describe("without setup()", function()
    it("leaves differ.config nil", function()
        assert.is_nil(require("differ").config)
        assert.are.equal("table", type(require("differ").get_config().keymaps.panel))
    end)

    it("opens the local panel with its keymaps", function()
        local root = helpers.fresh_repo()
        helpers.write(root .. "/a.lua", "local x = 2\nreturn x\n")
        vim.cmd.edit(root .. "/a.lua")

        local p = helpers.open_panel()
        assert.is_true(p:is_open())
        assert.is_not_nil(maps_of(p.bufnr)["g?"])

        require("differ.git").close()
    end)

    it("opens a file view with the diff keymaps", function()
        local v = require("differ").diff({
            path = "a.lua",
            old_text = "local x = 1\n",
            new_text = "local x = 2\n",
        })
        local km = maps_of(v.columns[1].bufnr)
        assert.is_not_nil(km["]c"])
        assert.is_not_nil(km["g?"])
        v:close()
    end)

    it("opens history with the history keymaps", function()
        local root = helpers.fresh_repo()
        helpers.write(root .. "/a.lua", "local x = 2\nreturn x\n")
        helpers.git(root, "commit", "-q", "-am", "bump")
        vim.cmd.edit(root .. "/a.lua")

        require("differ.git").history({})
        local h = require("differ.history").current()
        assert.is_true(h ~= nil and h:is_open())
        assert.is_not_nil(maps_of(h.bufnr)["K"])
        h:close()
    end)

    it("opens the merge tool with the merge keymaps", function()
        local root = helpers.fresh_repo()
        local git = helpers.git
        git(root, "checkout", "-q", "-b", "feature")
        helpers.write(root .. "/a.lua", "local x = 'theirs'\nreturn x\n")
        git(root, "commit", "-q", "-am", "theirs")
        git(root, "checkout", "-q", "main")
        helpers.write(root .. "/a.lua", "local x = 'ours'\nreturn x\n")
        git(root, "commit", "-q", "-am", "ours")
        vim.system({ "git", "merge", "feature" }, { cwd = root }):wait()
        vim.cmd.edit(root .. "/a.lua")

        local merge = require("differ.merge")
        merge.open({})
        local s = assert(merge.current())
        assert.is_not_nil(maps_of(s.result_buf)["]x"])
        merge.close()
    end)

    it("opens a PR view with the pr panel keymaps", function()
        local restore = stub_sidecar({
            get_pr = {
                result = {
                    title = "add widget",
                    body = "",
                    author = "octocat",
                    base_sha = "aaa1111",
                    head_sha = "bbb2222",
                    head_ref = "feature",
                    url = "https://example.test/acme/widget/pull/7",
                    state = "open",
                    draft = false,
                    mergeable = "MERGEABLE",
                    files = {
                        {
                            path = "a.txt",
                            status = "modified",
                            additions = 1,
                            deletions = 1,
                            viewed_state = "UNVIEWED",
                        },
                    },
                },
            },
            get_file_versions = {
                result = { base = { content = "a\n" }, head = { content = "b\n" } },
            },
            get_threads = { result = {} },
        })
        finally(function()
            pr.end_session()
            restore()
        end)

        pr.show({ owner = "acme", repo = "widget", number = 7 })
        assert.is_true(vim.wait(1000, function()
            local s = pr.current_session()
            return s ~= nil and s.view ~= nil and s.view:is_open() and s.panel ~= nil
        end))

        local km = maps_of(pr.current_session().panel.bufnr)
        assert.is_truthy((km["<Tab>"] or ""):find("toggle viewed", 1, true))
        assert.is_truthy((km["go"] or ""):find("PR overview", 1, true))
    end)
end)
