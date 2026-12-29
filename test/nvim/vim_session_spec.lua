-- runs under headless nvim: writes a real session file with differ tabs open, clears every
-- tab, then sources the file and checks what came back. the sidecar is stubbed

-- the specs change cwd, and the runner's package.path is relative to the repo
local saved_cwd = vim.fn.getcwd()
package.path = ("%s/lua/?.lua;%s/lua/?/init.lua;%s/?.lua;"):format(saved_cwd, saved_cwd, saved_cwd)
    .. package.path

local History = require("differ.history")
local Panel = require("differ.panel")
local pr = require("differ.pr")
local sidecar = require("differ.sidecar")
local dispatch = require("differ.command").dispatch
local fixture = require("test.nvim.fixture")
local helpers = require("test.nvim.git.helpers")

local git, write = helpers.git, helpers.write
local saved_sessionoptions = vim.o.sessionoptions

-- on feature, one commit ahead of main, with a.txt and b.txt modified in the worktree
local feature_repo = fixture.cached(function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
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
end)

-- stopped mid-merge with a.txt conflicted
local merging_repo = fixture.cached(function()
    local root = feature_repo()
    git(root, "commit", "-q", "-am", "third")
    git(root, "checkout", "-q", "main")
    write(root .. "/a.txt", "main\n")
    git(root, "commit", "-q", "-am", "main")
    vim.system({ "git", "merge", "--no-edit", "feature" }, { cwd = root }):wait()
    return root
end)

-- cd into `root` with `file` open
local function enter(root, file)
    vim.cmd.cd(vim.fn.fnameescape(root))
    vim.cmd.edit(file)
    return root
end

-- let scheduled work land: sidecar answers, sessions closing down
local function settle()
    vim.wait(20)
end

-- back to one empty tab with no differ session, as nvim starts
local function clear()
    require("differ.merge").close()
    pr.end_session()
    local panel, history = Panel.current(), History.current()
    if panel then
        panel:close()
    end
    if history then
        history:close()
    end
    require("differ.pr.placeholder").drop()
    settle()
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only!")
    vim.cmd("enew!")
    vim.cmd("silent! %bwipeout!")
    vim.cmd.cd(saved_cwd)
    vim.v.this_session = ""
    -- registered as the first differ tab opens, so a new nvim has none
    pcall(vim.api.nvim_del_augroup_by_name, "differ.vim_session")
end

-- write the session file, then clear
local function save()
    local path = vim.fn.tempname() .. ".vim"
    vim.cmd.mksession(path)
    clear()
    return path
end

local function load(path)
    _G.notifs = {}
    vim.cmd("silent source " .. path)
    settle()
end

-- what window `win` shows: its buffer's name without the `#<bufnr>` differ adds to one
-- that's taken. a session file recreates differ's windows with empty buffers so named
local function shown(api, win)
    local buf = api.nvim_win_get_buf(win)
    local path = api.nvim_buf_get_name(buf)
    local name = vim.fs.basename(path):gsub("#%d+$", "")
    local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false))
    if vim.startswith(path, "differ://") and text == "" then
        return name .. " (empty)"
    end
    return name
end

-- each tab as what its windows show. a diff's window is named after its file
---@param api table|nil  -- another nvim's api
local function tabs(api)
    api = api or vim.api
    local out = {}
    for i, tab in ipairs(api.nvim_list_tabpages()) do
        local names = {}
        for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
            names[#names + 1] = shown(api, win)
        end
        table.sort(names)
        out[i] = table.concat(names, " ")
    end
    return out
end

-- the first line of tab `n`'s window
local function text_in(n)
    local win = vim.api.nvim_tabpage_get_win(vim.api.nvim_list_tabpages()[n])
    return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, 1, false)[1]
end

-- differ's named buffers that no window shows
local function hidden_buffers()
    return vim.tbl_filter(function(buf)
        return vim.startswith(vim.api.nvim_buf_get_name(buf), "differ://")
            and #vim.fn.win_findbuf(buf) == 0
    end, vim.api.nvim_list_bufs())
end

-- how many lines of the session file at `path` are differ's
local function differ_lines(path)
    return #vim.tbl_filter(function(line)
        return line:find("differ.vim_session", 1, true) ~= nil
    end, vim.fn.readfile(path))
end

local function same_path(want, got)
    assert.are.equal(vim.fn.resolve(want), vim.fn.resolve(got))
end

local function reset()
    clear()
    vim.o.sessionoptions = saved_sessionoptions
end

describe("restoring a vim session", function()
    after_each(reset)

    it("reopens a diff in the middle, focused, on its selected file", function()
        local root = enter(feature_repo(), "a.txt")
        vim.cmd("tabnew c.txt | tabfirst")
        dispatch({})
        Panel.current():goto_path("b.txt", true)
        load(save())
        assert.are.same({ "a.txt", "b.txt panel", "c.txt" }, tabs())
        assert.are.equal(2, vim.fn.tabpagenr())
        same_path(root, Panel.current().root)
        assert.are.same({}, hidden_buffers())
        assert.are.same({}, _G.notifs)
    end)

    it("reopens a diff in the first tab without focusing it", function()
        enter(feature_repo(), "c.txt")
        dispatch({})
        vim.cmd("tabmove 0 | tablast")
        load(save())
        assert.are.same({ "a.txt panel", "c.txt" }, tabs())
        assert.are.equal(2, vim.fn.tabpagenr())
    end)

    it("reopens a diff in the last tab without focusing it", function()
        enter(feature_repo(), "c.txt")
        dispatch({})
        vim.cmd("tabfirst")
        load(save())
        assert.are.same({ "c.txt", "a.txt panel" }, tabs())
        assert.are.equal(1, vim.fn.tabpagenr())
    end)

    it("reopens a diff that is the only tab", function()
        enter(feature_repo(), "c.txt")
        dispatch({})
        vim.cmd("tabonly")
        load(save())
        assert.are.same({ "a.txt panel" }, tabs())
    end)

    it("reopens a diff on its rev", function()
        enter(feature_repo(), "c.txt")
        dispatch({ "main..feature" })
        load(save())
        assert.are.same({ "c.txt", "a.txt panel" }, tabs())
        local model = helpers.view_in_origin(Panel.current()).model
        assert.are.same({ "one\n", "two\n" }, { model.old_text, model.new_text })
    end)

    it("compares with where the base branch is now", function()
        local root = enter(feature_repo(), "c.txt")
        dispatch({ "base" })
        assert.are.equal("one\n", helpers.view_in_origin(Panel.current()).model.old_text)
        local path = save()
        git(root, "branch", "-f", "main", "feature")
        load(path)
        local model = helpers.view_in_origin(Panel.current()).model
        assert.are.same({ "two\n", "three\n" }, { model.old_text, model.new_text })
    end)

    it("reopens file history on its selected commit", function()
        enter(feature_repo(), "a.txt")
        dispatch({ "log" })
        History.current():step("next")
        load(save())
        assert.are.same({ "a.txt", "a.txt history" }, tabs())
        local h = History.current()
        assert.are.equal("first", h.commits[h.index].subject)
    end)

    it("reopens range history on its selected commit and file", function()
        enter(feature_repo(), "a.txt")
        dispatch({ "log", "HEAD" })
        for _ = 1, 4 do -- a.txt and b.txt of the second commit, then into the first
            History.current():step("next")
        end
        load(save())
        assert.are.same({ "a.txt", "c.txt history" }, tabs())
        local h = History.current()
        assert.are.equal(2, #h.commits)
        assert.are.equal("first", h.commits[h.index].subject)
    end)

    it("lists the commits since where the base branch is now", function()
        local root = enter(feature_repo(), "a.txt")
        git(root, "commit", "-q", "-am", "third")
        dispatch({ "log", "base" })
        assert.are.equal(2, #History.current().commits)
        local path = save()
        git(root, "branch", "-f", "main", "feature~1")
        load(path)
        assert.are.same({ "a.txt", "a.txt history" }, tabs())
        local commits = History.current().commits
        assert.are.equal(1, #commits)
        assert.are.equal("third", commits[1].subject)
    end)

    it("reopens a diff to the left of a history", function()
        enter(feature_repo(), "a.txt")
        dispatch({ "log" })
        vim.cmd("tabfirst")
        dispatch({ "panel", "HEAD" })
        load(save())
        assert.are.same({ "a.txt", "a.txt panel", "a.txt history" }, tabs())
    end)

    it("goes to the file in the tab the diff was opened from", function()
        enter(feature_repo(), "c.txt")
        vim.cmd("tabnew c.txt | tabfirst")
        dispatch({})
        vim.cmd("tabmove $")
        load(save())
        assert.are.same({ "c.txt", "c.txt", "a.txt panel" }, tabs())
        helpers.view_in_origin(Panel.current()):jump_to_file()
        assert.are.same({ "a.txt", "c.txt" }, tabs())
        assert.are.equal(1, vim.fn.tabpagenr())
    end)

    it("closes a merge tool tab", function()
        enter(merging_repo(), "c.txt")
        dispatch({ "mergetool" })
        assert.are.equal(2, #tabs())
        load(save())
        assert.are.same({ "c.txt" }, tabs())
        assert.are.same({}, hidden_buffers())
    end)

    it("reopens a diff as a diff mid-conflict", function()
        enter(merging_repo(), "c.txt")
        require("differ").open()
        load(save())
        assert.are.same({ "c.txt", "a.txt panel" }, tabs())
    end)

    it("closes the tab and says so when there are no changes left", function()
        local root = enter(feature_repo(), "c.txt")
        vim.cmd("tabnew a.txt | tabfirst")
        dispatch({})
        local path = save()
        git(root, "checkout", "-q", ".")
        load(path)
        assert.are.same({ "c.txt", "a.txt" }, tabs())
        assert.are.equal(1, #_G.notifs)
        assert.are.equal("differ: no changes to show", _G.notifs[1].msg)
    end)

    it("closes the tab and says so when the repo is gone", function()
        local root = enter(feature_repo(), "c.txt")
        vim.cmd("enew")
        dispatch({})
        vim.opt.sessionoptions:remove("curdir") -- else the file fails at its own :cd
        local path = save()
        vim.fn.delete(root, "rf")
        load(path)
        assert.are.same({ "" }, tabs())
        assert.are.equal(1, #_G.notifs)
        assert.matches("not a git repository", _G.notifs[1].msg)
    end)

    it("reopens a repo whose path has spaces and quotes", function()
        local root = feature_repo()
        local quoted = root .. [[ it's a "repo"]]
        assert(vim.uv.fs_rename(root, quoted))
        enter(quoted, "c.txt")
        dispatch({})
        load(save())
        assert.are.same({ "c.txt", "a.txt panel" }, tabs())
        same_path(quoted, Panel.current().root)
    end)

    it("reopens a diff without blank in 'sessionoptions'", function()
        enter(feature_repo(), "a.txt")
        dispatch({})
        vim.opt.sessionoptions:remove("blank")
        load(save())
        assert.are.same({ "a.txt", "a.txt panel" }, tabs())
    end)

    describe("without tabpages in 'sessionoptions'", function()
        before_each(function()
            enter(feature_repo(), "a.txt")
            dispatch({})
            vim.opt.sessionoptions:remove("tabpages")
        end)

        it("reopens the diff from its own tab", function()
            load(save())
            assert.are.same({ "a.txt panel" }, tabs())
        end)

        it("leaves the diff out from another tab", function()
            vim.cmd("tabfirst")
            load(save())
            assert.are.same({ "a.txt" }, tabs())
        end)
    end)

    it("adds nothing to the session file once differ's tab is closed", function()
        enter(feature_repo(), "a.txt")
        dispatch({})
        dispatch({ "close" })
        assert.are.equal(0, differ_lines(save()))
    end)

    it("adds one line however often the session is saved", function()
        enter(feature_repo(), "a.txt")
        dispatch({})
        local path = save()
        load(path)
        vim.cmd("mksession! " .. path)
        vim.cmd("tabfirst")
        vim.cmd.mkview(vim.fn.tempname()) -- nvim 0.12 fires SessionWritePost here too
        assert.are.equal(1, differ_lines(path))
    end)
end)

describe("restoring the cursor line", function()
    after_each(reset)

    -- the last commit changes lines 2 and 8 of both files
    local edited_repo = fixture.cached(function()
        local root = vim.fn.tempname()
        vim.fn.mkdir(root, "p")
        git(root, "init", "-q")
        write(root .. "/a.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n")
        write(root .. "/b.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n")
        git(root, "add", ".")
        git(root, "commit", "-q", "-m", "first")
        write(root .. "/a.txt", "1\ntwo\n3\n4\n5\n6\n7\neight\n9\n")
        write(root .. "/b.txt", "1\ntwo\n3\n4\n5\n6\n7\neight\n9\n")
        git(root, "commit", "-q", "-am", "second")
        return root
    end)

    -- run `:Differ <args>` on a.txt and save with the cursor on the line reading `text`
    local function save_on(args, text)
        local root = enter(edited_repo(), "a.txt")
        dispatch(args)
        assert.is_true(vim.fn.search("^" .. text .. "$", "cw") > 0)
        return save(), root
    end

    for name, args in pairs({
        diff = { "HEAD~1" },
        ["file history"] = { "log" },
        ["range history"] = { "log", "HEAD" },
    }) do
        it("lands on a changed line: " .. name, function()
            load(save_on(args, "eight"))
            assert.are.equal("eight", vim.fn.getline("."))
        end)
    end

    it("lands on the change nearest an unchanged line", function()
        load(save_on({ "HEAD~1" }, "6"))
        assert.are.equal("8", vim.fn.getline("."))
    end)

    it("lands on the nearest change of a file that got shorter", function()
        local path, root = save_on({ "HEAD~1" }, "eight")
        write(root .. "/a.txt", "1\nshort\n")
        load(path)
        assert.are.equal("2", vim.fn.getline("."))
        assert.are.same({}, _G.notifs)
    end)

    it("starts another file on its first change when the saved one is gone", function()
        local path, root = save_on({ "HEAD~1" }, "eight")
        git(root, "checkout", "-q", "HEAD~1", "a.txt")
        load(path)
        assert.are.same({ "a.txt", "b.txt panel" }, tabs())
        assert.are.equal("2", vim.fn.getline("."))
    end)

    it("starts another commit on its first change when the saved one is gone", function()
        local path, root = save_on({ "log" }, "eight")
        git(root, "commit", "-q", "--amend", "-m", "amended")
        load(path)
        assert.are.equal("amended", History.current().commits[1].subject)
        assert.are.equal("2", vim.fn.getline("."))
    end)
end)

describe("restoring a vim session over a live differ session", function()
    after_each(reset)

    for _, case in ipairs({
        { name = "diff window focused", args = {} },
        { name = "panel focused", args = {}, focus = "wincmd w" },
        { name = "another tab focused", args = {}, focus = "tabfirst" },
        { name = "history", args = { "log" } },
    }) do
        local function open()
            dispatch(case.args)
            vim.cmd(case.focus or "")
        end

        it("loads every tab of a session with a diff: " .. case.name, function()
            local root = enter(feature_repo(), "c.txt")
            vim.cmd("tabnew b.txt")
            dispatch({})
            vim.cmd("tabfirst")
            local path = save()
            enter(root, "a.txt")
            open()
            load(path)
            assert.are.same({ "c.txt", "b.txt", "b.txt panel" }, tabs())
            assert.are.equal(1, vim.fn.tabpagenr())
            assert.are.same({}, hidden_buffers())
        end)

        it("loads every tab of a session without differ: " .. case.name, function()
            local root = enter(feature_repo(), "c.txt")
            vim.cmd("tabnew b.txt | tabfirst")
            local path = save()
            enter(root, "a.txt")
            open()
            load(path)
            assert.are.same({ "c.txt", "b.txt" }, tabs())
            assert.are.equal(1, vim.fn.tabpagenr())
            assert.are.same({}, hidden_buffers())
        end)
    end

    it("loads every tab: merge tool", function()
        local root = enter(merging_repo(), "c.txt")
        vim.cmd("tabnew b.txt | tabfirst")
        local path = save()
        enter(root, "c.txt")
        dispatch({ "mergetool" })
        load(path)
        assert.are.same({ "c.txt", "b.txt" }, tabs())
        assert.are.equal(1, vim.fn.tabpagenr())
    end)
end)

describe("restoring a vim session with a pull request", function()
    local WAITING = "acme/widget#7 isn't loaded yet"

    local real_request = sidecar.request
    local errors ---@type table<string, table>  -- method -> the error it answers with
    local calls ---@type table<string, integer>  -- method -> how often it was asked
    local files ---@type table[]  -- the PR's files
    local held ---@type function[]|nil  -- get_pr answers, kept back while this is a table

    before_each(function()
        errors, calls, held = {}, {}, nil
        files = {}
        for i, path in ipairs({ "x.txt", "y.txt" }) do
            files[i] = { path = path, status = "modified", viewed_state = "UNVIEWED" }
        end
        local results = {
            get_pr = {
                title = "widget",
                base_sha = "aaa1111",
                head_sha = "bbb2222",
                state = "open",
                files = files,
            },
            get_file_versions = {
                base = { content = "one\ntwo\n" },
                head = { content = "one\n2\n" },
            },
        }
        sidecar.request = function(method, _params, cb)
            calls[method] = (calls[method] or 0) + 1
            local function answer()
                if errors[method] then
                    return cb(errors[method])
                end
                cb(nil, results[method] or {})
            end
            if held and method == "get_pr" then
                held[#held + 1] = answer
                return
            end
            vim.schedule(answer)
        end
    end)

    after_each(function()
        reset()
        sidecar.request = real_request
    end)

    local function release()
        local answers = held or {}
        held = {}
        for _, answer in ipairs(answers) do
            answer()
        end
        settle()
    end

    local function open_pr(land)
        pr.open({ number = 7, coords = { owner = "acme", repo = "widget" }, land = land })
        settle()
    end

    -- save a.txt, the PR and c.txt in a tab each, with tab `focus` current. the files
    -- are left on the first line of y.txt, the second one, above its change
    local function save_pr(land, focus)
        enter(feature_repo(), "a.txt")
        vim.cmd("tabnew c.txt | tabfirst")
        open_pr(land)
        if land == "files" then
            Panel.current():goto_path("y.txt", true)
            settle()
            vim.fn.cursor(1, 1)
        end
        vim.cmd("tabnext " .. focus)
        local path = save()
        calls = {}
        return path
    end

    it("reopens the overview in place", function()
        load(save_pr("overview", 2))
        assert.are.same({ "a.txt", "overview", "c.txt" }, tabs())
        assert.are.equal(2, vim.fn.tabpagenr())
        assert.are.equal(7, pr.current_session().pr.number)
        assert.are.same({}, _G.notifs)
    end)

    it("reopens the files on the selected one and its line, leaving reviews alone", function()
        load(save_pr("files", 2))
        assert.are.same({ "a.txt", "panel y.txt", "c.txt" }, tabs())
        assert.are.equal("one", vim.fn.getline("."))
        assert.is_nil(calls.start_review)
        assert.is_nil(calls.submit_review)
    end)

    it("starts another file on its first change when the saved one is gone", function()
        local path = save_pr("files", 2)
        table.remove(files, 2)
        load(path)
        assert.are.same({ "a.txt", "panel x.txt", "c.txt" }, tabs())
        assert.are.equal("two", vim.fn.getline("."))
    end)

    it("fetches nothing until its tab is entered", function()
        load(save_pr("files", 1))
        assert.are.same({}, calls)
        assert.are.equal(1, vim.fn.tabpagenr())
        assert.are.equal(WAITING, text_in(2))

        vim.cmd("tabnext 2")
        settle()
        assert.are.same({ "a.txt", "panel y.txt", "c.txt" }, tabs())
        assert.are.equal(2, vim.fn.tabpagenr())
    end)

    it("drops an answer that lands after its tab is left, and fetches on return", function()
        local path = save_pr("overview", 2)
        held = {}
        load(path)
        vim.cmd("tabnext 1")
        release()
        assert.are.same({ "a.txt", "", "c.txt" }, tabs())
        assert.are.equal(1, vim.fn.tabpagenr())
        assert.are.equal(WAITING, text_in(2))

        vim.cmd("tabnext 2")
        release()
        assert.are.same({ "a.txt", "overview", "c.txt" }, tabs())
        assert.are.equal(2, calls.get_pr)
    end)

    it("opens where its tab was moved to while loading", function()
        local path = save_pr("overview", 2)
        held = {}
        load(path)
        vim.cmd("tabmove $")
        release()
        assert.are.same({ "a.txt", "c.txt", "overview" }, tabs())
    end)

    it("stays closed when its tab is closed while loading", function()
        local path = save_pr("overview", 2)
        held = {}
        load(path)
        vim.cmd("tabclose")
        release()
        assert.are.same({ "a.txt", "c.txt" }, tabs())
    end)

    it("keeps a file split into its tab while loading", function()
        local path = save_pr("overview", 2)
        held = {}
        load(path)
        vim.cmd("vsplit b.txt")
        release()
        assert.are.same({ "a.txt", "b.txt", "overview", "c.txt" }, tabs())
    end)

    it("shows why it couldn't reopen, once", function()
        local path = save_pr("files", 2)
        errors.get_pr = { code = "internal", message = "sidecar unavailable\nlog line" }
        load(path)
        vim.cmd("tabnext 1 | tabnext 2")
        settle()
        assert.are.equal(3, #tabs())
        assert.are.equal("couldn't reopen acme/widget#7: sidecar unavailable", text_in(2))
        assert.are.equal(1, calls.get_pr)
        assert.are.same({}, _G.notifs)
    end)

    it("reopens beside a local diff", function()
        enter(feature_repo(), "a.txt")
        open_pr("overview")
        vim.cmd("tabfirst")
        dispatch({})
        load(save())
        vim.cmd("tablast")
        settle()
        assert.are.same({ "a.txt", "a.txt panel", "overview" }, tabs())
    end)

    it("opens on the overview over a live local diff, then once on the saved line", function()
        load(save_pr("files", 1))
        dispatch({})
        vim.cmd("tabnext 3")
        settle()
        assert.are.same({ "a.txt", "a.txt panel", "overview", "c.txt" }, tabs())

        pr.view()
        settle()
        assert.are.equal("panel y.txt", tabs()[3])
        assert.are.equal("one", vim.fn.getline("."))

        pr.current_session().panel:goto_path("x.txt", true)
        pr.current_session().panel:goto_path("y.txt", true)
        settle()
        assert.are.equal("two", vim.fn.getline("."))
    end)

    it("keeps the line through saves made on the overview", function()
        load(save_pr("files", 2))
        pr.overview()
        settle()
        load(save())
        load(save())
        assert.are.same({ "a.txt", "overview", "c.txt" }, tabs())
        pr.view()
        settle()
        assert.are.equal("panel y.txt", tabs()[2])
        assert.are.equal("one", vim.fn.getline("."))
    end)

    it("gives way to a pull request opened by hand", function()
        load(save_pr("overview", 1))
        open_pr("files")
        assert.are.same({ "a.txt", "panel x.txt", "c.txt" }, tabs())
    end)

    for _, case in ipairs({
        { name = "waiting", focus = 1 },
        { name = "loading", focus = 2, held = {} },
        { name = "failed", focus = 2, err = { code = "network", message = "offline" } },
    }) do
        it("is saved again as the same pull request: " .. case.name, function()
            local path = save_pr("files", case.focus)
            held, errors.get_pr = case.held, case.err
            load(path)
            vim.cmd("mksession! " .. path)
            clear()
            held, errors.get_pr = nil, nil
            load(path)
            vim.cmd("tabnext 2")
            settle()
            assert.are.same({ "a.txt", "panel y.txt", "c.txt" }, tabs())
            assert.are.equal("one", vim.fn.getline("."))
        end)
    end

    for focus, name in ipairs({ "waiting", "loading" }) do
        it("is dropped when another session loads: " .. name, function()
            enter(feature_repo(), "c.txt")
            vim.cmd("tabnew b.txt")
            local plain = save()
            local path = save_pr("overview", focus)
            held = {}
            load(path)
            load(plain)
            release()
            assert.are.same({ "c.txt", "b.txt" }, tabs())
        end)
    end
end)

describe("nvim -S", function()
    local chan
    after_each(function()
        vim.fn.jobstop(chan)
        reset()
    end)

    -- load `path` in a new nvim, returning its api
    local function start(path, ...)
        local cmd = { vim.v.progpath, "--clean", "-n", "--embed", "--headless", ... }
        chan = vim.fn.jobstart(vim.list_extend(cmd, { "-S", path }), { rpc = true })
        local api = setmetatable({}, {
            __index = function(_, name)
                return function(...)
                    return vim.rpcrequest(chan, name, ...)
                end
            end,
        })
        assert.is_true(vim.wait(5000, function()
            return api.nvim_get_vvar("vim_did_enter") == 1
        end))
        return api
    end

    it("reopens a diff", function()
        enter(feature_repo(), "a.txt")
        dispatch({})
        Panel.current():goto_path("b.txt", true)
        local api = start(save(), "--cmd", "set rtp^=" .. vim.fn.fnameescape(saved_cwd))
        assert.are.same({ "a.txt", "b.txt panel" }, tabs(api))
        assert.are.equal("", api.nvim_get_vvar("errmsg"))
    end)

    it("loads the other tabs without differ installed", function()
        enter(feature_repo(), "a.txt")
        dispatch({})
        vim.cmd("tabfirst")
        local api = start(save())
        assert.are.equal(2, #tabs(api))
        assert.are.equal("a.txt", tabs(api)[1])
        assert.are.equal("", api.nvim_get_vvar("errmsg"))
    end)
end)
