-- writes real session files in one child nvim and loads them in another

local helpers = require("test.nvim.git.helpers")
local git, write = helpers.git, helpers.write

local plugin_root = vim.fn.getcwd()

-- prelude for both children: `state()` describes every tab and what differ reported
local PRELUDE = [[
vim.o.swapfile = false
_G.notes = {}
vim.notify = function(msg) notes[#notes + 1] = msg end
function _G.state()
    local loaded, git = pcall(require, "differ.git")
    local out = { tabs = {}, notes = notes, current = vim.fn.tabpagenr(), leftovers = {} }
    local shown = {}
    for i, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local entry = { wins = {} }
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
            local buf = vim.api.nvim_win_get_buf(win)
            shown[buf] = true
            entry.wins[#entry.wins + 1] = vim.fs.basename(vim.api.nvim_buf_get_name(buf))
        end
        table.sort(entry.wins)
        local s = loaded and git.session_in_tab(tab)
        if s then
            entry.session = s.reopen and s.reopen() or "merge"
            entry.root = s.root
        end
        out.tabs[i] = entry
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        local name = vim.api.nvim_buf_get_name(buf)
        if name:find("^differ://") and not shown[buf] then
            out.leftovers[#out.leftovers + 1] = name
        end
    end
    return out
end
]]

local function lua_file(text)
    local path = vim.fn.tempname() .. ".lua"
    write(path, text)
    return path
end

-- run nvim with `args`, then `body`; returns the state() it finished in
local function child(cwd, args, body, without_differ)
    local out = vim.fn.tempname()
    local cmd =
        { vim.v.progpath, "--clean", "--headless", "--cmd", "luafile " .. lua_file(PRELUDE) }
    if not without_differ then
        vim.list_extend(cmd, { "--cmd", "set rtp^=" .. vim.fn.fnameescape(plugin_root) })
    end
    vim.list_extend(cmd, args)
    local tail = body
        .. "\nvim.wait(50)\nvim.fn.writefile({ vim.json.encode(state()) }, "
        .. vim.inspect(out)
        .. ")"
    vim.list_extend(cmd, { "-c", "luafile " .. lua_file(tail), "-c", "qa!" })
    local res = vim.system(cmd, { cwd = cwd, text = true, timeout = 20000 }):wait()
    assert(vim.uv.fs_stat(out), "child nvim didn't finish: " .. (res.stderr or ""))
    assert.are.equal("", res.stderr)
    return vim.json.decode(vim.fn.readfile(out)[1])
end

-- run `body` in a child on `root`, then write its session file
local function save(root, body)
    local path = vim.fn.tempname() .. ".vim"
    child(root, {}, body .. "\nvim.cmd.mksession(" .. vim.inspect(path) .. ")")
    return path
end

local function load(path, body)
    return child(plugin_root, { "-S", path }, body or "")
end

-- three committed files, two of them modified, on a branch one commit ahead of main
local function repo(dir)
    local root = dir or vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    root = vim.uv.fs_realpath(root)
    git(root, "init", "-q")
    for _, name in ipairs({ "a.txt", "b.txt", "c.txt" }) do
        write(root .. "/" .. name, "one\n")
    end
    git(root, "add", ".")
    git(root, "commit", "-q", "-m", "first")
    git(root, "checkout", "-q", "-b", "feature")
    write(root .. "/a.txt", "two\n")
    write(root .. "/b.txt", "two\n")
    git(root, "commit", "-q", "-am", "second")
    write(root .. "/a.txt", "three\n")
    write(root .. "/b.txt", "three\n")
    return root
end

local function merging_repo()
    local root = repo()
    git(root, "commit", "-q", "-am", "third")
    git(root, "checkout", "-q", "main")
    write(root .. "/a.txt", "main\n")
    git(root, "commit", "-q", "-am", "main")
    vim.system({ "git", "merge", "--no-edit", "feature" }, { cwd = root }):wait()
    return root
end

-- each tab as its differ opener, else its window names
local function layout(state)
    return vim.tbl_map(function(tab)
        if tab.session then
            return tab.session.open or tab.session
        end
        return table.concat(tab.wins, " ")
    end, state.tabs)
end

-- lua running each ex command in turn; `:Differ` takes a `|` as an argument
local function ex(...)
    return vim.iter({ ... })
        :map(function(cmd)
            return ("vim.cmd(%q)\n"):format(cmd)
        end)
        :join("")
end

local SELECT_B = 'require("differ.panel").current():goto_path("b.txt", true)\n'

describe("vim session restore", function()
    it("reopens a diff tab in the middle, focused, on its selected file", function()
        local root = repo()
        local path = save(root, ex("edit a.txt", "tabnew c.txt", "tabfirst", "Differ") .. SELECT_B)
        local got = load(path)
        assert.are.same({ "a.txt", "panel", "c.txt" }, layout(got))
        assert.are.equal(2, got.current)
        assert.are.equal("b.txt", got.tabs[2].session.opts.select)
        assert.are.same({ "b.txt", "panel" }, got.tabs[2].wins)
        assert.are.equal(root, got.tabs[2].root)
        assert.are.same({}, got.leftovers)
        assert.are.same({}, got.notes)
    end)

    it("reopens a first and a last tab without taking the focus", function()
        local root = repo()
        local first = save(root, ex("edit c.txt", "Differ", "tabmove 0", "tablast"))
        local got = load(first)
        assert.are.same({ "panel", "c.txt" }, layout(got))
        assert.are.equal(2, got.current)

        local last = save(root, ex("edit c.txt", "Differ", "tabfirst"))
        got = load(last)
        assert.are.same({ "c.txt", "panel" }, layout(got))
        assert.are.equal(1, got.current)
    end)

    it("reopens a diff that is the only tab", function()
        local path = save(repo(), ex("edit c.txt", "Differ", "tabonly"))
        local got = load(path)
        assert.are.same({ "panel" }, layout(got))
    end)

    it("keeps the rev, and resolves base again", function()
        local root = repo()
        local got = load(save(root, ex("edit c.txt", "Differ main..feature")))
        assert.are.same({ "main..feature" }, got.tabs[2].session.opts.rev)

        local path = save(root, ex("edit c.txt", "Differ base"))
        git(root, "branch", "-m", "main", "master")
        got = load(path)
        assert.are.same({ "c.txt", "base_panel" }, layout(got))
    end)

    it("reopens file history on its selected commit", function()
        local root = repo()
        local first = vim.trim(git(root, "rev-parse", "main"))
        local path = save(
            root,
            ex("edit a.txt", "Differ log") .. 'require("differ.history").current():_open(2, true)'
        )
        local got = load(path)
        assert.are.same({ "a.txt", "history" }, layout(got))
        assert.are.same({ sha = first }, got.tabs[2].session.opts.select)
    end)

    it("reopens range history on its selected commit and file", function()
        local root = repo()
        local first = vim.trim(git(root, "rev-parse", "main"))
        local path = save(
            root,
            ex("edit a.txt", "Differ log HEAD")
                .. 'require("differ.history").current():_open_file(2, 3, true)'
        )
        local got = load(path)
        assert.are.same({ "a.txt", "range_history" }, layout(got))
        assert.are.same({ sha = first, path = "c.txt" }, got.tabs[2].session.opts.select)
        assert.are.equal("HEAD", got.tabs[2].session.opts.range)

        got = load(save(root, ex("edit a.txt", "Differ log base")))
        assert.are.same({ "a.txt", "base_history" }, layout(got))
    end)

    it("reopens a diff and a history saved together", function()
        local path = save(
            repo(),
            ex("edit a.txt", "Differ log", "tabfirst", "lua require('differ').open()", "tabfirst")
        )
        local got = load(path)
        assert.are.same({ "a.txt", "panel", "history" }, layout(got))
        assert.are.equal(1, got.current)
    end)

    it("closes a merge tab", function()
        local path = save(merging_repo(), ex("edit c.txt", "Differ mergetool"))
        local got = load(path)
        assert.are.same({ "c.txt" }, layout(got))
        assert.are.same({}, got.leftovers)
    end)

    it("reopens a diff mid-conflict as a diff", function()
        local root = merging_repo()
        local path = save(root, ex("edit c.txt", "lua require('differ').open()"))
        assert.are.same({ "c.txt", "panel" }, layout(load(path)))
    end)

    it("closes the tab and reports when nothing is left to show", function()
        local root = repo()
        local path = save(root, ex("edit c.txt", "tabnew a.txt", "tabfirst", "Differ"))
        git(root, "checkout", "-q", ".")
        local got = load(path)
        assert.are.same({ "c.txt", "a.txt" }, layout(got))
        assert.are.same({ "differ: no changes to show" }, got.notes)
    end)

    it("closes the tab and reports when the repo is gone", function()
        local root = repo()
        local path = save(root, ex("enew", "Differ"))
        vim.fn.delete(root, "rf")
        write(path, (table.concat(vim.fn.readfile(path), "\n"):gsub("\ncd [^\n]*", "")) .. "\n")
        local got = load(path)
        assert.are.same({ "" }, layout(got))
        assert.are.equal(1, #got.notes)
        assert.is_truthy(got.notes[1]:find("not a git repository", 1, true))
    end)

    it("takes a repo path with spaces and quotes", function()
        local root = repo(vim.fn.tempname() .. [[/it's a "repo"]])
        local got = load(save(root, ex("edit c.txt", "Differ")))
        assert.are.same({ "c.txt", "panel" }, layout(got))
        assert.are.equal(root, got.tabs[2].root)
    end)

    it("restores without blank or tabpages in 'sessionoptions'", function()
        local root = repo()
        local open = ex("edit a.txt", "Differ")
        local got = load(save(root, open .. 'vim.opt.sessionoptions:remove("blank")'))
        assert.are.same({ "a.txt", "panel" }, layout(got))

        local current_only = 'vim.opt.sessionoptions:remove("tabpages")\n'
        got = load(save(root, open .. current_only))
        assert.are.same({ "panel" }, layout(got))

        -- the differ tab isn't the one written
        got = load(save(root, open .. current_only .. ex("tabfirst")))
        assert.are.same({ "a.txt" }, layout(got))
    end)

    it("loads without differ installed", function()
        local path = save(repo(), ex("edit a.txt", "Differ", "tabfirst"))
        local got = child(plugin_root, { "-S", path }, "", true)
        assert.are.equal(2, #got.tabs)
        assert.are.same({ "a.txt" }, got.tabs[1].wins)
        assert.are.same({}, got.notes)
    end)

    it("appends nothing with no differ tab open, and one line however often it saves", function()
        local root = repo()
        local function appended(path)
            local n = 0
            for _, line in ipairs(vim.fn.readfile(path)) do
                if line:find("differ.vim_session", 1, true) then
                    n = n + 1
                end
            end
            return n
        end
        assert.are.equal(0, appended(save(root, ex("edit a.txt", "Differ", "Differ close"))))

        local path = save(root, ex("edit a.txt", "Differ"))
        child(
            root,
            { "-S", path },
            ([[
            vim.cmd("mksession! " .. %q)
            vim.o.viewdir = vim.fn.tempname()
            vim.cmd("tabfirst | mkview")
            ]]):format(path)
        )
        assert.are.equal(1, appended(path))
    end)

    describe("over a live differ session", function()
        for _, case in ipairs({
            { name = "diff window focused", open = { "Differ" } },
            { name = "panel focused", open = { "Differ", "wincmd w" } },
            { name = "another tab focused", open = { "Differ", "tabfirst" } },
            { name = "history", open = { "Differ log" } },
        }) do
            it("loads every tab: " .. case.name, function()
                local root = repo()
                local path = save(root, ex("edit c.txt", "tabnew b.txt", "Differ", "tabfirst"))
                local plain = save(root, ex("edit c.txt", "tabnew b.txt", "tabfirst"))
                for file, want in pairs({
                    [path] = { "c.txt", "b.txt", "panel" },
                    [plain] = { "c.txt", "b.txt" },
                }) do
                    local got =
                        child(root, { "a.txt" }, ex(unpack(case.open)) .. ex("source " .. file))
                    assert.are.same(want, layout(got))
                    assert.are.equal(1, got.current)
                    assert.are.same({}, got.leftovers)
                end
            end)
        end

        it("loads every tab: merge tool", function()
            local root = merging_repo()
            local path = save(root, ex("edit c.txt", "tabnew b.txt", "tabfirst"))
            local got = child(root, { "c.txt" }, ex("Differ mergetool", "source " .. path))
            assert.are.same({ "c.txt", "b.txt" }, layout(got))
            assert.are.equal(1, got.current)
        end)
    end)
end)
