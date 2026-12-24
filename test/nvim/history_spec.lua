-- runs under headless nvim against a throwaway git repo: exercises single-file
-- history end-to-end: the log walk, the history panel driving one View per
-- commit (commit vs its parent), commit stepping, the root-commit add edge, and
-- session teardown
local git_src = require("differ.git")
local History = require("differ.history")

local function git(cwd, ...)
    local args =
        { "git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "init.defaultBranch=main" }
    vim.list_extend(args, { ... })
    local res = vim.system(args, { cwd = cwd, text = true }):wait()
    assert(
        res.code == 0,
        "git failed: " .. table.concat({ ... }, " ") .. "\n" .. (res.stderr or "")
    )
    return res.stdout
end

local function write(path, content)
    local fd = assert(io.open(path, "wb"))
    fd:write(content)
    fd:close()
end

local V1 = "local x = 1\nreturn x\n"
local V2 = "local x = 2\nreturn x\n"
local V3 = "local x = 3\nreturn x\n"

-- a repo with three commits to a.lua (V1 -> V2 -> V3), each its own commit
local function repo_with_history()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git(root, "init", "-q")
    write(root .. "/a.lua", V1)
    git(root, "add", "a.lua")
    git(root, "commit", "-q", "-m", "v1: seed")
    write(root .. "/a.lua", V2)
    git(root, "commit", "-q", "-am", "v2: bump to 2")
    write(root .. "/a.lua", V3)
    git(root, "commit", "-q", "-am", "v3: bump to 3")
    return root
end

-- a repo whose newest commit changes two well-separated lines (2 and 9), so the
-- origin-line landing is distinguishable from the first hunk
local function repo_two_hunks()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git(root, "init", "-q")
    write(root .. "/a.lua", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
    git(root, "add", "a.lua")
    git(root, "commit", "-q", "-m", "seed")
    write(root .. "/a.lua", "1\n2x\n3\n4\n5\n6\n7\n8\n9x\n10\n")
    git(root, "commit", "-q", "-am", "two edits")
    return root
end

-- the History panel returns focus to the diff by default, so the View lives in the
-- origin window (View.current keys off the focused buffer)
local function view_in_origin(h)
    vim.api.nvim_set_current_win(h.origin_win)
    return require("differ.view").current()
end

-- fire a buffer's ]c / [c keymap by lhs, so the test exercises the real bound
-- callback (and its opts.fallback), not a hand-rolled call to View:goto_hunk
local function goto_hunk(bufnr, lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
        if m.lhs == lhs and m.callback then
            return m.callback()
        end
    end
    error("no " .. lhs .. " keymap bound on buffer " .. bufnr)
end

describe("git.log_commits", function()
    it("lists a file's commits newest first with parsed fields", function()
        local root = repo_with_history()
        local commits = git_src.log_commits(root, { path = "a.lua" })
        assert.are.equal(3, #commits)
        assert.are.equal("v3: bump to 3", commits[1].subject)
        assert.are.equal("v2: bump to 2", commits[2].subject)
        assert.are.equal("v1: seed", commits[3].subject)
        assert.are.equal(40, #commits[1].sha)
        assert.is_number(commits[1].epoch)
        assert.is_true(commits[1].epoch > 0)
        assert.are.equal("t", commits[1].author) -- the test git identity
        assert.are.equal(1, commits[1].additions) -- v3 changes one line
        assert.are.equal(1, commits[1].deletions)
        assert.are.equal(2, commits[3].additions) -- the root commit adds the whole file
        assert.are.equal(0, commits[3].deletions)
    end)

    it("returns an empty list for a path with no history", function()
        local root = repo_with_history()
        assert.are.same({}, git_src.log_commits(root, { path = "nope.lua" }))
    end)
end)

describe("git.commit_details", function()
    -- an empty commit authored in `date`'s timezone
    local function commit_at(root, date, message)
        git(root, "commit", "-q", "--allow-empty", "--date=" .. date, "-m", message)
    end

    it("reads the author, email, date and whole message", function()
        local root = repo_with_history()
        commit_at(root, "2026-12-03T02:42:20+0900", "subject\n\nfirst\n\nsecond")
        local parent = git(root, "rev-parse", "--short", "HEAD~1"):gsub("%s+$", "")
        assert.are.same({
            author = "t",
            email = "t@t",
            date = "Thu 3 Dec 2026 02:42:20 +0900",
            parents = { parent },
            message = "subject\n\nfirst\n\nsecond",
        }, git_src.commit_details(root, "HEAD"))
    end)

    it("ignores the user's log.date and log.showSignature", function()
        local root = repo_with_history()
        commit_at(root, "2026-12-23T22:42:20-0500", "s")
        git(root, "config", "log.date", "relative")
        git(root, "config", "log.showSignature", "true")
        local details = assert(git_src.commit_details(root, "HEAD"))
        assert.are.equal("Wed 23 Dec 2026 22:42:20 -0500", details.date)
        assert.are.equal("t", details.author)
    end)

    it("lists a merge's parents, first parent first", function()
        local root = repo_with_history()
        git(root, "checkout", "-q", "-b", "side", "HEAD~1")
        commit_at(root, "2026-12-23T22:42:20+0000", "side")
        git(root, "checkout", "-q", "main")
        git(root, "merge", "-q", "--no-ff", "-m", "merge side", "side")
        local parents = vim.split(vim.trim(git(root, "show", "-s", "--format=%p")), " ")
        assert.are.equal(2, #parents)
        assert.are.same(parents, git_src.commit_details(root, "HEAD").parents)
    end)
end)

describe(":Differ log (single-file history)", function()
    it("opens the history panel and the newest commit's diff", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")

        git_src.history({})
        local h = History.current()
        assert.is_not_nil(h)
        assert.is_true(h:is_open())
        -- one row per commit, header lines first
        assert.are.equal(3, #h.commits)
        -- newest commit selected: V2 (its parent) vs V3
        local v = view_in_origin(h)
        assert.are.equal("a.lua", v.model.path)
        assert.are.equal(V2, v.model.old_text)
        assert.are.equal(V3, v.model.new_text)
        h:close()
    end)

    it("renders each row with sha, date, diffstat, author and subject", function()
        -- the default bottom strip is wide, so the whole row fits on one line
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        local row = h.lines[3] -- first commit row (after the 2-line header)
        assert.is_truthy(row:find(h.commits[1].short, 1, true)) -- short sha
        assert.is_truthy(row:find("%d%d%d%d%-%d%d%-%d%d")) -- absolute date by default
        assert.is_truthy(row:find("+1 -1", 1, true)) -- this commit's diffstat
        assert.is_truthy(row:find("t", 1, true)) -- author
        assert.is_truthy(row:find("v3: bump to 3", 1, true)) -- subject
        h:close()
    end)

    it("splits each commit across two lines on a narrow left/right panel", function()
        -- a vertical panel is too narrow for the full row: the metadata grid sits on
        -- line 1, the subject on the continuation line (untruncated, clipped by the win)
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({ position = "right" })
        local h = History.current()
        local meta = h.lines[3] -- metadata line (after the 2-line header)
        assert.is_truthy(meta:find(h.commits[1].short, 1, true)) -- short sha
        assert.is_truthy(meta:find("+1 -1", 1, true)) -- this commit's diffstat
        assert.is_falsy(meta:find("v3: bump to 3", 1, true)) -- subject is NOT on line 1
        assert.is_truthy(h.lines[4]:find("v3: bump to 3", 1, true)) -- subject on line 2
        h:close()
    end)

    it("floats the full commit message (subject + body) on demand", function()
        local root = repo_with_history()
        -- give the newest commit a body so the float has more than the subject
        write(root .. "/a.lua", "local x = 4\nreturn x\n")
        git(root, "commit", "-q", "-am", "v4: subject line\n\na body paragraph explaining why")
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        h:_move_cursor(h:_commit_line(1)) -- cursor on the newest commit
        h:show_details()
        -- the details float is the current window; its buffer holds subject + body
        local buf = vim.api.nvim_win_get_buf(0)
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("v4: subject line", 1, true))
        assert.is_truthy(text:find("a body paragraph explaining why", 1, true))
        vim.api.nvim_win_close(0, true)
        h:close()
    end)

    it("lists every file of a commit, leaving the rows one per commit", function()
        local root = repo_with_history()
        write(root .. "/a.lua", V1)
        write(root .. "/b.lua", "b\n")
        git(root, "add", "a.lua", "b.lua")
        git(root, "commit", "-q", "-m", "v4: two files")
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        local paths = vim.tbl_map(function(e)
            return e.status .. " " .. e.path
        end, h:_files(1))
        h:render()
        local rows = #h.lines
        h:close()
        assert.are.same({ "M a.lua", "A b.lua" }, paths)
        assert.are.equal(2 + 4, rows)
    end)

    it("reports a file listing that failed and reads it again next time", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        _G.notifs = {}
        local listing = function(args)
            return vim.tbl_contains(args, "--name-status")
        end
        local failed
        require("test.nvim.git.helpers").failing_git(listing, "fatal: stub", function()
            failed = h:_files(1)
        end)
        local last = _G.notifs[#_G.notifs]
        local reread = h:_files(1)
        h:close()
        assert.are.same({}, failed)
        assert.is_truthy(last.msg:find("couldn't list [%x]+'s files: fatal: stub"))
        assert.are.equal(vim.log.levels.ERROR, last.level)
        assert.are.equal(1, #reread)
    end)

    it("falls back to the subject when the details can't be read", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        h:_move_cursor(h:_commit_line(1))
        vim.api.nvim_set_current_win(h.winid)
        local show = function(args)
            return vim.tbl_contains(args, "show")
        end
        require("test.nvim.git.helpers").failing_git(show, "fatal: stub", function()
            h:show_details()
        end)
        local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
        vim.api.nvim_win_close(0, true)
        h:close()
        assert.is_truthy(text:find("v3: bump to 3", 1, true))
    end)

    it("keeps ]c / [c within the commit (no crossing into the adjacent commit)", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        local v = view_in_origin(h)
        local diff_buf = v.columns[1].bufnr
        -- park exactly on the commit's only hunk so ]c / [c hit the boundary on the
        -- very first press, regardless of where the origin buffer's cursor started
        local hunk_start = require("differ.nav").next_hunk(v.columns[1].map, 0)
        vim.api.nvim_win_set_cursor(h.origin_win, { hunk_start, 0 })

        -- the newest commit's diff is a single hunk; stepping past it must NOT flow into
        -- the next/previous commit (that's ]f/[f) — the selected commit stays put
        _G.notifs = {}
        goto_hunk(diff_buf, "]c")
        assert.are.equal(1, h.index)
        assert.are.equal("differ: no more hunks in this commit", _G.notifs[1].msg)
        _G.notifs = {}
        goto_hunk(diff_buf, "[c")
        assert.are.equal(1, h.index)
        assert.are.equal("differ: no previous hunks in this commit", _G.notifs[1].msg)
        h:close()
    end)

    it("renders relative dates when configured, and toggles live", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        require("differ").setup({ relative_dates = true })
        git_src.history({})
        local h = History.current()
        assert.is_truthy(h.lines[3]:find("ago", 1, true)) -- relative by config
        assert.is_falsy(h.lines[3]:find("%d%d%d%d%-%d%d%-%d%d")) -- not absolute

        h:toggle_relative_dates()
        assert.is_truthy(h.lines[3]:find("%d%d%d%d%-%d%d%-%d%d")) -- back to absolute
        h:close()
        require("differ").setup({}) -- restore defaults for the rest of the suite
    end)

    it("opens the newest commit's diff at the origin line, not the first hunk", function()
        local root = repo_two_hunks()
        vim.cmd.edit(root .. "/a.lua")
        vim.api.nvim_win_set_cursor(0, { 9, 0 }) -- park on the lower change

        git_src.history({})
        local h = History.current()
        local v = view_in_origin(h)
        local col = v.columns[1]
        local cur = vim.api.nvim_win_get_cursor(h.origin_win)[1]
        assert.are.equal(col.map.from_new[9], cur) -- held line 9's row, not the line-2 hunk
        assert.is_not_nil(col.map.lines[cur].hunk) -- and it's a real changed line
        h:close()
    end)

    it(
        "holds the origin line only on the first commit; later steps land on the first hunk",
        function()
            local root = repo_two_hunks()
            vim.cmd.edit(root .. "/a.lua")
            vim.api.nvim_win_set_cursor(0, { 9, 0 })

            git_src.history({})
            local h = History.current()
            h:step("next") -- step to an older commit
            local v = view_in_origin(h)
            local col = v.columns[1]
            local cur = vim.api.nvim_win_get_cursor(h.origin_win)[1]
            assert.are.equal(v:_first_review_line(), cur) -- first hunk, origin not re-applied
            h:close()
        end
    )

    it("ignores the origin line for `:Differ log <other-file>`", function()
        local root = repo_two_hunks()
        write(root .. "/b.lua", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
        git(root, "add", "b.lua")
        git(root, "commit", "-q", "-m", "add b")
        write(root .. "/b.lua", "1\n2\n3\n4\n5\n6\n7\n8\n9x\n10\n")
        git(root, "commit", "-q", "-am", "edit b line 9")
        vim.cmd.edit(root .. "/a.lua") -- sitting in a.lua, cursor at line 1
        vim.api.nvim_win_set_cursor(0, { 9, 0 })

        git_src.history({ path = root .. "/b.lua" }) -- history for a different file
        local h = History.current()
        local v = view_in_origin(h)
        local col = v.columns[1]
        local cur = vim.api.nvim_win_get_cursor(h.origin_win)[1]
        assert.are.equal(v:_first_review_line(), cur) -- first hunk, origin ignored
        h:close()
    end)

    it("steps to an older commit and re-sources the same view in place", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        local diff_buf = vim.api.nvim_win_get_buf(h.origin_win)

        h:step("next") -- next = older: v2 (parent v1) vs v2
        local v = view_in_origin(h)
        assert.are.equal(V1, v.model.old_text)
        assert.are.equal(V2, v.model.new_text)
        -- same window + buffer: re-sourced, not a new view
        assert.are.equal(diff_buf, vim.api.nvim_win_get_buf(h.origin_win))
        h:close()
    end)

    it("renders the root commit as a pure add (no parent)", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        h:step("next") -- v2
        h:step("next") -- v1, the root commit
        local v = view_in_origin(h)
        assert.are.equal("", v.model.old_text) -- parent doesn't resolve -> empty old side
        assert.are.equal(V1, v.model.new_text)
        h:close()
    end)

    it("opens the root commit with no error when the object reader can't answer", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        local cat_file = require("differ.git.cat_file")
        local read = cat_file.read
        cat_file.read = function()
            return false
        end
        _G.notifs = {}
        local ok, err = pcall(function()
            git_src.history({})
            local h = History.current()
            h:step("next")
            h:step("next") -- v1, the root commit
            local v = view_in_origin(h)
            assert.are.equal("", v.model.old_text)
            assert.are.equal(V1, v.model.new_text)
            assert.is_nil(v.model.notice)
            h:close()
        end)
        cat_file.read = read
        assert(ok, err)
        assert.are.same({}, _G.notifs)
    end)

    it("clamps stepping at the ends of the history", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        assert.are.equal(1, h.index)
        h:step("prev") -- already newest; clamped
        assert.are.equal(1, h.index)
        h:step("next")
        h:step("next")
        h:step("next") -- only three commits; clamped at the oldest
        assert.are.equal(3, h.index)
        h:close()
    end)

    it("steps commits via ]f / [f from inside the diff window", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        local v = view_in_origin(h)
        assert.are.equal(V3, v.model.new_text) -- newest

        v:step_file("next") -- no file panel open -> drives the history walk
        assert.are.equal(h.origin_win, vim.api.nvim_get_current_win()) -- focus kept in the diff
        assert.are.equal(2, h.index)
        assert.are.equal(V2, require("differ.view").current().model.new_text)
        h:close()
    end)

    it("targets an explicit path argument", function()
        local root = repo_with_history()
        write(root .. "/b.lua", "first\n")
        git(root, "add", "b.lua")
        git(root, "commit", "-q", "-m", "add b")
        vim.cmd.edit(root .. "/a.lua") -- editing a.lua, but ask for b.lua's history

        git_src.history({ path = root .. "/b.lua" })
        local h = History.current()
        assert.are.equal(1, #h.commits)
        assert.are.equal("add b", h.commits[1].subject)
        h:close()
    end)

    it("supersedes a live session when reinvoked, tearing down the previous driven view", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h1 = History.current()
        local v1 = view_in_origin(h1)
        assert.is_true(v1:is_open())

        git_src.history({}) -- reinvoke: closes the old session and opens a fresh one
        local h2 = History.current()
        assert.is_not_nil(h2)
        assert.are_not.equal(h1, h2)
        assert.is_false(v1:is_open())
        assert.is_true(view_in_origin(h2):is_open())
        h2:close()
    end)

    -- history reads git's objects, so a worktree file that can't be read still has one
    describe("on a file that can't be read", function()
        local function locked(abs, fn)
            vim.fn.setfperm(abs, "---------")
            local ok, err = pcall(fn)
            vim.fn.setfperm(abs, "rw-r--r--")
            assert(ok, err)
        end
        local function assert_file_history()
            local h = History.current()
            assert.is_not_nil(h)
            assert.are.equal("file", h.mode) -- not range history
            assert.are.equal(3, #h.commits)
            local v = view_in_origin(h)
            assert.are.equal("a.lua", v.model.path)
            assert.are.equal(V2, v.model.old_text)
            assert.are.equal(V3, v.model.new_text)
            h:close()
        end

        it("`:Differ log <file>` opens that file's history", function()
            local root = repo_with_history()
            vim.cmd.enew()
            locked(root .. "/a.lua", function()
                require("differ.command").log(root .. "/a.lua")
            end)
            assert_file_history()
        end)

        it("bare `:Differ log` opens the current buffer's history", function()
            local root = repo_with_history()
            vim.cmd.edit(root .. "/a.lua")
            locked(root .. "/a.lua", function()
                require("differ.command").log("")
            end)
            assert_file_history()
        end)
    end)
end)

-- the history panel window's position relative to the origin window it split from
local function geom(h)
    local prow, pcol = unpack(vim.api.nvim_win_get_position(h.winid))
    local orow, ocol = unpack(vim.api.nvim_win_get_position(h.origin_win))
    return { prow = prow, pcol = pcol, orow = orow, ocol = ocol }
end

-- per position: which fixed-size flag the split carries, and which edge the panel
-- sits on (left/right compare columns, top/bottom compare rows against the origin)
local PLACEMENT = {
    left = {
        axis = "winfixwidth",
        cmp = function(g)
            return g.pcol < g.ocol
        end,
    },
    right = {
        axis = "winfixwidth",
        cmp = function(g)
            return g.pcol > g.ocol
        end,
    },
    top = {
        axis = "winfixheight",
        cmp = function(g)
            return g.prow < g.orow
        end,
    },
    bottom = {
        axis = "winfixheight",
        cmp = function(g)
            return g.prow > g.orow
        end,
    },
}

describe("history runtime position", function()
    for _, pos in ipairs({ "left", "right", "top", "bottom" }) do
        it("opens on the " .. pos .. " edge via cfg.history.position", function()
            local root = repo_with_history()
            require("differ").setup({ history = { position = pos } })
            vim.cmd.edit(root .. "/a.lua")

            git_src.history({})
            local h = History.current()
            assert.are.equal(pos, h.position)
            local spec = PLACEMENT[pos]
            assert.is_true(vim.wo[h.winid][spec.axis])
            assert.is_true(spec.cmp(geom(h)), "wrong edge for " .. pos)
            h:close()
            require("differ").setup({}) -- restore defaults for the rest of the suite
        end)
    end

    it("clears a global statuscolumn on the history window", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        local saved = vim.go.statuscolumn
        vim.o.statuscolumn = "%l "
        git_src.history({})
        local h = History.current()
        local got = vim.wo[h.winid].statuscolumn
        h:close()
        vim.o.statuscolumn = saved
        assert.are.equal("", got)
    end)

    it("re-positions live through every edge, keeping one panel + buffer", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        local buf, win = h.bufnr, h.winid
        for _, pos in ipairs({ "left", "top", "right", "bottom" }) do
            h:set_position(pos)
            local spec = PLACEMENT[pos]
            assert.is_true(h:is_open(), pos)
            assert.are.equal(buf, h.bufnr) -- same buffer, just re-windowed
            assert.is_false(win == h.winid) -- new window each move
            assert.is_true(vim.wo[h.winid][spec.axis])
            assert.is_true(spec.cmp(geom(h)), "wrong edge for " .. pos)
            win = h.winid
        end
        h:close()
    end)

    it("set_position is a safe no-op when the panel isn't open", function()
        local h = History.new({ commits = {}, path = "x", on_select = function() end })
        assert.is_false(h:is_open())
        h:set_position("left")
        assert.are.equal("left", h.position) -- still recorded
        assert.is_false(h:is_open()) -- no window opened, no throw
    end)
end)

describe("history origin window", function()
    after_each(function()
        vim.cmd("silent! tabonly")
        vim.cmd("silent! only")
    end)

    -- an opened history panel over `origin`, without loading any commit
    local function history()
        vim.cmd("silent! only")
        local h = History.new({ commits = {}, path = "x", on_select = function() end })
        h.origin_win = vim.api.nvim_get_current_win()
        h:_open_window()
        return h
    end

    local function lone_history()
        local h = history()
        vim.api.nvim_win_close(h.origin_win, true)
        return h
    end

    local function assert_split_beside(h, win)
        assert.are.equal("", vim.fn.win_gettype(win))
        assert.are.equal(vim.api.nvim_win_get_tabpage(h.winid), vim.api.nvim_win_get_tabpage(win))
        assert.are_not.equal(h.winid, win)
    end

    it("doesn't adopt a window in another tabpage", function()
        local h = lone_history()
        vim.cmd("tabnew")
        local other = vim.api.nvim_get_current_win()
        local win = h:_ensure_origin()
        assert.are_not.equal(other, win)
        assert_split_beside(h, win)
        h:close()
    end)

    it("doesn't adopt a float", function()
        local h = lone_history()
        local float =
            require("differ.util.win").open_centred(vim.api.nvim_create_buf(false, true), 10, 3)
        local win = h:_ensure_origin()
        assert.are_not.equal(float, win)
        assert_split_beside(h, win)
        h:close()
    end)

    it("replaces a stored origin that became a float", function()
        local h = history()
        local origin = h.origin_win
        vim.api.nvim_win_set_config(
            origin,
            { relative = "editor", row = 1, col = 1, width = 10, height = 3 }
        )
        local win = h:_ensure_origin()
        assert.are_not.equal(origin, win)
        assert_split_beside(h, win)
        h:close()
    end)

    it("replaces a stored origin that moved to another tabpage", function()
        local h = history()
        local origin = h.origin_win
        vim.api.nvim_set_current_win(origin)
        vim.cmd("wincmd T")
        local win = h:_ensure_origin()
        assert.are_not.equal(origin, win)
        assert_split_beside(h, win)
        h:close()
    end)
end)

describe("history details float", function()
    local columns, lines = vim.o.columns, vim.o.lines
    after_each(function()
        vim.o.columns, vim.o.lines = columns, lines
    end)

    -- the float over the newest commit of `root`
    local function open_details(root)
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        vim.api.nvim_set_current_win(h.winid)
        h:_move_cursor(h:_commit_line(1))
        h:show_details()
        return vim.api.nvim_get_current_win(), h
    end

    local function commit_with(message)
        local root = repo_with_history()
        write(root .. "/a.lua", "local x = 4\nreturn x\n")
        git(root, "commit", "-q", "-am", message)
        return root
    end

    -- the float's border box lies inside the editor, above the cmdline
    local function assert_on_screen(win)
        local config = vim.api.nvim_win_get_config(win)
        assert.is_true(config.row >= 0 and config.col >= 0)
        assert.is_true(config.row + config.height + 2 <= vim.o.lines - vim.o.cmdheight)
        assert.is_true(config.col + config.width + 2 <= vim.o.columns)
    end

    -- as many rows above the float as between it and the cmdline, an odd one going below
    local function assert_centred(config)
        local below = vim.o.lines - vim.o.cmdheight - (config.row + config.height + 2)
        assert.is_true(below - config.row == 0 or below - config.row == 1)
    end

    it("shows the header, message and stat, coloured, as tall as its text", function()
        local root = commit_with("subject\n\nbody")
        local sha = vim.trim(git(root, "rev-parse", "HEAD"))
        local win, h = open_details(root)
        local buf = vim.api.nvim_win_get_buf(win)
        local text = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local config = vim.api.nvim_win_get_config(win)
        local marks = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })
        assert_on_screen(win)
        h:close()
        assert.are.equal(" commit " .. sha:sub(1, 7) .. " ", config.title[1][1])
        assert.are.same({ " subject", "", " t <t@t>" }, vim.list_slice(text, 1, 3))
        assert.are.equal(" " .. sha, text[5])
        assert.are.same(
            { "", " body", "", " 1 file changed, +1 -1", " M a.lua  +1 -1" },
            vim.list_slice(text, 7)
        )
        assert.are.equal(#text, config.height)
        assert.are.equal("differHistoryHeading", marks[1][4].hl_group)
    end)

    it("wraps a line longer than the editor and shows all of it", function()
        vim.o.columns, vim.o.lines = 100, 40
        local win, h = open_details(commit_with(("word "):rep(70) .. "last"))
        assert_on_screen(win)
        local count = vim.api.nvim_buf_line_count(0)
        local height = vim.api.nvim_win_get_height(win)
        local rows = vim.api.nvim_win_text_height(win, {}).all
        h:close()
        assert.is_true(height > count)
        assert.are.equal(rows, height)
    end)

    it("doesn't wrap a multibyte line that fits by display width", function()
        vim.o.columns, vim.o.lines = 100, 40
        local win, h = open_details(commit_with(("日本"):rep(20)))
        local height = vim.api.nvim_win_get_height(win)
        local count = vim.api.nvim_buf_line_count(0)
        h:close()
        assert.are.equal(count, height)
    end)

    it("keeps its width and column whatever the commit, centred on its height", function()
        vim.o.columns, vim.o.lines = 160, 50
        local configs = {}
        for i, message in ipairs({ "s", ("word "):rep(70) .. ("\nline"):rep(90) }) do
            local win, h = open_details(commit_with(message))
            assert_on_screen(win)
            configs[i] = vim.api.nvim_win_get_config(win)
            assert_centred(configs[i])
            h:close()
        end
        local short, tall = configs[1], configs[2]
        assert.are.equal(100, short.width)
        assert.are.equal(100, tall.width)
        assert.are.equal(short.col, tall.col)
        assert.is_true(short.height < tall.height)
        assert.are.equal(0.8 * 50, tall.height + 2)
    end)

    it("takes the room a narrow editor has, and follows a resize", function()
        vim.o.columns, vim.o.lines = 60, 30
        local win, h = open_details(commit_with(("word "):rep(70)))
        assert_on_screen(win)
        local narrow = vim.api.nvim_win_get_config(win)
        assert_centred(narrow)
        vim.o.columns, vim.o.lines = 160, 50
        vim.api.nvim_exec_autocmds("VimResized", {})
        assert_on_screen(win)
        local wide = vim.api.nvim_win_get_config(win)
        assert_centred(wide)
        local rows = vim.api.nvim_win_text_height(win, {}).all
        h:close()
        assert.are.equal(60 - 2, narrow.width)
        assert.are.equal(0, narrow.col)
        assert.are.equal(100, wide.width)
        assert.are.equal((160 - 102) / 2, wide.col)
        assert.are.equal(rows, wide.height)
        assert.is_true(wide.height < narrow.height)
    end)

    it("caps a tall commit below the editor's height and scrolls to its end", function()
        vim.o.columns, vim.o.lines = 80, 20
        local win, h = open_details(commit_with("subject\n\n" .. ("line\n"):rep(60)))
        assert_on_screen(win)
        local height = vim.api.nvim_win_get_height(win)
        vim.cmd("normal! G")
        local bottom, count = vim.fn.line("w$"), vim.api.nvim_buf_line_count(0)
        h:close()
        assert.are.equal(0.8 * 20 - 2, height)
        assert.are.equal(count, bottom)
    end)

    -- the hint in the bottom border, or nil without one. CursorMoved only fires from the
    -- main loop, so it is raised by hand
    local function hint(win)
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = vim.api.nvim_win_get_buf(win) })
        local footer = vim.api.nvim_win_get_config(win).footer
        return footer and footer[1] and vim.trim(footer[1][1]) or nil
    end

    it("counts the cursor's line, only when some text is hidden", function()
        vim.o.columns, vim.o.lines = 80, 20
        local win, h = open_details(commit_with("subject\n\n" .. ("line\n"):rep(60)))
        local count = vim.api.nvim_buf_line_count(0)
        local config = vim.api.nvim_win_get_config(win)
        vim.cmd("normal! j")
        local below, topline = hint(win), vim.fn.line("w0")
        vim.cmd("normal! G")
        local last = hint(win)
        vim.o.lines = count * 2
        vim.api.nvim_exec_autocmds("VimResized", {})
        local roomy = hint(win)
        assert_on_screen(win)
        h:close()
        assert.are.equal("right", config.footer_pos)
        assert.are.equal((" 1/%d "):format(count), config.footer[1][1])
        assert.are.equal(1, topline)
        assert.are.equal(("2/%d"):format(count), below)
        assert.are.equal(("%d/%d"):format(count, count), last)
        assert.is_nil(roomy)
    end)

    it("follows a scroll while another window has the focus", function()
        vim.o.columns, vim.o.lines = 80, 20
        local win, h = open_details(commit_with("subject\n\n" .. ("line\n"):rep(60)))
        local count = vim.api.nvim_buf_line_count(0)
        vim.api.nvim_set_current_win(h.winid)
        vim.api.nvim_win_set_cursor(win, { 5, 0 })
        vim.api.nvim_exec_autocmds("WinScrolled", { pattern = tostring(win) })
        local footer = vim.api.nvim_win_get_config(win).footer
        vim.api.nvim_win_close(win, true)
        h:close()
        assert.are.equal((" 5/%d "):format(count), footer[1][1])
    end)

    it("counts a wrapped line once, taller than the float too", function()
        vim.o.columns, vim.o.lines = 40, 12
        local win, h = open_details(commit_with(("word "):rep(200) .. "last"))
        local count = vim.api.nvim_buf_line_count(0)
        local rows = vim.api.nvim_win_text_height(win, {}).all
        local message = vim.fn.search("word", "n")
        vim.api.nvim_win_set_cursor(win, { message, 0 })
        local first = hint(win)
        vim.cmd("normal! 10gj")
        local further = hint(win)
        vim.cmd("normal! j")
        local after = hint(win)
        h:close()
        assert.is_true(rows > count)
        assert.are.equal(("%d/%d"):format(message, count), first)
        assert.are.equal(first, further)
        assert.are.equal(("%d/%d"):format(message + 1, count), after)
    end)

    it("leaves no autocmds behind, however it closes", function()
        local routes = {
            q = function()
                vim.api.nvim_feedkeys("q", "x", false)
            end,
            quit = function()
                vim.cmd("quit")
            end,
            tabclose = function()
                vim.cmd("tabclose")
            end,
            edit = function()
                vim.cmd.edit(vim.fn.tempname())
            end,
        }
        for route, close in pairs(routes) do
            local win, h = open_details(repo_with_history())
            local group = "differ.history.details." .. win
            assert.are.equal(4, #vim.api.nvim_get_autocmds({ group = group }))
            close()
            vim.wait(500, function()
                return not vim.api.nvim_win_is_valid(win)
            end)
            assert.is_false(vim.api.nvim_win_is_valid(win), route)
            assert.is_false(pcall(vim.api.nvim_get_autocmds, { group = group }), route)
            if History.current() == h then
                h:close()
            end
        end
    end)

    it("closes on q and <Esc>, back to the panel", function()
        local win, h = open_details(repo_with_history())
        for _, key in ipairs({ "q", "<Esc>" }) do
            if not vim.api.nvim_win_is_valid(win) then
                h:show_details()
                win = vim.api.nvim_get_current_win()
            end
            vim.api.nvim_feedkeys(vim.keycode(key), "x", false)
            assert.is_false(vim.api.nvim_win_is_valid(win))
            assert.are.equal(h.winid, vim.api.nvim_get_current_win())
        end
        h:close()
    end)

    it("leaves the stat out when the files can't be listed", function()
        local root = commit_with("subject")
        local listing = function(args)
            return vim.tbl_contains(args, "--name-status")
        end
        local h, text
        require("test.nvim.git.helpers").failing_git(listing, "fatal: stub", function()
            _, h = open_details(root)
            text = vim.api.nvim_buf_get_lines(0, 0, -1, false)
        end)
        h:close()
        assert.are.equal(" subject", text[1])
        assert.are.equal(" HEAD -> main", text[#text])
    end)
end)

describe("history navigate-away", function()
    -- a picker / :edit swaps `elsewhere.lua` into `win_of(h)`: the session ends and the
    -- file lands in the launch tab
    local function carries_out(win_of, reposition)
        local root = repo_with_history()
        write(root .. "/elsewhere.lua", "return 99\n")
        vim.cmd.edit(root .. "/a.lua")
        local origin_tab = vim.api.nvim_get_current_tabpage()
        local ntabs = #vim.api.nvim_list_tabpages()

        git_src.history({})
        local h = History.current()
        assert.are_not.equal(origin_tab, vim.api.nvim_get_current_tabpage())
        if reposition then
            h:set_position(reposition)
        end
        local other = vim.fn.bufadd(root .. "/elsewhere.lua")
        vim.fn.bufload(other)
        vim.api.nvim_win_set_buf(win_of(h), other)
        vim.wait(500, function()
            return History.current() == nil
        end)
        assert.is_nil(History.current())
        assert.are.equal(ntabs, #vim.api.nvim_list_tabpages())
        assert.are.equal(origin_tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal("elsewhere.lua", vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t"))
    end

    -- `open(root, h)` opens elsewhere.lua (three lines) from the session tab: the session
    -- ends and the file lands focused in the launch tab on `line`, not on the line 1 the
    -- launch window last showed it on
    local function opens_out(open, line)
        local root = repo_with_history()
        write(root .. "/elsewhere.lua", "one\ntwo\nthree\n")
        vim.cmd.edit(root .. "/elsewhere.lua")
        vim.cmd.edit(root .. "/a.lua")
        local origin_tab = vim.api.nvim_get_current_tabpage()
        local ntabs = #vim.api.nvim_list_tabpages()

        git_src.history({})
        open(root, History.current())
        vim.wait(500, function()
            return History.current() == nil
        end)
        assert.is_nil(History.current())
        assert.are.equal(ntabs, #vim.api.nvim_list_tabpages())
        assert.are.equal(origin_tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal("elsewhere.lua", vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t"))
        assert.are.equal(line, vim.api.nvim_win_get_cursor(0)[1])
    end

    it("carries :split file out of the log window", function()
        opens_out(function(root, h)
            vim.api.nvim_set_current_win(h.winid)
            vim.cmd.split(root .. "/elsewhere.lua")
        end, 1)
    end)

    it("carries a quickfix <CR> out with the list reopened", function()
        opens_out(function(root, h)
            vim.api.nvim_set_current_win(h.winid)
            vim.fn.setqflist({ { filename = root .. "/elsewhere.lua", lnum = 3 } })
            vim.cmd("copen 5")
            vim.cmd('execute "normal \\<CR>"')
        end, 3)
        local qf = vim.fn.getqflist({ winid = 0 }).winid
        assert.are.equal(vim.api.nvim_get_current_tabpage(), vim.api.nvim_win_get_tabpage(qf))
        assert.are.equal(5, vim.api.nvim_win_get_height(qf))
        vim.cmd("cclose")
    end)

    it("carries the file out when navigated into the log window", function()
        carries_out(function(h)
            return h.winid
        end)
    end)

    it("carries the file out when navigated into the log window after a reposition", function()
        carries_out(function(h)
            return h.winid
        end, "left")
    end)

    it("carries the file out when navigated into the history diff window", function()
        carries_out(function(h)
            return h.origin_win
        end)
    end)

    it("carries the file out when :edit runs in the commit details float", function()
        local root = repo_with_history()
        write(root .. "/elsewhere.lua", "return 99\n")
        vim.cmd.edit(root .. "/a.lua")
        local origin_tab = vim.api.nvim_get_current_tabpage()
        local ntabs = #vim.api.nvim_list_tabpages()

        git_src.history({})
        local h = History.current()
        vim.api.nvim_set_current_win(h.winid)
        h:_move_cursor(h:_commit_line(1))
        h:show_details()
        local float = vim.api.nvim_get_current_win()
        assert.are_not.equal("", vim.api.nvim_win_get_config(float).relative)
        vim.cmd.edit(root .. "/elsewhere.lua")
        vim.wait(500, function()
            return History.current() == nil
        end)
        assert.is_nil(History.current())
        assert.is_false(vim.api.nvim_win_is_valid(float))
        assert.are.equal(ntabs, #vim.api.nvim_list_tabpages())
        assert.are.equal(origin_tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal("elsewhere.lua", vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t"))
    end)

    it("keeps the session alive across a reposition", function()
        local root = repo_with_history()
        vim.cmd.edit(root .. "/a.lua")
        git_src.history({})
        local h = History.current()
        local tab = vim.api.nvim_get_current_tabpage()
        h:set_position("top")
        vim.wait(50)
        assert.are.equal(h, History.current())
        assert.are.equal(tab, vim.api.nvim_get_current_tabpage())
        h:close()
    end)
end)
