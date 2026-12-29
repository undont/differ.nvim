-- runs under headless nvim: exercises the overview<->review navigation loop (thread
-- jump, go-to-overview, e/q round-trips) against a stubbed sidecar. same harness
-- pattern as session_spec.lua: stub differ.sidecar.request per-method, boot a real session,
-- fire buffer-local keymaps, poll observable state with vim.wait (never sleep)

require("differ").setup({})

local sidecar = require("differ.sidecar")
local pr = require("differ.pr")

---@param responses table<string, { result: any, err: table|nil }>
local function stub_sidecar(responses)
    local real = sidecar.request
    sidecar.request = function(method, _params, cb)
        local r = responses[method]
        vim.schedule(function()
            if r then
                cb(r.err, r.result)
            else
                cb(nil, {})
            end
        end)
    end
    return function()
        sidecar.request = real
    end
end

local PR = { owner = "acme", repo = "widget", number = 7 }

-- one file, one unresolved thread anchored on the changed (new-side) line 2
local THREAD_LINE = 2

---@param overrides table|nil
local function get_pr_result(overrides)
    return vim.tbl_extend("force", {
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
    }, overrides or {})
end

local function threads_result()
    return {
        {
            id = "t1",
            thread_id = "th_1",
            path = "a.txt",
            side = "RIGHT",
            line = THREAD_LINE,
            resolved = false,
            is_pending = false,
            comments = {
                {
                    id = "c1",
                    node_id = "gid1",
                    author = "reviewer",
                    body = "please fix",
                    created_at = "2026-01-01T00:00:00Z",
                },
            },
        },
    }
end

-- the standard fixture set for a session with one unresolved thread on a.txt:2
local function default_responses()
    return {
        get_pr = { result = get_pr_result() },
        get_file_versions = {
            result = { base = { content = "a\nb\nc\n" }, head = { content = "a\nB\nc\n" } },
        },
        get_threads = { result = threads_result() },
        get_timeline = {
            result = {
                comments = {
                    {
                        author = "kim",
                        body = "one\ntwo",
                        created_at = "2026-01-01T00:00:00Z",
                    },
                },
                reviews = {},
            },
        },
        get_checks = { result = { rollup = "SUCCESS", checks = {} } },
    }
end

-- fire a buffer-local keymap by its description (mergetool_spec.lua / session_spec.lua)
local function fire(buf, desc)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
        if m.desc == desc and m.callback then
            m.callback()
            return true
        end
    end
    return false
end

-- fire a buffer-local keymap by its lhs, in `mode` (default normal). the overview's
-- <CR>/e/q carry no desc, and its gp is bound in visual mode as well
---@param buf integer
---@param lhs string
---@param mode string|nil
local function fire_lhs(buf, lhs, mode)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode or "n")) do
        if m.lhs == lhs and m.callback then
            m.callback()
            return true
        end
    end
    return false
end

---@return integer  -- -1 when the buffer doesn't exist yet
local function overview_buf()
    return vim.fn.bufnr("^differ://overview$")
end

-- the overview buffer's changedtick, or -1 before it first exists. the page is a
-- single reused scratch buffer (differ.pr.overview), so a fresh render is only
-- detectable by tick, not by content: a go-hop repaints the same text
---@return integer
local function overview_tick()
    local buf = overview_buf()
    return buf ~= -1 and vim.api.nvim_buf_get_changedtick(buf) or -1
end

-- the row of the first buffer line containing `needle`, or nil
---@param buf integer
---@param needle string
---@return integer|nil
local function row_containing(buf, needle)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    for i, l in ipairs(lines) do
        if l:find(needle, 1, true) then
            return i
        end
    end
    return nil
end

-- wait for the overview buffer to (re)paint past `before`'s tick, landing the
-- thread section + header
---@param before integer
local function wait_overview(before)
    assert.is_true(vim.wait(1000, function()
        local buf = overview_buf()
        return buf ~= -1
            and vim.api.nvim_buf_get_changedtick(buf) ~= before
            and row_containing(buf, "threads:") ~= nil
    end))
end

-- land a fresh session on the overview home, waiting for the timeline + thread
-- section to finish painting
---@param responses table
---@return fun() restore
local function open_overview(responses)
    local before = overview_tick()
    local restore = stub_sidecar(responses)
    pr.show(PR, { land = "overview" })
    wait_overview(before)
    return restore
end

-- from a live overview, enter the review at the thread anchor via <CR>, waiting for
-- the diff to land and the one-shot focus to be consumed
local function enter_at_thread()
    local buf = overview_buf()
    local row = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
    assert.is_truthy(row)
    vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })
    assert.is_true(fire_lhs(buf, "<CR>"))
    assert.is_true(vim.wait(1000, function()
        local s = pr.current_session()
        return s ~= nil and s.view ~= nil and s.view:is_open() and s.pending_focus == nil
    end))
end

describe("pr overview <-> review navigation loop", function()
    after_each(function()
        if pr.current_session() then
            pr.end_session()
        end
    end)

    it("lands on the overview with the thread section and a correct header count", function()
        local restore = open_overview(default_responses())

        local buf = overview_buf()
        assert.is_truthy(row_containing(buf, "threads: 1 unresolved / 1"))
        assert.is_truthy(row_containing(buf, "commented on a.txt:" .. THREAD_LINE))
        assert.is_truthy(row_containing(buf, "unresolved"))

        restore()
    end)

    it("the overview page follows the cursorline setting", function()
        local had_cursorline = vim.go.cursorline

        vim.o.cursorline = true
        local restore = open_overview(default_responses())
        local win = pr.current_session().overview_win
        assert.is_true(vim.api.nvim_get_option_value("cursorline", { scope = "local", win = win }))
        pr.end_session()
        restore()

        vim.o.cursorline = false
        restore = open_overview(default_responses())
        win = pr.current_session().overview_win
        assert.is_false(vim.api.nvim_get_option_value("cursorline", { scope = "local", win = win }))
        restore()

        vim.o.cursorline = had_cursorline
    end)

    it("the overview page clears a global statuscolumn", function()
        local saved = vim.go.statuscolumn
        vim.o.statuscolumn = "%l "
        local restore = open_overview(default_responses())
        local got = vim.wo[pr.current_session().overview_win].statuscolumn
        vim.o.statuscolumn = saved
        restore()
        assert.are.equal("", got)
    end)

    it("<CR> on a thread row enters the review with the cursor on the anchored diff row", function()
        local restore = open_overview(default_responses())

        enter_at_thread()

        local s = pr.current_session()
        local col = s.view:column_for("new")
        local want = col.map.from_new[THREAD_LINE]
        assert.is_truthy(want)
        assert.are.equal(want, vim.api.nvim_win_get_cursor(col.winid)[1])

        restore()
    end)

    it("e on a thread row enters the review at that thread's anchored diff row", function()
        local restore = open_overview(default_responses())

        local buf = overview_buf()
        local row = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
        assert.is_truthy(row)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })
        assert.is_true(fire_lhs(buf, "e"))
        assert.is_true(vim.wait(1000, function()
            local s = pr.current_session()
            return s ~= nil and s.view ~= nil and s.view:is_open() and s.pending_focus == nil
        end))

        local s = pr.current_session()
        local col = s.view:column_for("new")
        assert.are.equal(col.map.from_new[THREAD_LINE], vim.api.nvim_win_get_cursor(col.winid)[1])

        restore()
    end)

    it("go from the diff lands back on the overview, session alive, panel closed", function()
        local restore = open_overview(default_responses())
        enter_at_thread()

        local s = pr.current_session()
        local diff_buf = s.view:column_for("new").bufnr
        local before = overview_tick()
        assert.is_true(fire(diff_buf, "PR overview"))
        wait_overview(before)

        assert.are.equal(s, pr.current_session())
        assert.is_false(s.panel:is_open())

        restore()
    end)

    -- the page render is several async hops long, and `:Differ pr <n>` straight into
    -- `:Differ pr view` leaves the session in the files while the last hop is still out.
    -- rendering then would take the window back and close the diff just built
    it("an overview render still in flight doesn't take the window back", function()
        local responses = default_responses()
        local release -- the held get_checks callback, the last hop before render
        local real = sidecar.request
        sidecar.request = function(method, params, cb)
            if method == "get_checks" and not release then
                release = function()
                    vim.schedule(function()
                        cb(nil, responses.get_checks.result)
                    end)
                end
                return
            end
            vim.schedule(function()
                local r = responses[method]
                cb(r and r.err or nil, (r and r.result) or {})
            end)
        end

        pr.show(PR, { land = "overview" })
        assert.is_true(vim.wait(2000, function()
            return release ~= nil -- the page is one hop from rendering
        end))

        pr.view({ number = PR.number }) -- enter the files while that hop is outstanding
        local s = pr.current_session()
        assert.is_true(vim.wait(2000, function()
            return s.view ~= nil and s.view:is_open()
        end))

        release() -- the superseded page render lands
        vim.wait(300)

        assert.is_truthy(s.view and s.view:is_open()) -- the diff survived it
        assert.is_true(s.panel:is_open())
        assert.are.equal(s, pr.current_session())

        sidecar.request = real
    end)

    -- a mutation submitted from the overview can conflict, and its refetch lands with
    -- the view nil'd and the sidebar hidden: state has to reconcile, but re-sourcing the
    -- diff there would build a fresh view over the page the user is reading
    it("a conflict refetch on the overview reconciles state without rebuilding the diff", function()
        local responses = default_responses()
        local restore = open_overview(responses)
        enter_at_thread()

        local s = pr.current_session()
        local diff_buf = s.view:column_for("new").bufnr
        local before = overview_tick()
        assert.is_true(fire(diff_buf, "PR overview")) -- go-hop
        wait_overview(before)
        assert.is_nil(s.view)
        assert.is_false(s.panel:is_open())

        s.versions["a.txt"] = { base = {}, head = {} } -- a memo pinned to the old head
        responses.get_pr = { result = get_pr_result({ head_sha = "ccc3333" }) }
        pr.handle_conflict()

        assert.is_true(vim.wait(1000, function()
            return s.pr_meta.head_sha == "ccc3333"
        end))
        assert.are.same({}, s.versions) -- the stale memo dropped
        assert.is_nil(s.threads)
        assert.is_nil(s.view) -- and nothing drawn over the page
        assert.are.equal(overview_buf(), vim.api.nvim_win_get_buf(s.overview_win))

        restore()
    end)

    it("re-entering via e restores the stashed diff position", function()
        local restore = open_overview(default_responses())

        -- e: enter the files at the panel's current (first) file, no thread jump
        assert.is_true(fire_lhs(overview_buf(), "e"))
        assert.is_true(vim.wait(1000, function()
            local s = pr.current_session()
            return s ~= nil and s.view ~= nil and s.view:is_open()
        end))

        local s = pr.current_session()
        local col = s.view:column_for("new")
        local target_row = col.map.from_new[3] -- the unchanged "c" line, distinct from the thread line
        assert.is_truthy(target_row)
        vim.api.nvim_win_set_cursor(col.winid, { target_row, 0 })

        local before = overview_tick()
        assert.is_true(fire(col.bufnr, "PR overview"))
        wait_overview(before)

        assert.is_true(fire_lhs(overview_buf(), "e"))
        assert.is_true(vim.wait(1000, function()
            return s.view ~= nil and s.view:is_open() and s.pending_focus == nil
        end))

        -- the view re-sources on re-entry, so re-read the column rather than reusing `col`
        local reentered = s.view:column_for("new")
        assert.are.equal(reentered.map.from_new[3], vim.api.nvim_win_get_cursor(reentered.winid)[1])

        restore()
    end)

    it("Ctrl-O onto the overview re-enters the page, session alive", function()
        local restore = open_overview(default_responses())
        enter_at_thread()

        local s = pr.current_session()
        local col = s.view:column_for("new")
        local ov = overview_buf()
        local before = overview_tick()
        -- simulate the Ctrl-O jump: the overview buffer swaps back into the diff window,
        -- which fires the diff's BufWinLeave close guard
        vim.api.nvim_win_set_buf(col.winid, ov)
        wait_overview(before)

        assert.are.equal(s, pr.current_session()) -- not torn down
        assert.is_false(s.panel:is_open()) -- hidden; we're on the page
        assert.is_nil(s.view) -- the review view was closed on the hop

        restore()
    end)

    it("]t/[t hop the cursor between thread boxes", function()
        local responses = default_responses()
        local threads = threads_result()
        threads[2] = {
            id = "t2",
            thread_id = "th_2",
            path = "a.txt",
            side = "RIGHT",
            line = 3,
            resolved = false,
            is_pending = false,
            comments = {
                {
                    id = "c2",
                    node_id = "gid2",
                    author = "reviewer",
                    body = "and this",
                    created_at = "2026-01-02T00:00:00Z",
                },
            },
        }
        responses.get_threads = { result = threads }
        local restore = open_overview(responses)

        local buf = overview_buf()
        local first = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
        local second = row_containing(buf, "commented on a.txt:3")
        assert.is_truthy(first)
        assert.is_truthy(second)

        local win = pr.current_session().overview_win
        vim.api.nvim_win_set_cursor(win, { 1, 0 })
        assert.is_true(fire_lhs(buf, "]t"))
        assert.are.equal(first, vim.api.nvim_win_get_cursor(win)[1])
        assert.is_true(fire_lhs(buf, "]t"))
        assert.are.equal(second, vim.api.nvim_win_get_cursor(win)[1])
        assert.is_true(fire_lhs(buf, "[t"))
        assert.are.equal(first, vim.api.nvim_win_get_cursor(win)[1])

        restore()
    end)

    it("q no-ops pre-review, but re-enters the review after a go-hop", function()
        local restore = open_overview(default_responses())
        assert.is_true(fire_lhs(overview_buf(), "q"))
        assert.is_not_nil(pr.current_session())
        pr.end_session()
        restore()

        restore = open_overview(default_responses())
        assert.is_true(fire_lhs(overview_buf(), "e")) -- build the panel
        assert.is_true(vim.wait(1000, function()
            local s = pr.current_session()
            return s ~= nil and s.view ~= nil and s.view:is_open()
        end))
        local s = pr.current_session()
        local before = overview_tick()
        assert.is_true(fire(s.view:column_for("new").bufnr, "PR overview")) -- go-hop
        wait_overview(before)

        assert.is_true(fire_lhs(overview_buf(), "q"))
        assert.is_true(vim.wait(1000, function()
            return pr.current_session() == s and s.panel ~= nil and s.panel:is_open()
        end))

        restore()
    end)
end)

-- enter the review at the panel's first file (the overview's e), waiting for the diff
local function enter_review()
    assert.is_true(fire_lhs(overview_buf(), "e"))
    assert.is_true(vim.wait(1000, function()
        local s = pr.current_session()
        return s ~= nil and s.view ~= nil and s.view:is_open()
    end))
    return pr.current_session()
end

-- a throwaway worktree holding `rel` on disk, so the edit verbs (which open the real
-- file at model.root/path) have something readable. point session.root and the view's
-- model.root here: the session's own root is nil under a cwd that isn't the pr's repo
---@param rel string
---@param content string
local function make_worktree_file(rel, content)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    local abs = root .. "/" .. rel
    local f = assert(io.open(abs, "w"))
    f:write(content)
    f:close()
    return {
        root = root,
        abs = abs,
        cleanup = function()
            vim.fn.delete(root, "rf")
        end,
    }
end

describe("pr overview cursor + window-close guard", function()
    after_each(function()
        if pr.current_session() then
            pr.end_session()
        end
    end)

    it("a go-hop back restores the page cursor where the review was entered", function()
        local restore = open_overview(default_responses())
        local buf = overview_buf()
        local win = pr.current_session().overview_win
        assert.are.same({ 1, 0 }, vim.api.nvim_win_get_cursor(win)) -- fresh open: top

        local row = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
        assert.is_truthy(row)
        vim.api.nvim_win_set_cursor(win, { row, 2 })
        local s = enter_review()

        local before = overview_tick()
        assert.is_true(fire(s.view:column_for("new").bufnr, "PR overview"))
        wait_overview(before)
        assert.are.same({ row, 2 }, vim.api.nvim_win_get_cursor(s.overview_win))

        -- q back into the review stashes afresh, so a second hop restores the new spot
        local header = row_containing(buf, "threads:")
        assert.is_truthy(header)
        vim.api.nvim_win_set_cursor(s.overview_win, { header, 0 })
        assert.is_true(fire_lhs(buf, "q"))
        assert.is_true(vim.wait(1000, function()
            return s.view ~= nil and s.view:is_open()
        end))

        before = overview_tick()
        assert.is_true(fire(s.view:column_for("new").bufnr, "PR overview"))
        wait_overview(before)
        assert.are.same({ header, 0 }, vim.api.nvim_win_get_cursor(s.overview_win))

        restore()
    end)

    it("closing the page window pre-review ends the session", function()
        local restore = open_overview(default_responses())
        vim.api.nvim_win_close(pr.current_session().overview_win, true)
        assert.is_true(vim.wait(1000, function()
            return pr.current_session() == nil
        end))
        restore()
    end)

    -- :edit on the page carries the file out to the tab the pr was opened from
    ---@param launch integer
    ---@param tabs integer
    ---@param win integer
    local function edit_carries_out(launch, tabs, win)
        local file = vim.fn.tempname() .. ".txt"
        vim.fn.writefile({ "one", "two" }, file)
        vim.api.nvim_set_current_win(win)
        vim.cmd.edit(vim.fn.fnameescape(file))
        assert.is_true(vim.wait(1000, function()
            return pr.current_session() == nil
        end))
        assert.are.equal(tabs, #vim.api.nvim_list_tabpages())
        assert.are.equal(launch, vim.api.nvim_get_current_tabpage())
        assert.are.equal(
            vim.fn.resolve(file),
            vim.fn.resolve(vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()))
        )
        assert.are.equal(-1, overview_buf())
        vim.fn.delete(file)
    end

    it(":edit on the page pre-review ends the session and carries the file out", function()
        local launch = vim.api.nvim_get_current_tabpage()
        local tabs = #vim.api.nvim_list_tabpages()
        local restore = open_overview(default_responses())
        local s = pr.current_session()
        assert.is_nil(s.panel)
        edit_carries_out(launch, tabs, s.overview_win)
        restore()
    end)

    it(":edit on the page with a live review ends the session and carries the file out", function()
        local launch = vim.api.nvim_get_current_tabpage()
        local tabs = #vim.api.nvim_list_tabpages()
        local restore = open_overview(default_responses())
        local s = enter_review()
        local before = overview_tick()
        assert.is_true(fire(s.view:column_for("new").bufnr, "PR overview"))
        wait_overview(before)
        edit_carries_out(launch, tabs, s.overview_win)
        assert.is_false(s.panel:is_open())
        restore()
    end)

    it("the diff taking over the page window gets the user's wrap options back", function()
        vim.cmd("set nowrap nolinebreak nobreakindent")
        local restore = open_overview(default_responses())
        local page_win = pr.current_session().overview_win
        assert.is_true(vim.wo[page_win].wrap)

        local s = enter_review()
        s.view:set_layout("split")
        assert.are.equal(page_win, s.view.columns[1].winid)
        for _, col in ipairs(s.view.columns) do
            assert.is_false(vim.wo[col.winid].wrap)
            assert.is_false(vim.wo[col.winid].linebreak)
            assert.is_false(vim.wo[col.winid].breakindent)
        end
        vim.cmd("set wrap& linebreak& breakindent&")
        restore()
    end)

    it("closing the page window with a live review also ends the session", function()
        local restore = open_overview(default_responses())
        local s = enter_review()
        local before = overview_tick()
        assert.is_true(fire(s.view:column_for("new").bufnr, "PR overview"))
        wait_overview(before)

        vim.api.nvim_win_close(s.overview_win, true)
        assert.is_true(vim.wait(1000, function()
            return pr.current_session() == nil
        end))
        restore()
    end)
end)

-- descriptions of the two edit binds on the diff surface (see session.diff_extra_keymaps)
local EDIT_SPLIT = "edit the real file (in review)"
local EDIT_ZOOM = "edit the real file (zoom tab)"

describe("pr edit verbs (df/de)", function()
    local review_tab

    after_each(function()
        -- drop any stray zoom tabs the test left open before tearing the session down
        review_tab = nil
        for _, t in ipairs(vim.api.nvim_list_tabpages()) do
            if t ~= vim.api.nvim_list_tabpages()[1] and vim.api.nvim_tabpage_is_valid(t) then
                pcall(vim.api.nvim_set_current_tabpage, t)
                pcall(vim.cmd, "tabclose")
            end
        end
        if pr.current_session() then
            pr.end_session()
        end
    end)

    it("df opens the worktree file in a split beside the diff, session.view untouched", function()
        local restore = open_overview(default_responses())
        local s = enter_review()
        local tmp = make_worktree_file("a.txt", "a\nB\nc\n")
        s.root, s.view.model.root = tmp.root, tmp.root

        local view = s.view
        local diff_buf = view:column_for("new").bufnr
        local tabs_before = #vim.api.nvim_list_tabpages()
        local wins_before = #vim.api.nvim_tabpage_list_wins(0)

        assert.is_true(fire(diff_buf, EDIT_SPLIT))

        -- a split in the same tab, not a new tab
        assert.are.equal(tabs_before, #vim.api.nvim_list_tabpages())
        assert.is_true(#vim.api.nvim_tabpage_list_wins(0) > wins_before)
        -- the edit window holds the real file, distinct from the diff buffer
        local edit_buf = vim.api.nvim_win_get_buf(view.edit_win)
        assert.are_not.equal(diff_buf, edit_buf)
        assert.is_truthy(vim.api.nvim_buf_get_name(edit_buf):match("a%.txt$"))
        vim.wait(100) -- the session tab watch runs scheduled
        -- the session + its view are the same objects, still open
        assert.are.equal(s, pr.current_session())
        assert.are.equal(view, s.view)
        assert.is_true(view:is_open())

        tmp.cleanup()
        restore()
    end)

    it("de zoom-edits in its own tab; closing it returns to the review tab", function()
        local restore = open_overview(default_responses())
        local s = enter_review()
        local tmp = make_worktree_file("a.txt", "a\nB\nc\n")
        s.root, s.view.model.root = tmp.root, tmp.root
        review_tab = vim.api.nvim_get_current_tabpage()

        local view = s.view
        assert.is_true(fire(view:column_for("new").bufnr, EDIT_ZOOM))

        local zoom_tab = view.zoom_tab
        assert.is_truthy(zoom_tab)
        assert.is_true(vim.api.nvim_tabpage_is_valid(zoom_tab))
        assert.are.equal(zoom_tab, vim.api.nvim_get_current_tabpage())
        assert.are_not.equal(review_tab, zoom_tab)
        assert.is_truthy(vim.api.nvim_buf_get_name(0):match("a%.txt$"))

        -- :q the zoom tab lands back on the review tab (the return hop is scheduled)
        vim.cmd("tabclose")
        assert.is_true(vim.wait(1000, function()
            return vim.api.nvim_get_current_tabpage() == review_tab
        end))

        tmp.cleanup()
        restore()
    end)

    it("a repeat de while the zoom tab is open refocuses instead of stacking tabs", function()
        local restore = open_overview(default_responses())
        local s = enter_review()
        local tmp = make_worktree_file("a.txt", "a\nB\nc\n")
        s.root, s.view.model.root = tmp.root, tmp.root
        review_tab = vim.api.nvim_get_current_tabpage()

        local view = s.view
        local diff_buf = view:column_for("new").bufnr
        assert.is_true(fire(diff_buf, EDIT_ZOOM))
        local zoom_tab = view.zoom_tab
        local tabs_after_first = #vim.api.nvim_list_tabpages()

        -- back on the review, press de again: the same zoom tab is refocused
        vim.api.nvim_set_current_tabpage(review_tab)
        assert.is_true(fire(diff_buf, EDIT_ZOOM))

        assert.are.equal(zoom_tab, view.zoom_tab)
        assert.are.equal(zoom_tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal(tabs_after_first, #vim.api.nvim_list_tabpages())

        tmp.cleanup()
        restore()
    end)

    -- a checkout at the head with two lines inserted above, cursor on head line 2
    local function shifted_checkout()
        local restore = open_overview(default_responses())
        local s = enter_review()
        local tmp = make_worktree_file("a.txt", "x\ny\na\nB\nc\n")
        s.root, s.view.model.root = tmp.root, tmp.root
        local col = s.view:column_for("new")
        for row, l in ipairs(col.map.lines) do
            if l.new == THREAD_LINE and l.kind ~= "del" then
                vim.api.nvim_set_current_win(col.winid)
                vim.api.nvim_win_set_cursor(col.winid, { row, 0 })
                break
            end
        end
        return s, tmp, restore
    end

    it("de lands on the head line where the checkout has it", function()
        local s, tmp, restore = shifted_checkout()
        review_tab = vim.api.nvim_get_current_tabpage()
        assert.is_true(fire(s.view:column_for("new").bufnr, EDIT_ZOOM))
        local lnum, text = vim.api.nvim_win_get_cursor(0)[1], vim.api.nvim_get_current_line()
        tmp.cleanup()
        restore()
        assert.are.equal(4, lnum)
        assert.are.equal("B", text)
    end)

    it("df lands on the head line where the checkout has it", function()
        local s, tmp, restore = shifted_checkout()
        assert.is_true(fire(s.view:column_for("new").bufnr, EDIT_SPLIT))
        local win = s.view.edit_win
        local lnum = vim.api.nvim_win_get_cursor(win)[1]
        local text =
            vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), lnum - 1, lnum, false)[1]
        tmp.cleanup()
        restore()
        assert.are.equal(4, lnum)
        assert.are.equal("B", text)
    end)

    it("df on the overview (no open diff) notifies and no-ops", function()
        local restore = open_overview(default_responses())
        local s = pr.current_session()
        assert.is_nil(s.view) -- pre-review page: no diff yet

        local before = #_G.notifs
        pr.edit_split()

        assert.is_true(#_G.notifs > before)
        assert.is_truthy(_G.notifs[#_G.notifs].msg:find("no active pull request diff", 1, true))

        restore()
    end)

    it("df without a local checkout (no session.root) notifies and no-ops", function()
        local restore = open_overview(default_responses())
        local s = enter_review()
        assert.is_nil(s.root) -- the test cwd is differ.nvim, not acme/widget

        local before = #_G.notifs
        pr.edit_split()

        assert.is_truthy(
            _G.notifs[#_G.notifs].msg:find("editing needs a local clone of acme/widget", 1, true)
        )
        assert.is_nil(s.view.edit_win) -- no edit window opened
        assert.is_true(#_G.notifs > before)

        restore()
    end)
end)

describe("pr overview resilient navigation", function()
    after_each(function()
        if pr.current_session() then
            pr.end_session()
        end
    end)

    -- a thread anchored on a path the PR's file list doesn't carry (a comment on a file
    -- outside the diff). the anchor jump can't land it, so entry must fall back to the
    -- panel's own file rather than erroring, and clear the one-shot focus
    local function ghost_responses()
        local responses = default_responses()
        local threads = threads_result()
        threads[1].path = "ghost.txt"
        threads[1].line = 5
        responses.get_threads = { result = threads }
        return responses
    end

    it("<CR> on an out-of-list thread falls back to the panel entry, focus cleared", function()
        local restore = open_overview(ghost_responses())

        local buf = overview_buf()
        local row = row_containing(buf, "commented on ghost.txt:5")
        assert.is_truthy(row)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })
        assert.is_true(fire_lhs(buf, "<CR>"))

        assert.is_true(vim.wait(1000, function()
            local s = pr.current_session()
            return s ~= nil and s.view ~= nil and s.view:is_open()
        end))
        local s = pr.current_session()
        assert.is_nil(s.pending_focus) -- the failed jump cleared the one-shot
        assert.are.equal("a.txt", s.view.model.path) -- landed on the panel's real file

        restore()
    end)

    it("e on an out-of-list thread falls back without error, focus cleared", function()
        local restore = open_overview(ghost_responses())

        local buf = overview_buf()
        local row = row_containing(buf, "commented on ghost.txt:5")
        assert.is_truthy(row)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })
        assert.is_true(fire_lhs(buf, "e"))

        assert.is_true(vim.wait(1000, function()
            local s = pr.current_session()
            return s ~= nil and s.view ~= nil and s.view:is_open()
        end))
        local s = pr.current_session()
        assert.is_nil(s.pending_focus)
        assert.are.equal("a.txt", s.view.model.path)

        restore()
    end)
end)

-- the sole floating window (relative ~= ""), or nil
local function float_win()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative ~= "" then
            return w
        end
    end
end

describe("pr overview cheatsheet (g?)", function()
    after_each(function()
        if pr.current_session() then
            pr.end_session()
        end
    end)

    it("g? floats the keymap help; q dismisses it", function()
        local restore = open_overview(default_responses())

        assert.is_nil(float_win())
        assert.is_true(fire_lhs(overview_buf(), "g?"))

        local float = float_win()
        assert.is_truthy(float)
        local fbuf = vim.api.nvim_win_get_buf(float)
        local text = table.concat(vim.api.nvim_buf_get_lines(fbuf, 0, -1, false), "\n")
        assert.is_truthy(text:find("enter review", 1, true))
        assert.is_truthy(text:find("this help", 1, true))

        assert.is_true(fire_lhs(fbuf, "q")) -- the float's own dismiss key
        assert.is_false(vim.api.nvim_win_is_valid(float))

        restore()
    end)
end)

local REPLY = "reply to thread"
local DELETE_COMMENT = "delete comment"

-- two threads on the same new-side line. the overlay stacks them into one block ordered
-- oldest first, so neither gp nor gx has a cursor position inside it to read
local function stacked_threads_result()
    local threads = threads_result()
    threads[1].newest_comment = { node_id = "gid1", body = "please fix" }
    threads[2] = {
        id = "t2",
        thread_id = "th_2",
        path = "a.txt",
        side = "RIGHT",
        line = THREAD_LINE,
        resolved = false,
        is_pending = true,
        comments = {
            {
                id = "c2",
                node_id = "gid2",
                author = "me",
                body = "my draft",
                created_at = "2026-02-02T00:00:00Z",
            },
        },
        newest_comment = { node_id = "gid2", body = "my draft" },
    }
    return threads
end

-- swap vim.ui.select for one that records what it was offered and answers with
-- `choose(items)`; returning nil from `choose` is the cancelled pick
---@param choose fun(items: table[]): table|nil
local function stub_select(choose)
    local real = vim.ui.select
    local box = { calls = 0 }
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.ui.select = function(items, opts, cb)
        box.calls = box.calls + 1
        box.items = items
        box.labels = vim.tbl_map(opts.format_item, items)
        cb(choose(items))
    end
    return box, function()
        vim.ui.select = real
    end
end

-- put the cursor on the stacked overlay's anchor row, in the window showing it
---@param s table
---@return integer bufnr
local function focus_thread_anchor(s)
    local a = (s.thread_anchors or {})[1]
    assert.is_truthy(a)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_buf(win) == a.bufnr then
            vim.api.nvim_set_current_win(win)
            vim.api.nvim_win_set_cursor(win, { a.row, 0 })
            return a.bufnr
        end
    end
    error("no window shows the anchored buffer")
end

describe("stacked-row thread gestures pick a thread rather than assuming the first", function()
    local comment = require("differ.pr.comment")
    local client = require("differ.pr.client")

    local restore_all = {}

    local function track(restore)
        restore_all[#restore_all + 1] = restore
    end

    after_each(function()
        for i = #restore_all, 1, -1 do
            restore_all[i]()
        end
        restore_all = {}
        if pr.current_session() then
            pr.end_session()
        end
    end)

    -- a live session sitting on the stacked anchor row, with confirm() answering yes
    ---@return table session, integer bufnr
    local function stacked_session()
        local responses = default_responses()
        responses.get_threads = { result = stacked_threads_result() }
        track(open_overview(responses))
        local s = enter_review()
        assert.is_true(vim.wait(1000, function()
            local a = (pr.current_session().thread_anchors or {})[1]
            return a ~= nil and #a.threads == 2
        end))
        local orig = vim.fn.confirm
        ---@diagnostic disable-next-line: duplicate-set-field
        vim.fn.confirm = function()
            return 1
        end
        track(function()
            vim.fn.confirm = orig
        end)
        return s, focus_thread_anchor(s)
    end

    ---@return table box  -- { node_id }
    local function capture_delete()
        local real = client.delete_comment
        local box = {}
        ---@diagnostic disable-next-line: duplicate-set-field
        client.delete_comment = function(_pr, node_id, _cb)
            box.node_id = node_id
        end
        track(function()
            client.delete_comment = real
        end)
        return box
    end

    it("gx offers both threads and deletes from the one chosen, not threads[1]", function()
        local _, buf = stacked_session()
        local deleted = capture_delete()
        -- pick the newer draft, which is threads[2] under the oldest-first stack order
        local picked = stub_select(function(items)
            return items[2]
        end)

        assert.is_true(fire(buf, DELETE_COMMENT))

        -- the load-bearing one: threads[1] is the older "please fix" (gid1)
        assert.are.equal("gid2", deleted.node_id)
        assert.are.equal(1, picked.calls)
        assert.are.equal(2, #picked.items)
        -- the labels name the author and state so the choice is readable
        assert.is_truthy(picked.labels[1]:find("@reviewer", 1, true))
        assert.is_truthy(picked.labels[2]:find("(draft)", 1, true))
    end)

    it("gx deletes nothing when the pick is cancelled", function()
        local _, buf = stacked_session()
        local deleted = capture_delete()
        local picked = stub_select(function()
            return nil
        end)

        assert.is_true(fire(buf, DELETE_COMMENT))

        assert.are.equal(1, picked.calls)
        assert.is_nil(deleted.node_id)
    end)

    it("gp replies to the thread chosen, not the oldest on the row", function()
        local _, buf = stacked_session()
        local real = comment.compose
        local box = {}
        ---@diagnostic disable-next-line: duplicate-set-field
        comment.compose = function(_s, opts)
            box.opts = opts
        end
        track(function()
            comment.compose = real
        end)
        local picked = stub_select(function(items)
            return items[2]
        end)

        assert.is_true(fire(buf, REPLY))

        assert.are.equal(1, picked.calls)
        assert.are.equal("th_2", box.opts.in_reply_to)
    end)

    it("a row with one thread acts straight away, without a picker", function()
        track(open_overview(default_responses()))
        local s = enter_review()
        assert.is_true(vim.wait(1000, function()
            return (pr.current_session().thread_anchors or {})[1] ~= nil
        end))
        s.threads[1].newest_comment = { node_id = "gid1", body = "please fix" }
        local buf = focus_thread_anchor(s)
        local deleted = capture_delete()
        local picked = stub_select(function(items)
            return items[1]
        end)
        local orig = vim.fn.confirm
        ---@diagnostic disable-next-line: duplicate-set-field
        vim.fn.confirm = function()
            return 1
        end
        track(function()
            vim.fn.confirm = orig
        end)

        assert.is_true(fire(buf, DELETE_COMMENT))

        assert.are.equal(0, picked.calls)
        assert.are.equal("gid1", deleted.node_id)
    end)
end)

-- the page's own comment gestures: ga opens a PR-level conversation comment, gp
-- replies into the thread box under the cursor. both compose in the shared split and
-- re-open the page on success, so the new comment renders from github
describe("pr overview commenting", function()
    local restore_all = {}
    local function track(restore)
        restore_all[#restore_all + 1] = restore
    end

    after_each(function()
        for i = #restore_all, 1, -1 do
            restore_all[i]()
        end
        restore_all = {}
        if pr.current_session() then
            pr.end_session()
        end
    end)

    -- like stub_sidecar, but records every (method, params) so a test can assert what
    -- the gesture put on the wire
    ---@param responses table
    ---@return table sent
    local function record_sidecar(responses)
        local sent = {}
        local real = sidecar.request
        ---@diagnostic disable-next-line: duplicate-set-field
        sidecar.request = function(method, params, cb)
            sent[#sent + 1] = { method = method, params = params }
            local r = responses[method]
            vim.schedule(function()
                cb(r and r.err or nil, r and r.result or {})
            end)
        end
        track(function()
            sidecar.request = real
        end)
        return sent
    end

    -- the first request for `method`, or nil
    ---@param sent table[]
    ---@param method string
    ---@return table|nil
    local function sent_params(sent, method)
        for _, req in ipairs(sent) do
            if req.method == method then
                return req.params
            end
        end
        return nil
    end

    -- the compose split's scratch buffer, which open() leaves current
    ---@return integer
    local function compose_buf()
        local buf = vim.api.nvim_get_current_buf()
        -- the page is markdown/nofile too, so identity is what separates them
        assert.are_not.equal(overview_buf(), buf)
        assert.are.equal("markdown", vim.bo[buf].filetype)
        return buf
    end

    -- type `body` into the open compose split and submit it
    ---@param body string
    local function submit(body)
        local buf = compose_buf()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(body, "\n", { plain = true }))
        assert.is_true(fire(buf, "differ: submit"))
    end

    -- a live page with the default one-thread fixture, recording what the gestures send
    ---@return integer bufnr, table sent
    local function page()
        track(open_overview(default_responses()))
        return overview_buf(), record_sidecar(default_responses())
    end

    it("ga posts a conversation comment on the PR", function()
        local buf, sent = page()

        assert.is_true(fire_lhs(buf, "ga"))
        submit("ship it")

        assert.is_true(vim.wait(1000, function()
            return sent_params(sent, "post_issue_comment") ~= nil
        end))
        local params = sent_params(sent, "post_issue_comment")
        assert.are.equal("ship it", params.body)
        assert.are.equal(7, params.number)
        -- a conversation comment has no diff anchor, so nothing pins the head
        assert.is_nil(params.expected_head)
    end)

    it("ga re-opens the page so the posted comment renders from github", function()
        local buf = page()
        local before = vim.api.nvim_buf_get_changedtick(buf)

        assert.is_true(fire_lhs(buf, "ga"))
        submit("ship it")

        wait_overview(before)
    end)

    it("an empty body posts nothing", function()
        local buf, sent = page()

        assert.is_true(fire_lhs(buf, "ga"))
        submit("")

        assert.is_true(vim.wait(200, function()
            return #_G.notifs > 0 and _G.notifs[#_G.notifs].msg == "differ: empty comment discarded"
        end))
        assert.is_nil(sent_params(sent, "post_issue_comment"))
    end)

    it("gp on a thread row replies into that thread", function()
        local buf, sent = page()
        local row = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
        assert.is_truthy(row)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })

        assert.is_true(fire_lhs(buf, "gp"))
        submit("done")

        assert.is_true(vim.wait(1000, function()
            return sent_params(sent, "post_comment") ~= nil
        end))
        local params = sent_params(sent, "post_comment")
        assert.are.equal("th_1", params.in_reply_to)
        assert.are.equal("done", params.body)
        -- a reply targets a thread node id, so no anchor and no head guard
        assert.is_nil(params.path)
        assert.is_nil(params.expected_head)
    end)

    it("gq on a thread quotes its comment into the reply", function()
        local buf, sent = page()
        local row = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })

        assert.is_true(fire_lhs(buf, "gq"))
        assert.are.same(
            { "> @reviewer wrote:", "> please fix", "", "" },
            vim.api.nvim_buf_get_lines(compose_buf(), 0, -1, false)
        )

        submit("> @reviewer wrote:\n> please fix\n\ndone")
        assert.is_true(vim.wait(1000, function()
            return sent_params(sent, "post_comment") ~= nil
        end))
        assert.are.equal("th_1", sent_params(sent, "post_comment").in_reply_to)
    end)

    -- the destination is the cursor's to decide and the quote the key's, so gq off a
    -- thread lands where gp does: a new comment, since github threads nothing there
    it("gq on a conversation comment quotes it into a new comment", function()
        local buf, sent = page()
        local row = row_containing(buf, "@kim commented")
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })

        assert.is_true(fire_lhs(buf, "gq"))
        assert.are.same(
            { "> @kim wrote:", "> one", "> two", "", "" },
            vim.api.nvim_buf_get_lines(compose_buf(), 0, -1, false)
        )

        submit("> @kim wrote:\n> one\n> two\n\nsounds right")
        assert.is_true(vim.wait(1000, function()
            return sent_params(sent, "post_issue_comment") ~= nil
        end))
        assert.is_nil(sent_params(sent, "post_comment"))
    end)

    -- once gc has expanded a thread, the quote follows the cursor rather than always
    -- taking the root comment
    it("gq on an expanded reply quotes that reply, not the thread's root", function()
        local responses = default_responses()
        local threads = threads_result()
        threads[1].comments[#threads[1].comments + 1] = {
            id = "c2",
            node_id = "gid2",
            author = "author",
            body = "fixed in the next push",
            created_at = "2026-01-02T00:00:00Z",
        }
        responses.get_threads = { result = threads }
        track(open_overview(responses))
        local buf = overview_buf()
        local win = pr.current_session().overview_win

        vim.api.nvim_win_set_cursor(win, {
            row_containing(buf, "commented on a.txt:" .. THREAD_LINE),
            0,
        })
        assert.is_true(fire_lhs(buf, "gc"))

        local reply_row = row_containing(buf, "fixed in the next push")
        assert.is_truthy(reply_row)
        vim.api.nvim_win_set_cursor(win, { reply_row, 0 })
        assert.is_true(fire_lhs(buf, "gq"))

        assert.are.same(
            { "> @author wrote:", "> fixed in the next push", "", "" },
            vim.api.nvim_buf_get_lines(compose_buf(), 0, -1, false)
        )
    end)

    it("gp off any section says so and composes nothing", function()
        local buf, sent = page()
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { 1, 0 })

        assert.is_true(fire_lhs(buf, "gp"))

        assert.are.equal(
            "differ: nothing here to reply to or quote; ga comments on the PR",
            _G.notifs[#_G.notifs].msg
        )
        assert.are.equal(buf, vim.api.nvim_get_current_buf()) -- no compose split opened
        assert.is_nil(sent_params(sent, "post_comment"))
    end)

    -- github threads nothing off a code thread, so gp there is a new PR comment; the
    -- key never quotes, so it opens empty
    it("gp on a conversation comment posts an unquoted new comment", function()
        local buf, sent = page()
        local row = row_containing(buf, "@kim commented")
        assert.is_truthy(row)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })

        assert.is_true(fire_lhs(buf, "gp"))
        assert.are.same({ "" }, vim.api.nvim_buf_get_lines(compose_buf(), 0, -1, false))

        submit("agreed")
        assert.is_true(vim.wait(1000, function()
            return sent_params(sent, "post_issue_comment") ~= nil
        end))
        assert.is_nil(sent_params(sent, "post_comment"))
    end)

    it("visual gq quotes the selection alone, not the whole comment", function()
        local buf, sent = page()
        local row = row_containing(buf, "two") -- the comment's second body line
        assert.is_truthy(row)
        vim.api.nvim_set_current_win(pr.current_session().overview_win)
        vim.api.nvim_win_set_cursor(0, { row, 0 })
        vim.cmd("normal! V")
        assert.are.equal("V", vim.fn.mode()) -- the callback reads the live selection

        assert.is_true(fire_lhs(buf, "gq", "x"))
        assert.are.same(
            { "> @kim wrote:", "> two", "", "" },
            vim.api.nvim_buf_get_lines(compose_buf(), 0, -1, false)
        )

        submit("> @kim wrote:\n> two\n\nagreed")
        assert.is_true(vim.wait(1000, function()
            return sent_params(sent, "post_issue_comment") ~= nil
        end))
    end)

    it("visual gq inside a thread box quotes into a reply, spine stripped", function()
        local buf, sent = page()
        local row = row_containing(buf, "please fix")
        assert.is_truthy(row)
        vim.api.nvim_set_current_win(pr.current_session().overview_win)
        vim.api.nvim_win_set_cursor(0, { row, 0 })
        vim.cmd("normal! V")
        assert.are.equal("V", vim.fn.mode()) -- the callback reads the live selection

        assert.is_true(fire_lhs(buf, "gq", "x"))
        assert.are.same(
            { "> @reviewer wrote:", "> please fix", "", "" },
            vim.api.nvim_buf_get_lines(compose_buf(), 0, -1, false)
        )

        submit("> @reviewer wrote:\n> please fix\n\ndone")
        assert.is_true(vim.wait(1000, function()
            return sent_params(sent, "post_comment") ~= nil
        end))
        assert.are.equal("th_1", sent_params(sent, "post_comment").in_reply_to)
    end)

    it("a reply drops the cached thread list so the refreshed page carries it", function()
        local buf, sent = page()
        local row = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })

        assert.is_true(fire_lhs(buf, "gp"))
        submit("done")

        -- the list is memoised per TTL window, so without the invalidation the
        -- re-opened page would serve the pre-reply threads
        assert.is_true(vim.wait(1000, function()
            return sent_params(sent, "get_threads") ~= nil
        end))
    end)

    it("gc shows and hides the replies of the thread under the cursor", function()
        local responses = default_responses()
        local threads = threads_result()
        threads[1].comments[#threads[1].comments + 1] = {
            id = "c2",
            node_id = "gid2",
            author = "author",
            body = "fixed in the next push",
            created_at = "2026-01-02T00:00:00Z",
        }
        responses.get_threads = { result = threads }
        track(open_overview(responses))
        local buf = overview_buf()

        -- collapsed: only the root comment, with the count standing in for the rest
        assert.is_truthy(row_containing(buf, "please fix"))
        assert.is_nil(row_containing(buf, "fixed in the next push"))
        assert.is_truthy(row_containing(buf, "↳ 1 reply"))

        local row = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })
        assert.is_true(fire_lhs(buf, "gc"))

        assert.is_truthy(row_containing(buf, "fixed in the next push"))
        assert.is_truthy(row_containing(buf, "@author · "))
        -- the count only ever means replies you can't see
        assert.is_nil(row_containing(buf, "↳ 1 reply"))

        assert.is_true(fire_lhs(buf, "gc"))
        assert.is_nil(row_containing(buf, "fixed in the next push"))
        assert.is_truthy(row_containing(buf, "↳ 1 reply"))
    end)

    it("gc repaints from what the page holds, without refetching", function()
        track(open_overview(default_responses()))
        local buf = overview_buf()
        local sent = record_sidecar(default_responses())
        local row = row_containing(buf, "commented on a.txt:" .. THREAD_LINE)
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { row, 0 })

        assert.is_true(fire_lhs(buf, "gc"))

        assert.are.equal(0, #sent)
    end)

    it("gc off a thread row says so", function()
        track(open_overview(default_responses()))
        local buf = overview_buf()
        vim.api.nvim_win_set_cursor(pr.current_session().overview_win, { 1, 0 })

        assert.is_true(fire_lhs(buf, "gc"))

        assert.are.equal("differ: no thread here to expand", _G.notifs[#_G.notifs].msg)
    end)

    it("the page word-wraps rather than breaking mid-token", function()
        page()
        local win = pr.current_session().overview_win

        assert.is_true(vim.wo[win].wrap)
        assert.is_true(vim.wo[win].linebreak)
        assert.is_false(vim.wo[win].list) -- linebreak wants list off
        -- list:-1 indents a continuation per line, by whatever formatlistpat matches
        assert.is_true(vim.wo[win].breakindent)
        assert.are.equal("list:-1", vim.wo[win].breakindentopt)
    end)

    it("a wrapped body clears the thread box spine, and plain prose doesn't indent", function()
        page()
        local buf = overview_buf()
        local pat = vim.bo[buf].formatlistpat
        local spine = require("differ.ui.overview").SPINE

        -- the wrap indent is measured off the spine the builder actually emits, so a
        -- body row hangs clear of it while a flat comment stays flush left
        assert.is_truthy(vim.fn.match(spine .. "a wrapped body", pat) == 0)
        assert.are.equal(#spine, vim.fn.matchend(spine .. "a wrapped body", pat))
        assert.are.equal(-1, vim.fn.match("Section aggregate. Each header", pat))
        -- a markdown bullet still hangs under its own text
        assert.are.equal(2, vim.fn.matchend("- renamed.txt is a list item", pat))
    end)
end)

-- gc's override outranks the cursor, so it has to stop outranking it once the cursor
-- has gone: otherwise dismissing one peek opts that thread out of peeking for the
-- session, and there is no third press that gets the cursor-driven default back
describe("pr diff gc override lifetime", function()
    local threads = require("differ.pr.threads")

    after_each(function()
        if pr.current_session() then
            pr.end_session()
        end
    end)

    -- a live review sitting on the thread anchor, with the peek already open
    ---@return table session, integer bufnr, integer win
    local function peeking()
        local restore = open_overview(default_responses())
        local s = enter_review()
        assert.is_true(vim.wait(1000, function()
            return (pr.current_session().thread_anchors or {})[1] ~= nil
        end))
        local buf = focus_thread_anchor(s)
        threads.on_cursor(s)
        assert.is_false(threads.collapsed_state(nil, "peek", s.thread_active ~= nil))
        return s, buf, restore
    end

    it("gc dismisses the peek for the visit, not for the session", function()
        local s, buf, restore = peeking()
        local anchor = s.thread_anchors[1]

        assert.is_true(fire(buf, "toggle thread"))
        assert.is_true(s.thread_collapsed[threads_result()[1].thread_id])

        -- step off the anchor: the override has nothing left to outrank
        vim.api.nvim_win_set_cursor(0, { anchor.row + 1, 0 })
        threads.on_cursor(s)
        assert.are.same({}, s.thread_collapsed)

        -- and back on: it peeks again rather than staying dismissed
        vim.api.nvim_win_set_cursor(0, { anchor.row, 0 })
        threads.on_cursor(s)
        assert.are.same({}, s.thread_collapsed)

        restore()
    end)

    it("the override stands while the cursor stays on the anchor", function()
        local s, buf, restore = peeking()
        local id = threads_result()[1].thread_id

        assert.is_true(fire(buf, "toggle thread"))
        threads.on_cursor(s) -- same row, so nothing is released
        assert.is_true(s.thread_collapsed[id])

        assert.is_true(fire(buf, "toggle thread")) -- toggles back within the visit
        assert.is_false(s.thread_collapsed[id])

        restore()
    end)

    it("an expanded-mode override stays put, having no cursor default to return to", function()
        local cfg = require("differ").get_config()
        local had = cfg.comments.display
        cfg.comments.display = "expanded"
        local s, buf, restore = peeking()
        local anchor = s.thread_anchors[1]

        assert.is_true(fire(buf, "toggle thread"))
        assert.is_true(s.thread_collapsed[threads_result()[1].thread_id])

        vim.api.nvim_win_set_cursor(0, { anchor.row + 1, 0 })
        threads.on_cursor(s)
        assert.is_true(s.thread_collapsed[threads_result()[1].thread_id])

        cfg.comments.display = had
        restore()
    end)
end)

-- split has no choice but the marker + float surface, whatever `comments.display` says,
-- so a config of `expanded` there is still a cursor-driven float and its gc override has
-- to lapse like any other float's
describe("pr diff gc override lifetime under a forced marker layout", function()
    local threads = require("differ.pr.threads")

    after_each(function()
        if pr.current_session() then
            pr.end_session()
        end
    end)

    it("releases the override in split, even with display = expanded", function()
        local cfg = require("differ").get_config()
        local had = cfg.comments.display
        cfg.comments.display = "expanded"

        local restore = open_overview(default_responses())
        local s = enter_review()
        assert.is_true(vim.wait(1000, function()
            return (pr.current_session().thread_anchors or {})[1] ~= nil
        end))
        s.view.layout = "split" -- what forces marker mode regardless of the config
        assert.is_true(threads.marker_mode(s.view))

        local buf = focus_thread_anchor(s)
        threads.on_cursor(s)
        assert.is_true(fire(buf, "toggle thread"))
        assert.is_true(s.thread_collapsed[threads_result()[1].thread_id])

        vim.api.nvim_win_set_cursor(0, { s.thread_anchors[1].row + 1, 0 })
        threads.on_cursor(s)
        assert.are.same({}, s.thread_collapsed)

        cfg.comments.display = had
        restore()
    end)

    it("never wraps the peek float, whatever the user's wrap", function()
        vim.cmd("set wrap")
        local restore = open_overview(default_responses())
        local s = enter_review()
        assert.is_true(vim.wait(1000, function()
            return (pr.current_session().thread_anchors or {})[1] ~= nil
        end))
        s.view.layout = "split"
        focus_thread_anchor(s)
        assert.is_true(vim.wo.wrap)
        threads.on_cursor(s)

        local floats = vim.tbl_filter(function(w)
            return vim.api.nvim_win_get_config(w).relative == "win"
        end, vim.api.nvim_tabpage_list_wins(0))
        assert.are.equal(1, #floats)
        assert.is_false(vim.wo[floats[1]].wrap)
        assert.is_truthy(vim.wo[floats[1]].winhl:find("differThreadBody", 1, true))
        vim.cmd("set wrap&")
        restore()
    end)
end)

describe("pr session tab splits", function()
    after_each(function()
        if pr.current_session() then
            pr.end_session()
        end
    end)

    -- `open(abs)` opens a three-line file from the review: the session ends and the file
    -- lands focused in the launch tab on `line`
    local function opens_out(open, line)
        local launch = vim.api.nvim_get_current_tabpage()
        local tabs = #vim.api.nvim_list_tabpages()
        local restore = open_overview(default_responses())
        enter_review()
        local tmp = make_worktree_file("other.txt", "one\ntwo\nthree\n")
        open(tmp.abs)
        assert.is_true(vim.wait(1000, function()
            return pr.current_session() == nil
        end))
        assert.are.equal(tabs, #vim.api.nvim_list_tabpages())
        assert.are.equal(launch, vim.api.nvim_get_current_tabpage())
        assert.are.equal(
            vim.fn.resolve(tmp.abs),
            vim.fn.resolve(vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()))
        )
        assert.are.equal(line, vim.api.nvim_win_get_cursor(0)[1])
        tmp.cleanup()
        restore()
    end

    it("carries :split file out of the review", function()
        opens_out(function(abs)
            vim.cmd.split(vim.fn.fnameescape(abs))
        end, 1)
    end)

    it("carries a quickfix <CR> split out with the list reopened", function()
        opens_out(function(abs)
            vim.fn.setqflist({ { filename = abs, lnum = 2 } })
            vim.cmd("copen 4")
            vim.cmd('execute "normal \\<CR>"')
        end, 2)
        local qf = vim.fn.getqflist({ winid = 0 }).winid
        assert.are.equal(vim.api.nvim_get_current_tabpage(), vim.api.nvim_win_get_tabpage(qf))
        assert.are.equal(4, vim.api.nvim_win_get_height(qf))
        vim.cmd("cclose")
    end)
end)
