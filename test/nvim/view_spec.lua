-- runs under headless nvim: drives the View through real windows/buffers and
-- asserts content, the diff highlight extmarks, and the split lockstep
local diff = require("differ.model.diff")
local View = require("differ.view")

-- nvim_create_namespace is idempotent by name, so this is the same ns the View uses
local ns = vim.api.nvim_create_namespace("differ")

local function model(old, new)
    return diff.build({ path = "x", old_rev = "A", new_rev = "B", old_text = old, new_text = new })
end

-- collect line fills per 0-based row and word hl_group spans from the namespace.
-- the line bg is a char-level full-line fill (hl_eol) rather than a line_hl_group,
-- so it wins/loses against the word spans by priority; classify it by hl_eol
local function extmarks(bufnr)
    local line_hl, word = {}, {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
        local row, d = m[2], m[4]
        if d.hl_eol then
            line_hl[row] = d.hl_group
        elseif d.hl_group then
            word[#word + 1] = { row = row, col = m[3], end_col = d.end_col, hl = d.hl_group }
        end
    end
    return line_hl, word
end

local function write(dir, name, text)
    vim.fn.mkdir(dir, "p")
    local fd = assert(io.open(dir .. "/" .. name, "w"))
    fd:write(text)
    fd:close()
end

-- a file-backed model, so the edit verbs have a real file to open
local function worktree_model(dir, path, old, new)
    return diff.build({
        path = path,
        old_rev = "HEAD",
        new_rev = "WORKTREE",
        old_text = old,
        new_text = new,
        root = dir,
    })
end

describe("view stacked", function()
    it("opens one window with rendered lines and line-level highlights", function()
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        assert.are.equal(1, #v.columns)
        local buf = v.columns[1].bufnr
        assert.are.same({ "a", "b", "B", "c" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))

        local win = v.columns[1].winid
        assert.is_false(vim.wo[win].number)

        local line_hl = extmarks(buf)
        assert.are.equal("differLineDelete", line_hl[1]) -- "b" (old)
        assert.are.equal("differLineAdd", line_hl[2]) -- "B" (new)
        assert.is_nil(line_hl[0]) -- "a" (context) unhighlighted
        v:close()
    end)

    it("paints word-level spans for paired changed lines", function()
        local v = View.new(model("local foo = 1\n", "local bar = 1\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local _, word = extmarks(v.columns[1].bufnr)
        -- one old-side and one new-side span, both over cols [6,9)
        table.sort(word, function(x, y)
            return x.hl < y.hl
        end)
        assert.are.equal(2, #word)
        assert.are.equal("differWordAdd", word[1].hl)
        assert.are.equal(6, word[1].col)
        assert.are.equal(9, word[1].end_col)
        assert.are.equal("differWordDelete", word[2].hl)
        v:close()
    end)
end)

describe("view window options", function()
    it("sets gutter/fold options window-locally, not on the global default", function()
        local g_statuscolumn, g_number, g_wrap = vim.go.statuscolumn, vim.go.number, vim.go.wrap
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local win = v.columns[1].winid
        -- the window carries differ's dressing...
        assert.is_truthy(vim.wo[win].statuscolumn:find("differ", 1, true))
        assert.is_false(vim.wo[win].number)
        -- ...but the global defaults are untouched, so other windows are unaffected
        assert.are.equal(g_statuscolumn, vim.go.statuscolumn)
        assert.are.equal(g_number, vim.go.number)
        assert.are.equal(g_wrap, vim.go.wrap)
        v:close()
    end)
end)

describe("view wrap", function()
    before_each(function()
        vim.cmd("silent! only")
    end)

    after_each(function()
        vim.cmd("silent! only")
        vim.cmd("set wrap& linebreak& breakindent&")
    end)

    local function column_wraps(layout)
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = layout,
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local out = {}
        for _, col in ipairs(v.columns) do
            out[#out + 1] = vim.wo[col.winid].wrap
        end
        v:close()
        return out
    end

    for layout, columns in pairs({ stacked = 1, split = 2 }) do
        local function all(value)
            local out = {}
            for i = 1, columns do
                out[i] = value
            end
            return out
        end

        it("uses the user's wrap, " .. layout, function()
            vim.cmd("set nowrap")
            assert.are.same(all(false), column_wraps(layout))
            vim.cmd("set wrap")
            assert.are.same(all(true), column_wraps(layout))
        end)
    end

    it("gives both split columns what was set locally in stacked", function()
        vim.cmd("set wrap nolinebreak nobreakindent")
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        vim.cmd("setlocal nowrap linebreak breakindent")
        v:toggle_layout()
        assert.are.equal(2, #v.columns)
        for _, col in ipairs(v.columns) do
            assert.is_false(vim.wo[col.winid].wrap)
            assert.is_true(vim.wo[col.winid].linebreak)
            assert.is_true(vim.wo[col.winid].breakindent)
        end
        v:close()
    end)

    for name, focus in pairs({ left = 1, right = 2 }) do
        it("copies a change made in the " .. name .. " split column to the other", function()
            vim.cmd("set wrap nolinebreak nobreakindent")
            local v = View.new(model("a\nb\n", "a\nB\n"), {
                layout = "split",
                context = math.huge,
                deep_diff = { enabled = true },
            })
            v:open()
            local function both(opt, value)
                for _, col in ipairs(v.columns) do
                    assert.are.equal(value, vim.wo[col.winid][opt])
                end
            end
            vim.api.nvim_set_current_win(v.columns[focus].winid)
            vim.cmd("setlocal nowrap linebreak breakindent")
            both("wrap", false)
            both("linebreak", true)
            both("breakindent", true)
            vim.cmd("set wrap!")
            both("wrap", true)

            vim.cmd("set nowrap")
            v:set_source(model("c\nd\n", "c\nD\n"), nil)
            both("wrap", false)
            v:toggle_layout()
            both("wrap", false)
            v:toggle_layout()
            both("wrap", false)
            v:close()
        end)
    end

    it("leaves the diff alone when wrap changes in another window", function()
        vim.cmd("set wrap")
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        vim.cmd("botright new | setlocal nowrap")
        for _, col in ipairs(v.columns) do
            assert.is_true(vim.wo[col.winid].wrap)
        end
        v:close()
    end)
end)

describe("view split", function()
    it("opens a cursor-bound pair with per-side highlights", function()
        local v = View.new(model("a\nM\nb\n", "a\nX\nb\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        assert.are.equal(2, #v.columns)
        local left, right = v.columns[1], v.columns[2]

        assert.are.same({ "a", "M", "b" }, vim.api.nvim_buf_get_lines(left.bufnr, 0, -1, false))
        assert.are.same({ "a", "X", "b" }, vim.api.nvim_buf_get_lines(right.bufnr, 0, -1, false))

        assert.is_false(vim.wo[left.winid].scrollbind) -- the view syncs scroll itself
        assert.is_false(vim.wo[right.winid].scrollbind)
        assert.is_true(vim.wo[left.winid].cursorbind)
        assert.is_true(vim.wo[right.winid].cursorbind)

        local left_hl = extmarks(left.bufnr)
        local right_hl = extmarks(right.bufnr)
        assert.are.equal("differLineDelete", left_hl[1]) -- old "M" on the left
        assert.are.equal("differLineAdd", right_hl[1]) -- new "X" on the right
        v:close()
    end)

    it("moves the cursor in both columns together", function()
        local v = View.new(model("1\n2\n3\n4\n5\n", "1\nX\n3\n4\n5\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local left, right = v.columns[1].winid, v.columns[2].winid
        vim.api.nvim_set_current_win(left)
        vim.api.nvim_feedkeys("4G", "xn", false)
        assert.are.equal(4, vim.api.nvim_win_get_cursor(right)[1])
        vim.api.nvim_set_current_win(right)
        vim.api.nvim_feedkeys("gg", "xn", false)
        assert.are.equal(1, vim.api.nvim_win_get_cursor(left)[1])
        v:close()
    end)

    it("lands both columns on the first hunk when the right one holds focus", function()
        local v = View.new(model("1\n2\n3\n4\n5\n", "1\n2\n3\n4\nV\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local left, right = v.columns[1].winid, v.columns[2].winid
        vim.api.nvim_set_current_win(right)
        v:set_source(model("a\nB\nc\nd\ne\n", "a\nb\nc\nd\ne\n"), nil)
        assert.are.equal(2, vim.api.nvim_win_get_cursor(left)[1])
        assert.are.equal(2, vim.api.nvim_win_get_cursor(right)[1])
        v:close()
    end)

    describe("lockstep", function()
        -- 100 lines, changed at 2 and 99, so context 2 leaves one fold over 5..96.
        -- `long` lengthens every third new line, for wrapped rows taller on the right;
        -- `wide` lengthens every line on both sides
        local function long_view(opts)
            opts = opts or {}
            local old, new = {}, {}
            for i = 1, 100 do
                old[i], new[i] = tostring(i), tostring(i)
                if opts.wide then
                    old[i], new[i] = ("wide " .. i .. " "):rep(20), ("wide " .. i .. " "):rep(20)
                end
                if opts.long and i % 3 == 0 then
                    new[i] = ("long " .. i .. " "):rep(40)
                end
            end
            new[2], new[99] = "X", "Y"
            local v =
                View.new(model(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n"), {
                    layout = "split",
                    context = opts.context or 2,
                    deep_diff = { enabled = true },
                })
            v:open()
            return v, v.columns[1].winid, v.columns[2].winid
        end

        local function closed(win)
            return vim.api.nvim_win_call(win, function()
                return vim.fn.foldclosed(50) ~= -1
            end)
        end

        local function view_of(win)
            return vim.api.nvim_win_call(win, vim.fn.winsaveview)
        end

        -- typed keys, so `foldopen` applies, then the events the main loop would fire
        local function type_in(win, keys)
            vim.api.nvim_set_current_win(win)
            vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
            vim.api.nvim_exec_autocmds("WinScrolled", {})
            vim.api.nvim_exec_autocmds("SafeState", {})
        end

        -- scroll `win` without focusing it, as the mouse wheel does: its cursor moves
        -- into view rather than holding the top line back
        local function scroll(win, topline, leftcol)
            vim.api.nvim_win_call(win, function()
                local lnum = math.max(vim.fn.line("."), topline)
                vim.fn.winrestview({ topline = topline, leftcol = leftcol, lnum = lnum })
            end)
            vim.api.nvim_exec_autocmds("WinScrolled", {})
        end

        it("mirrors a fold command in either column onto the other", function()
            vim.cmd("silent! only")
            local v, left, right = long_view()
            assert.is_true(closed(left) and closed(right))
            type_in(left, "5Gzo")
            assert.is_false(closed(right))
            type_in(right, "zc")
            assert.is_true(closed(left))
            v:close()
        end)

        it("mirrors a fold foldopen opens, keeping the rows and scroll aligned", function()
            vim.cmd("silent! only")
            local v, left, right = long_view()
            type_in(left, "/^50$<CR>zt")
            assert.is_false(closed(right))
            assert.are.equal(50, vim.api.nvim_win_get_cursor(right)[1])
            assert.are.equal(view_of(left).topline, view_of(right).topline)
            v:close()
        end)

        it("follows a scroll of either column, focused or not", function()
            vim.cmd("silent! only")
            local v, left, right = long_view({ context = math.huge })
            type_in(left, "35G") -- a cursor both scroll positions show
            scroll(left, 30)
            assert.are.equal(30, view_of(right).topline)
            scroll(right, 40) -- the unfocused column
            assert.are.equal(40, view_of(left).topline)
            v:close()
        end)

        it("follows a sideways scroll without wrap", function()
            vim.cmd("silent! only | set nowrap")
            local v, left, right = long_view({ context = math.huge, wide = true })
            type_in(right, "3G30|") -- a cursor column both sideways scrolls show
            scroll(right, 1, 10)
            assert.are.equal(10, view_of(left).leftcol)
            v:close()
            vim.cmd("set wrap&")
        end)

        it("leaves a column short when its wrapped rows can't keep its cursor on screen", function()
            vim.cmd("silent! only")
            local v, left, right = long_view({ context = math.huge, long = true })
            type_in(left, "60Gzb")
            local top = view_of(left).topline
            -- the right column stops where its cursor still shows, and its own scroll
            -- event doesn't pull the focused column after it
            assert.is_true(view_of(right).topline > top)
            assert.are.equal(60, vim.api.nvim_win_get_cursor(right)[1])
            vim.api.nvim_exec_autocmds("WinScrolled", {})
            assert.are.equal(top, view_of(left).topline)
            v:close()
        end)

        it("drops in stacked", function()
            vim.cmd("silent! only")
            local v = long_view()
            local group = "differ.view.lockstep." .. v.id
            assert.is_true(#vim.api.nvim_get_autocmds({ group = group }) > 0)
            v:toggle_layout()
            assert.are.equal(0, #vim.api.nvim_get_autocmds({ group = group }))
            v:close()
        end)
    end)
end)

describe("view hunk navigation", function()
    -- two changes far apart so there are two distinct hunks to jump between
    local function two_hunk_view()
        return View.new(model("1\n2\n3\n4\n5\n6\n7\n8\n9\n", "1\nX\n3\n4\n5\n6\n7\nY\n9\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
    end

    it("moves the cursor between hunks via goto_hunk", function()
        local v = two_hunk_view()
        v:open()
        local win = v.columns[1].winid
        vim.api.nvim_win_set_cursor(win, { 1, 0 })
        v:goto_hunk("next")
        assert.are.equal(2, vim.api.nvim_win_get_cursor(win)[1]) -- first hunk
        v:goto_hunk("next")
        assert.are.equal(9, vim.api.nvim_win_get_cursor(win)[1]) -- second hunk
        v:goto_hunk("next")
        assert.are.equal(9, vim.api.nvim_win_get_cursor(win)[1]) -- last hunk, no panel to step into
        v:goto_hunk("prev")
        assert.are.equal(2, vim.api.nvim_win_get_cursor(win)[1])
        v:close()
    end)

    it("the diff winbar reports the file and the hunk under the cursor", function()
        local v = two_hunk_view()
        v:open()
        local win = v.columns[1].winid
        local winbar = require("differ.ui.winbar")
        vim.g.statusline_winid = win
        vim.api.nvim_win_set_cursor(win, { 2, 0 }) -- first hunk
        local s = winbar.diff()
        assert.is_truthy(s:find("x", 1, true)) -- the file basename
        assert.is_truthy(s:find("hunk 1/2", 1, true))
        vim.api.nvim_win_set_cursor(win, { 9, 0 }) -- second hunk
        assert.is_truthy(winbar.diff():find("hunk 2/2", 1, true))
        vim.g.statusline_winid = nil
        v:close()
    end)

    it("binds ]c and [c as buffer-local motions", function()
        local v = two_hunk_view()
        v:open()
        local buf = v.columns[1].bufnr
        local lhs = {}
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
            lhs[m.lhs] = true
        end
        assert.is_true(lhs["]c"])
        assert.is_true(lhs["[c"])
        v:close()
    end)

    it("uses goto_hunk fallback at hunk boundaries", function()
        local v = two_hunk_view()
        v:open()
        local win = v.columns[1].winid
        vim.api.nvim_win_set_cursor(win, { 9, 0 })
        local called
        _G.notifs = {}
        v:goto_hunk("next", {
            fallback = function(direction)
                called = direction
                return true
            end,
        })
        assert.are.equal("next", called)
        assert.are.equal(0, #_G.notifs)
        v:close()
    end)

    it("notifies when goto_hunk fallback does not handle the boundary", function()
        local v = two_hunk_view()
        v:open()
        local win = v.columns[1].winid
        vim.api.nvim_win_set_cursor(win, { 1, 0 })
        _G.notifs = {}
        v:goto_hunk("prev", {
            fallback = function()
                return nil
            end,
        })
        assert.are.equal("differ: no previous hunk", _G.notifs[1].msg)
        v:close()
    end)
end)

describe("view in-view keymaps", function()
    local function maps(v)
        local lhs = {}
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(v.columns[1].bufnr, "n")) do
            lhs[m.lhs] = true
        end
        return lhs
    end

    it("binds ]f/[f, and f/b once configured, in the diff window", function()
        local default = View.new(model("a\nb\n", "a\nB\n"), { layout = "stacked" })
        default:open()
        assert.is_nil(maps(default)["f"]) -- unbound by default
        default:close()

        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
            keymaps = { scroll_down = "f", scroll_up = "b" },
        })
        v:open()
        local lhs = maps(v)
        assert.is_true(lhs["]f"])
        assert.is_true(lhs["[f"])
        assert.is_true(lhs["f"])
        assert.is_true(lhs["b"])
        v:close()
    end)

    it("omits f/b when scroll is disabled, keeping ]f/[f", function()
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
            keymaps = { scroll_down = false, scroll_up = false },
        })
        v:open()
        local lhs = maps(v)
        assert.is_true(lhs["]f"])
        assert.is_nil(lhs["f"])
        assert.is_nil(lhs["b"])
        v:close()
    end)

    it("remaps an action to a custom lhs, dropping the default", function()
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
            keymaps = require("differ.config").resolve_keymaps({ next_hunk = "gh" }).diff,
        })
        v:open()
        local lhs = maps(v)
        assert.is_true(lhs["gh"]) -- the custom lhs is bound
        assert.is_nil(lhs["]c"]) -- the default is gone
        v:close()
    end)
end)

describe("view layout toggle", function()
    it("drops the surplus column when going split -> stacked", function()
        local v = View.new(model("a\nM\nb\n", "a\nX\nb\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local stale = v.columns[2].bufnr
        v:rerender({ layout = "stacked", context = math.huge, deep_diff = { enabled = true } })
        assert.are.equal(1, #v.columns)
        assert.is_false(vim.api.nvim_buf_is_valid(stale))
        v:close()
    end)

    it("relays windows when toggling stacked <-> split", function()
        vim.cmd("silent! only")
        local v = View.new(model("a\nM\nb\n", "a\nX\nb\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        assert.are.equal(1, #v.columns)

        v:toggle_layout() -- -> split
        assert.are.equal(2, #v.columns)
        assert.are.equal("old", v.columns[1].side)
        assert.are.equal("new", v.columns[2].side)
        assert.is_true(vim.api.nvim_win_is_valid(v.columns[2].winid))
        assert.is_true(vim.wo[v.columns[1].winid].cursorbind)

        v:toggle_layout() -- -> stacked
        assert.are.equal(1, #v.columns)
        assert.are.equal("unified", v.columns[1].side)
        assert.is_false(vim.wo[v.columns[1].winid].cursorbind)
        v:close()
    end)
end)

describe("view context controls", function()
    local function fold_count(view)
        return #(view.columns[1].folds or {})
    end

    -- the nth fold range that actually becomes a native fold (multi-line; a
    -- single-line range at a file/hunk edge never passes view.lua's `f.last >
    -- f.first` guard, so it's not a real, closeable fold)
    local function nth_real_fold(view, n)
        local seen = 0
        for _, f in ipairs(view.columns[1].folds or {}) do
            if f.last > f.first then
                seen = seen + 1
                if seen == n then
                    return f
                end
            end
        end
    end

    local function real_fold(view)
        return nth_real_fold(view, 1)
    end

    -- foldclosed() of buffer row `row` in column `ci`, the first by default
    local function foldclosed(v, row, ci)
        return vim.api.nvim_win_call(v.columns[ci or 1].winid, function()
            return vim.fn.foldclosed(row)
        end)
    end

    local function open_fold(v, row)
        vim.api.nvim_win_call(v.columns[1].winid, function()
            vim.cmd(("normal! %dGzo"):format(row))
        end)
    end

    -- two hunks with a 5-line gap between them
    local function gap_view(context)
        return View.new(model("1\n2\n3\n4\n5\n6\n7\n8\n9\n", "1\nX\n3\n4\n5\n6\n7\nY\n9\n"), {
            layout = "stacked",
            context = context or math.huge,
            deep_diff = { enabled = true },
        })
    end

    it("collapses context into a fold, and opens it again at full context", function()
        local v = gap_view()
        v:open()
        assert.are.equal(0, fold_count(v)) -- whole file: nothing folded
        v:set_context(1)
        assert.are.equal(1, fold_count(v)) -- the 5-line gap folds
        v:set_context(math.huge)
        assert.are.equal(0, fold_count(v))
        v:close()
    end)

    it("creates the collapsed region as a closed native fold the user can open", function()
        local v = gap_view(1)
        v:open()
        assert.are.equal("manual", vim.wo[v.columns[1].winid].foldmethod)
        -- buffer rows 5..7 are the foldable middle, collapsed to its start row
        assert.are.equal(5, foldclosed(v, 5))
        open_fold(v, 5)
        assert.are.equal(-1, foldclosed(v, 5))
        v:close()
    end)

    it("builds no native folds at whole-file context", function()
        local v = gap_view()
        v:open()
        local level = vim.api.nvim_win_call(v.columns[1].winid, function()
            return vim.fn.foldlevel(5)
        end)
        assert.are.equal(0, level)
        v:close()
    end)

    it("keeps an opened fold open across a context change", function()
        local v = gap_view()
        v:open()
        v:set_context(1) -- folds the 5-line gap
        open_fold(v, real_fold(v).first)
        assert.are.equal(-1, foldclosed(v, real_fold(v).first))
        v:set_context(0) -- narrows further: same gap, wider fold, range shifts
        assert.are.equal(-1, foldclosed(v, real_fold(v).first))
        v:close()
    end)

    -- the gap_view file at context 1, with its one fold opened
    local function opened_fold_view()
        local v = gap_view(1)
        v:open()
        open_fold(v, 5)
        return v
    end

    local function other_file()
        return diff.build({
            path = "y",
            old_rev = "A",
            new_rev = "B",
            old_text = "a\nb\nc\nd\ne\nf\ng\nh\ni\n",
            new_text = "a\nB\nc\nd\ne\nf\ng\nH\ni\n",
        })
    end

    it("opens a file it hasn't shown yet with every fold closed", function()
        local v = opened_fold_view()
        v:set_source(other_file())
        local fold_row = real_fold(v).first
        assert.are.equal(fold_row, foldclosed(v, fold_row))
        v:close()
    end)

    it("reopens a file's opened folds on coming back to it", function()
        local v = opened_fold_view()
        local x = v.model
        v:set_source(other_file())
        v:set_source(x)
        assert.are.equal(-1, foldclosed(v, real_fold(v).first))
        v:close()
    end)

    it("keeps a fold closed on coming back once it was closed again", function()
        local v = opened_fold_view()
        local x = v.model
        v:set_source(other_file())
        v:set_source(x)
        vim.api.nvim_win_call(v.columns[1].winid, function()
            vim.cmd("normal! 5Gzc")
        end)
        v:set_source(other_file())
        v:set_source(x)
        assert.are.equal(5, foldclosed(v, 5))
        v:close()
    end)

    it("remembers each diff of a file apart", function()
        local v = opened_fold_view()
        local ab = v.model
        local bc = diff.build({
            path = "x",
            old_rev = "B",
            new_rev = "C",
            old_text = ab.new_text,
            new_text = "1\nX\n3\n4\n5\n6\n7\nY2\n9\n",
        })
        v:set_source(bc)
        assert.are.equal(real_fold(v).first, foldclosed(v, real_fold(v).first))
        v:set_source(ab)
        assert.are.equal(-1, foldclosed(v, real_fold(v).first))
        v:set_source(bc)
        assert.are.equal(real_fold(v).first, foldclosed(v, real_fold(v).first))
        v:close()
    end)

    it("keeps an opened fold open across a layout toggle", function()
        local v = opened_fold_view()
        v:toggle_layout() -- -> split
        for ci in ipairs(v.columns) do
            assert.are.equal(-1, foldclosed(v, real_fold(v).first, ci))
        end
        v:toggle_layout() -- -> stacked
        assert.are.equal(-1, foldclosed(v, real_fold(v).first))
        v:close()
    end)

    it("keeps an opened fold open when the same file is re-sourced", function()
        local v = opened_fold_view()
        v:set_source(model("1\n2\n3\n4\n5\n6\n7\n8\n9\n", "1\nX\n3\n4\n5\n6\n7\nZ\n9\n"))
        assert.are.equal(-1, foldclosed(v, real_fold(v).first))
        v:close()
    end)

    -- hunks X, Y, Z with a 5-line gap before each of Y and Z, at context 1
    local function three_hunk_view()
        return View.new(
            model(
                "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n",
                "1\nX\n3\n4\n5\n6\n7\nY\n9\n10\n11\n12\n13\nZ\n15\n"
            ),
            {
                layout = "stacked",
                context = 1,
                deep_diff = { enabled = true },
                can_stage = true,
                staging = {
                    revert = function()
                        return true
                    end,
                    refresh = function() end,
                },
            }
        ):open()
    end

    local function row_of(v, text)
        for i, l in ipairs(vim.api.nvim_buf_get_lines(v.columns[1].bufnr, 0, -1, false)) do
            if l == text then
                return i
            end
        end
    end

    local function foldclosed_at(v, text)
        return foldclosed(v, row_of(v, text))
    end

    local function revert_at(v, text)
        local confirm = vim.fn.confirm
        vim.fn.confirm = function()
            return 1
        end
        finally(function()
            vim.fn.confirm = confirm
        end)
        vim.api.nvim_set_current_win(v.columns[1].winid)
        vim.api.nvim_win_set_cursor(0, { row_of(v, text), 0 })
        v:revert_hunk()
    end

    it("keeps an opened fold open when a hunk above it is reverted", function()
        local v = three_hunk_view()
        open_fold(v, row_of(v, "11"))
        revert_at(v, "X") -- the Y..Z gap renumbers from 2 to 1
        assert.are.equal(2, #v.model.hunks)
        assert.are.equal(-1, foldclosed_at(v, "11"))
        assert.are.equal(row_of(v, "1"), foldclosed_at(v, "4")) -- the leading run, now folded
        v:close()
    end)

    it("keeps an opened fold open when a hunk below it is reverted", function()
        local v = three_hunk_view()
        open_fold(v, row_of(v, "5"))
        revert_at(v, "Z")
        assert.are.equal(2, #v.model.hunks)
        assert.are.equal(-1, foldclosed_at(v, "5"))
        assert.are.equal(row_of(v, "10"), foldclosed_at(v, "11")) -- the joined trailing run
        v:close()
    end)

    it("keeps the folds on screen when told to, even onto another diff", function()
        -- staging the last unstaged hunk: the index takes the worktree text and the
        -- view moves to HEAD..INDEX, holding the cursor
        local v = three_hunk_view()
        open_fold(v, row_of(v, "11"))
        v:set_source(
            diff.build({
                path = "x",
                old_rev = "HEAD",
                new_rev = "INDEX",
                old_text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n16\n",
                new_text = v.model.new_text,
            }),
            nil,
            { focus_line = 11, keep_folds = true }
        )
        assert.are.equal(-1, foldclosed_at(v, "11"))
        v:close()
    end)

    it("brings back a diff's own folds when only the cursor is held", function()
        local v = opened_fold_view()
        local x = v.model
        v:set_source(other_file())
        v:set_source(x, nil, { focus_line = 6 })
        assert.are.equal(-1, foldclosed(v, real_fold(v).first))
        v:close()
    end)

    it("closes an opened fold when another diff of the same file is sourced", function()
        -- the next commit in a file's history, and the file's other staging pair
        for _, revs in ipairs({ { "B", "C" }, { "B", "WORKTREE" } }) do
            local v = three_hunk_view()
            open_fold(v, row_of(v, "11"))
            v:set_source(diff.build({
                path = "x",
                old_rev = revs[1],
                new_rev = revs[2],
                old_text = v.model.new_text,
                new_text = "1\nX2\n3\n4\n5\n6\n7\nY2\n9\n10\n11\n12\n13\nZ2\n15\n",
            }))
            assert.are.equal(row_of(v, "10"), foldclosed_at(v, "11"))
            v:close()
        end
    end)

    it("keeps an opened stretch open when a re-read drops a hunk above it", function()
        local v = three_hunk_view()
        open_fold(v, row_of(v, "11"))
        v:set_source(model(v.model.old_text, "1\n2\n3\n4\n5\n6\n7\nY\n9\n10\n11\n12\n13\nZ\n15\n"))
        assert.are.equal(2, #v.model.hunks)
        assert.are.equal(-1, foldclosed_at(v, "11"))
        assert.are.equal(row_of(v, "1"), foldclosed_at(v, "4")) -- the new leading run
        v:close()
    end)

    it("keeps an opened stretch open when only the old side changes", function()
        -- a stage from outside differ: the index takes X, the worktree is untouched
        local v = three_hunk_view()
        open_fold(v, row_of(v, "11"))
        v:set_source(model("1\nX\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n", v.model.new_text))
        assert.are.equal(-1, foldclosed_at(v, "11"))
        v:close()
    end)

    it("closes every fold when a re-read changes both sides", function()
        local v = three_hunk_view()
        open_fold(v, row_of(v, "11"))
        v:set_source(
            model(
                "1\nX\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n",
                "1\nX\n3\n4\n5\n6\n7\nY\n9\n10\n11\n12\n13\nZ\n16\n"
            )
        )
        assert.are.equal(row_of(v, "10"), foldclosed_at(v, "11"))
        v:close()
    end)

    -- 30 lines named l1..l30, with `edits` swapped in by line number
    local function numbered(edits)
        local out = {}
        for i = 1, 30 do
            out[i] = edits[i] or ("l" .. i)
        end
        return table.concat(out, "\n") .. "\n"
    end

    local function numbered_view(edits)
        return View.new(model(numbered({}), numbered(edits)), {
            layout = "stacked",
            context = 1,
            deep_diff = { enabled = true },
        }):open()
    end

    it("keeps the opened stretch open when a re-read moves the hunks around it", function()
        local v = numbered_view({ [2] = "X", [8] = "Y", [14] = "Z" })
        open_fold(v, row_of(v, "l11"))
        -- X undone and W added: still three hunks, but l9..l13 now comes first
        v:set_source(model(numbered({}), numbered({ [8] = "Y", [14] = "Z", [24] = "W" })))
        assert.are.equal(-1, foldclosed_at(v, "l11"))
        assert.are.equal(row_of(v, "l16"), foldclosed_at(v, "l19"))
        v:close()
    end)

    it("keeps both halves open when a re-read splits an opened stretch", function()
        local v = numbered_view({ [2] = "X", [20] = "Y" })
        open_fold(v, row_of(v, "l11"))
        v:set_source(model(numbered({}), numbered({ [2] = "X", [11] = "M", [20] = "Y" })))
        assert.are.equal(-1, foldclosed_at(v, "l6"))
        assert.are.equal(-1, foldclosed_at(v, "l15"))
        assert.are.equal(row_of(v, "l22"), foldclosed_at(v, "l25")) -- never opened
        v:close()
    end)

    it("reopens a file's folds after it was edited while away", function()
        local v = three_hunk_view()
        open_fold(v, row_of(v, "11"))
        local old_text = v.model.old_text
        v:set_source(other_file())
        v:set_source(model(old_text, "1\n2\n3\n4\n5\n6\n7\nY\n9\n10\n11\n12\n13\nZ\n15\n"))
        assert.are.equal(-1, foldclosed_at(v, "11"))
        v:close()
    end)

    it(
        "keeps the right fold open when an earlier gap vanishes entirely at wider context",
        function()
            -- a 2-line gap then a 10-line gap. context=2 absorbs the 2-line gap entirely
            -- (absent from col.folds), so the 10-line gap's fold moves up the list
            local v = View.new(
                model(
                    "1\ng1\ng2\n2\nh1\nh2\nh3\nh4\nh5\nh6\nh7\nh8\nh9\nh10\n3\n",
                    "X\ng1\ng2\nY\nh1\nh2\nh3\nh4\nh5\nh6\nh7\nh8\nh9\nh10\nZ\n"
                ),
                { layout = "stacked", context = 0, deep_diff = { enabled = true } }
            )
            v:open()
            assert.are.equal(2, fold_count(v)) -- both gaps are real folds at context=0

            open_fold(v, nth_real_fold(v, 2).first)
            assert.are.equal(-1, foldclosed(v, nth_real_fold(v, 2).first))

            v:set_context(2) -- the 2-line gap is fully absorbed as context and disappears
            assert.are.equal(1, fold_count(v)) -- only the big gap's fold remains
            assert.are.equal(-1, foldclosed(v, real_fold(v).first))
            v:close()
        end
    )

    it("keeps an untouched fold closed after a context change", function()
        local v = gap_view()
        v:open()
        v:set_context(1)
        v:set_context(0) -- shifts the fold's range; it was never opened
        local fold_row = real_fold(v).first
        assert.are.equal(fold_row, foldclosed(v, fold_row))
        v:close()
    end)

    it("widens/narrows by one", function()
        local v = gap_view()
        v:open()
        v:set_context(2)
        v:adjust_context(-1)
        assert.are.equal(1, v.context)
        v:adjust_context(1)
        assert.are.equal(2, v.context)
        v:close()
    end)

    it("narrows down from whole file, and won't widen past it", function()
        local v = gap_view()
        v:open()
        v:adjust_context(1) -- already whole file, nothing wider to go to
        assert.are.equal(math.huge, v.context)
        v:adjust_context(-1) -- seeds a finite context, so d- works from a fresh open
        assert.are.equal(10, v.context)
        v:adjust_context(-1) -- and steps normally from there
        assert.are.equal(9, v.context)
        v:close()
    end)
end)

describe("view re-source", function()
    it("set_source swaps the file in place, reusing the column buffer", function()
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf = v.columns[1].bufnr
        v:set_source(model("x\ny\n", "x\nY\n"))
        assert.are.equal(buf, v.columns[1].bufnr) -- same buffer, re-rendered
        assert.are.same({ "x", "y", "Y" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        v:close()
    end)

    it("names the stacked buffer differ://<path> and renames on re-source", function()
        local function named(path)
            return diff.build({
                path = path,
                old_rev = "HEAD",
                new_rev = "WORKTREE",
                old_text = "a\n",
                new_text = "a\nb\n",
            })
        end
        local v = View.new(named("lua/a.lua"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf = v.columns[1].bufnr
        local name = vim.api.nvim_buf_get_name(buf)
        -- clean name: scheme + path only, no revs/side noise
        assert.is_truthy(name:find("differ://lua/a.lua", 1, true))
        assert.are.equal("a.lua", vim.fn.fnamemodify(name, ":t")) -- statusline shows the basename

        v:set_source(named("lua/b.lua"))
        assert.is_truthy(vim.api.nvim_buf_get_name(buf):find("differ://lua/b.lua", 1, true))
        v:close()
    end)

    it("disambiguates a split's two columns with an old/new segment", function()
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        assert.is_truthy(
            vim.api.nvim_buf_get_name(v.columns[1].bufnr):find("differ://old/x", 1, true)
        )
        assert.is_truthy(
            vim.api.nvim_buf_get_name(v.columns[2].bufnr):find("differ://new/x", 1, true)
        )
        v:close()
    end)

    it(
        "uses a private filetype, exposing the source filetype as a buffer var, with native syntax off",
        function()
            local function named(path)
                return diff.build({
                    path = path,
                    old_rev = "A",
                    new_rev = "B",
                    old_text = "x\n",
                    new_text = "x\ny\n",
                })
            end
            local v = View.new(named("foo.lua"), {
                layout = "stacked",
                context = math.huge,
                deep_diff = { enabled = true },
            })
            v:open()
            local buf = v.columns[1].bufnr
            -- a private filetype so foreign `FileType <lang>` consumers (lsp, lint) don't attach
            assert.are.equal("differdiff", vim.bo[buf].filetype)
            assert.are.equal("lua", vim.b[buf].differ_filetype) -- source filetype for a lualine label
            assert.are.equal("OFF", vim.bo[buf].syntax) -- differ paints its own syntax pass
            v:set_source(named("bar.py")) -- the source-filetype var tracks the re-sourced file
            assert.are.equal("differdiff", vim.bo[buf].filetype)
            assert.are.equal("python", vim.b[buf].differ_filetype)
            v:close()
        end
    )

    it("holds the cursor near the prior hunk when re-sourced with a focus_line", function()
        -- two hunks: line 2 (b->B) and line 8 (h->H)
        local old, new = "a\nb\nc\nd\ne\nf\ng\nh\n", "a\nB\nc\nd\ne\nf\ng\nH\n"
        local v = View.new(model(old, new), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local win = v.columns[1].winid

        -- a bare re-source jumps to the first hunk (row 2: the deleted "b")
        v:set_source(model(old, new))
        assert.are.equal(2, vim.api.nvim_win_get_cursor(win)[1])

        -- park on the second hunk's new line, capture it, re-source preserving it: the
        -- cursor holds on that exact line (row 10, the "H"), not the hunk's top (row 9)
        vim.api.nvim_win_set_cursor(win, { 10, 0 })
        local line = v:cursor_new_line()
        assert.are.equal(8, line) -- the new-side line under the cursor ("H")
        v:set_source(model(old, new), nil, { focus_line = line })
        assert.are.equal(10, vim.api.nvim_win_get_cursor(win)[1]) -- exact line, not row 9
        v:close()
    end)

    it("focuses the exact changed line on re-source, not the hunk's top", function()
        -- one multi-line hunk: new-side lines 2,3,4 (B,C,D) all changed
        local old, new = "a\nb\nc\nd\ne\n", "a\nB\nC\nD\ne\n"
        local v = View.new(model(old, new), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local col = v.columns[1]
        v:focus_new_line(4, true) -- the "D" line, deep in the hunk
        local cur = vim.api.nvim_win_get_cursor(col.winid)[1]
        assert.are.equal(col.map.from_new[4], cur) -- landed on D's row exactly
        assert.is_true(cur > col.map.from_new[2]) -- below the top of the new block
        v:close()
    end)

    it("carries the cursor column across a re-source", function()
        -- what the worktree watcher does after a `:w`: read the position, re-source,
        -- put the cursor back. the column has to survive that, not reset to 0
        local old, new = "a\nb\nc\n", "a\nBETA CHANGED\nc\n"
        local v = View.new(model(old, new), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local col = v.columns[1]
        local row = col.map.from_new[2]
        vim.api.nvim_win_set_cursor(col.winid, { row, 6 })
        local line, ccol = v:cursor_new_line()
        assert.are.equal(2, line)
        assert.are.equal(6, ccol)
        v:set_source(model(old, new), nil, { focus_line = line, focus_col = ccol })
        assert.are.same({ row, 6 }, vim.api.nvim_win_get_cursor(col.winid))
        v:close()
    end)

    it("reports no column when the cursor sits on a row with no new-side line", function()
        -- a deleted row maps forward to a different new-side line, so its column would
        -- land at an arbitrary offset in unrelated text; the edit verbs drop it too
        local old, new = "a\nDELETED\nc\n", "a\nc\n"
        local v = View.new(model(old, new), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local col = v.columns[1]
        local deleted_row = col.map.from_old[2]
        vim.api.nvim_win_set_cursor(col.winid, { deleted_row, 4 })
        local _, ccol = v:cursor_new_line()
        assert.are.equal(0, ccol)
        v:close()
    end)

    it("holds the origin column on an exact landing, clamped to the line", function()
        -- opening on a changed line should keep the column you were reading at, not
        -- reset to the start of the line
        local old, new = "a\nb\nc\n", "a\nBETA CHANGED\nc\n"
        local v = View.new(model(old, new), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local col = v.columns[1]
        v:focus_new_line(2, true, 6)
        assert.are.same({ col.map.from_new[2], 6 }, vim.api.nvim_win_get_cursor(col.winid))
        -- a column past the rendered text clamps rather than failing the set
        v:focus_new_line(2, true, 999)
        assert.are.same(
            { col.map.from_new[2], #"BETA CHANGED" - 1 },
            vim.api.nvim_win_get_cursor(col.winid)
        )
        -- no column supplied behaves as before
        v:focus_new_line(2, true)
        assert.are.same({ col.map.from_new[2], 0 }, vim.api.nvim_win_get_cursor(col.winid))
        v:close()
    end)

    it("drops the origin column when it snaps to a different line", function()
        -- the fallback lands on the nearest hunk, so the old column means nothing there
        local old, new = "a\nb\nc\nd\ne\n", "a\nB\nC\nD\ne\n"
        local v = View.new(model(old, new), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local col = v.columns[1]
        v:focus_new_line(5, true, 1) -- an unchanged context line, with a column
        assert.are.equal(0, vim.api.nvim_win_get_cursor(col.winid)[2])
        v:close()
    end)

    it("snaps an unchanged origin line to the nearest hunk, not the context row", function()
        -- the change is at lines 2-4 (B,C,D); line 5 ("e") is an unchanged context line
        local old, new = "a\nb\nc\nd\ne\n", "a\nB\nC\nD\ne\n"
        local v = View.new(model(old, new), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local col = v.columns[1]
        v:focus_new_line(5, true) -- parked on the "e" context line below the hunk
        local cur = vim.api.nvim_win_get_cursor(col.winid)[1]
        assert.is_not_nil(col.map.lines[cur].hunk) -- landed on the hunk, not the context row
        assert.are_not.equal(col.map.from_new[5], cur)
        v:close()
    end)

    it("origin-open can snap to a later hunk, not the file's first", function()
        -- two far-apart changes; an origin line parked next to the second one must
        -- snap to IT, not fall back to the first hunk in the file. this is the
        -- open-on-origin path (`:Differ` invoked from inside a changed file): it
        -- deliberately does not land on "the first hunk" the way a plain ]c-driven
        -- file switch does, so a subsequent ]c can correctly find no hunk left in
        -- this file and flow to the next one instead of appearing to skip a hunk
        local old = "a\nOLD_A\nctx1\nctx2\nctx3\nctx4\nctx5\nOLD_B\nz\n"
        local new = "a\nNEW_A\nctx1\nctx2\nctx3\nctx4\nctx5\nNEW_B\nz\n"
        local v = View.new(model(old, new), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local col = v.columns[1]
        assert.are.equal(2, #v.model.hunks)

        v:focus_new_line(7, true) -- "ctx5", the unchanged line right above NEW_B
        local cur = vim.api.nvim_win_get_cursor(col.winid)[1]
        assert.are.equal(2, col.map.lines[cur].hunk) -- snapped to the second hunk, not the first

        -- from there, ]c must not wrap back to the first hunk: nothing left after
        -- the second hunk in this file, so the cursor stays put (a real caller with
        -- a panel/next file would flow out instead)
        v:goto_hunk("next")
        assert.are.equal(cur, vim.api.nvim_win_get_cursor(col.winid)[1])
        v:close()
    end)
end)

describe("view jump-to-file", function()
    local function write(dir, name, text)
        vim.fn.mkdir(dir, "p")
        local fd = assert(io.open(dir .. "/" .. name, "w"))
        fd:write(text)
        fd:close()
    end

    it("opens the real file at the mapped line and tears the view down", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        write(dir, "f.txt", "a\nB\nc\n")
        local m = diff.build({
            path = "f.txt",
            old_rev = "HEAD",
            new_rev = "WORKTREE",
            old_text = "a\nb\nc\n",
            new_text = "a\nB\nc\n",
            root = dir,
        })
        local v =
            View.new(m, { layout = "stacked", context = math.huge, deep_diff = { enabled = true } })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        -- cursor on the added "B" (buffer line 3 -> new-side line 2)
        vim.api.nvim_win_set_cursor(win, { 3, 0 })
        v:jump_to_file()

        local cur = vim.api.nvim_get_current_buf()
        assert.are.equal("f.txt", vim.fn.fnamemodify(vim.api.nvim_buf_get_name(cur), ":t"))
        assert.are.equal("", vim.bo[cur].buftype) -- a real file, not the synthetic buffer
        assert.are.same({ "a", "B", "c" }, vim.api.nvim_buf_get_lines(cur, 0, -1, false))
        assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
        assert.is_false(vim.api.nvim_buf_is_valid(buf)) -- the diff buffer is gone
        -- differ's custom gutter is shed, so the real file's line numbers render
        assert.are.equal("", vim.wo[win].statuscolumn)
    end)

    it("notifies and stays put for a source with no root", function()
        local v = View.new(model("a\nb\n", "a\nB\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf = v.columns[1].bufnr
        v:jump_to_file()
        assert.is_true(vim.api.nvim_buf_is_valid(buf)) -- still open: no file-backed source
        v:close()
    end)

    it(
        "switches to an already-loaded, unsaved real-file buffer rather than :edit-reloading it",
        function()
            vim.cmd("silent! only")
            local dir = vim.fn.tempname()
            write(dir, "f.txt", "a\nb\nc\n")
            local function build()
                return diff.build({
                    path = "f.txt",
                    old_rev = "HEAD",
                    new_rev = "WORKTREE",
                    old_text = "a\nb\nc\n",
                    new_text = "a\nb\nc\n",
                    root = dir,
                })
            end
            local v1 = View.new(
                build(),
                { layout = "stacked", context = math.huge, deep_diff = { enabled = true } }
            )
            v1:open()
            v1:jump_to_file() -- first jump: loads the real file fresh

            -- edit the real buffer and leave it unsaved, as `de` -> type -> (no :w) would
            local realbuf = vim.api.nvim_get_current_buf()
            vim.api.nvim_buf_set_lines(realbuf, 1, 2, false, { "B" })
            assert.is_true(vim.bo[realbuf].modified)

            -- a second differ session over the same file, then jump_to_file again: must
            -- not try to :edit (reload) the dirty buffer, which would raise E37
            local v2 = View.new(
                build(),
                { layout = "stacked", context = math.huge, deep_diff = { enabled = true } }
            )
            v2:open()
            assert.has_no.errors(function()
                v2:jump_to_file()
            end)

            assert.are.equal(realbuf, vim.api.nvim_get_current_buf()) -- reused, not reloaded
            assert.is_true(vim.bo[realbuf].modified) -- unsaved edit survived
            assert.are.same({ "a", "B", "c" }, vim.api.nvim_buf_get_lines(realbuf, 0, -1, false))
        end
    )
end)

describe("view de / df on a file that can't be read", function()
    -- run `fn` with `abs` unreadable, putting its permissions back after
    local function unreadable(abs, fn)
        vim.fn.setfperm(abs, "---------")
        local ok, err = pcall(fn)
        vim.fn.setfperm(abs, "rw-r--r--")
        assert(ok, err)
    end
    local function not_on_disk()
        for _, n in ipairs(_G.notifs) do
            if n.msg:find("is not on disk", 1, true) then
                return true
            end
        end
        return false
    end

    it("de opens it rather than calling it not on disk", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        write(dir, "f.txt", "a\nB\nc\n")
        local v = View.new(worktree_model(dir, "f.txt", "a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        vim.api.nvim_win_set_cursor(v.columns[1].winid, { 3, 0 })
        _G.notifs = {}
        unreadable(dir .. "/f.txt", function()
            v:jump_to_file()
        end)
        local cur = vim.api.nvim_get_current_buf()
        assert.are.equal(
            vim.fn.resolve(dir .. "/f.txt"),
            vim.fn.resolve(vim.api.nvim_buf_get_name(cur))
        )
        assert.is_true(vim.bo[cur].readonly)
        assert.is_false(not_on_disk())
        vim.cmd("bwipeout!")
    end)

    it("df on a staged diff opens it with no line to carry to", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        write(dir, "f.txt", "a\nB\nc\n")
        local v = View.new(
            diff.build({
                path = "f.txt",
                old_rev = "HEAD",
                new_rev = "INDEX",
                old_text = "a\nb\nc\n",
                new_text = "a\nB\nc\n",
                root = dir,
            }),
            { layout = "stacked", context = math.huge, deep_diff = { enabled = true } }
        )
        v:open()
        vim.api.nvim_win_set_cursor(v.columns[1].winid, { 3, 0 })
        _G.notifs = {}
        unreadable(dir .. "/f.txt", function()
            v:edit_file()
        end)
        assert.is_truthy(v.edit_win)
        local buf = vim.api.nvim_win_get_buf(v.edit_win)
        assert.are.equal(
            vim.fn.resolve(dir .. "/f.txt"),
            vim.fn.resolve(vim.api.nvim_buf_get_name(buf))
        )
        assert.is_false(not_on_disk())
        v:close()
        vim.cmd("silent! bwipeout! " .. buf)
    end)

    it("de on a file deleted from disk still warns", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        local v = View.new(worktree_model(dir, "gone.txt", "a\n", ""), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf = v.columns[1].bufnr
        _G.notifs = {}
        v:jump_to_file()
        assert.is_true(vim.api.nvim_buf_is_valid(buf)) -- the diff stays open
        assert.is_true(not_on_disk())
        v:close()
    end)
end)

describe("view edit-in-review", function()
    it("opens the real file in a kept-alive window at the mapped line", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        write(dir, "f.txt", "a\nB\nc\n")
        local v = View.new(worktree_model(dir, "f.txt", "a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local diff_buf, diff_win = v.columns[1].bufnr, v.columns[1].winid
        vim.api.nvim_win_set_cursor(diff_win, { 3, 0 }) -- the added "B" (new-side line 2)
        v:edit_file()

        assert.is_truthy(v.edit_win)
        assert.is_true(vim.api.nvim_win_is_valid(v.edit_win))
        assert.are_not.equal(diff_win, v.edit_win) -- a separate window, not the diff's
        local cur = vim.api.nvim_get_current_buf()
        assert.are.equal("f.txt", vim.fn.fnamemodify(vim.api.nvim_buf_get_name(cur), ":t"))
        assert.are.equal("", vim.bo[cur].buftype) -- the real file, editable
        assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1]) -- mapped to the new side
        assert.is_true(vim.api.nvim_buf_is_valid(diff_buf)) -- session kept: diff still alive
        v:close()
    end)

    it("also edits a staged (index) source", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        write(dir, "f.txt", "a\nB\nc\n")
        -- a staged diff is HEAD<->INDEX; the file on disk is still editable
        local m = diff.build({
            path = "f.txt",
            old_rev = "HEAD",
            new_rev = "INDEX",
            old_text = "a\nb\nc\n",
            new_text = "a\nB\nc\n",
            root = dir,
        })
        local v =
            View.new(m, { layout = "stacked", context = math.huge, deep_diff = { enabled = true } })
        v:open()
        v:edit_file()
        assert.is_truthy(v.edit_win)
        local cur = vim.api.nvim_get_current_buf()
        assert.are.equal("f.txt", vim.fn.fnamemodify(vim.api.nvim_buf_get_name(cur), ":t"))
        v:close()
    end)

    it("declines on a committed (rev) source", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        write(dir, "f.txt", "a\nB\nc\n")
        -- new side is a rev (B), not the file on disk, so editing must not open anything
        local m = diff.build({
            path = "f.txt",
            old_rev = "A",
            new_rev = "B",
            old_text = "a\nb\nc\n",
            new_text = "a\nB\nc\n",
            root = dir,
        })
        local v =
            View.new(m, { layout = "stacked", context = math.huge, deep_diff = { enabled = true } })
        v:open()
        local diff_buf = v.columns[1].bufnr
        v:edit_file()
        assert.is_nil(v.edit_win)
        assert.are.equal(diff_buf, vim.api.nvim_get_current_buf()) -- still on the diff
        v:close()
    end)

    it("releases an unsaved-free edit window when a different file is sourced", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        write(dir, "f.txt", "a\nB\nc\n")
        write(dir, "g.txt", "x\nY\nz\n")
        local v = View.new(worktree_model(dir, "f.txt", "a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        v:edit_file()
        local edit_win = v.edit_win
        assert.is_true(vim.api.nvim_win_is_valid(edit_win))

        v:set_source(worktree_model(dir, "g.txt", "x\ny\nz\n", "x\nY\nz\n"))
        assert.is_nil(v.edit_win) -- a file switch drops the stale edit window
        assert.is_false(vim.api.nvim_win_is_valid(edit_win))
        v:close()
    end)
end)

describe("view cursor-line overlay", function()
    local cursor_ns = vim.api.nvim_create_namespace("differ.cursorline")

    -- the overlay follows the window's cursorline, and nvim ships it off
    local had_cursorline, had_cursorlineopt
    before_each(function()
        had_cursorline, had_cursorlineopt = vim.o.cursorline, vim.o.cursorlineopt
        vim.o.cursorline = true
        vim.o.cursorlineopt = "both"
    end)
    after_each(function()
        vim.o.cursorline, vim.o.cursorlineopt = had_cursorline, had_cursorlineopt
    end)

    local CURSORLINE = {
        differCursorLine = true,
        differCursorLineAdd = true,
        differCursorLineDelete = true,
    }

    local function overlay_rows(buf)
        local rows = {}
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, cursor_ns, 0, -1, { details = true })) do
            if CURSORLINE[m[4].hl_group] then
                rows[#rows + 1] = m[2]
            end
        end
        return rows
    end

    -- the cursorline hl_group at 0-based `row`, or nil
    local function overlay_hl(buf, row)
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, cursor_ns, 0, -1, { details = true })) do
            if CURSORLINE[m[4].hl_group] and m[2] == row then
                return m[4].hl_group
            end
        end
    end

    it("paints one overlay on the cursor row and follows the cursor", function()
        vim.cmd("silent! only")
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        -- exactly one overlay, on the row the cursor opened at
        local cur = vim.api.nvim_win_get_cursor(win)[1] - 1
        assert.are.same({ cur }, overlay_rows(buf))

        vim.api.nvim_win_set_cursor(win, { 1, 0 })
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
        assert.are.same({ 0 }, overlay_rows(buf)) -- moved with the cursor
        v:close()
    end)

    -- a split view on the "b" -> "B" change with the cursor moved onto the change row
    local function split_on_change()
        vim.cmd("silent! only")
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local left, right = v.columns[1], v.columns[2]
        local row
        for i, line in ipairs(left.map.lines) do
            if line.kind == "old" then
                row = i - 1
                break
            end
        end
        assert.is_not_nil(row)
        vim.api.nvim_set_current_win(left.winid)
        vim.api.nvim_win_set_cursor(left.winid, { 1, 0 })
        vim.cmd("normal! " .. row .. "j") -- a normal command, so cursorbind moves the right column
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = left.bufnr })
        return v, left, right, row
    end

    it("paints both split columns on the shared row, each by its own kind", function()
        local v, left, right, row = split_on_change()
        assert.are.same({ row }, overlay_rows(left.bufnr))
        assert.are.same({ row }, overlay_rows(right.bufnr))
        assert.are.equal("differCursorLineDelete", overlay_hl(left.bufnr, row))
        assert.are.equal("differCursorLineAdd", overlay_hl(right.bufnr, row))
        v:close()
    end)

    it("keeps both split overlays while another window is focused", function()
        local v, left, right, row = split_on_change()
        vim.cmd("noautocmd botright new")
        vim.api.nvim_exec_autocmds("WinEnter", { buffer = left.bufnr }) -- leaving fires none of ours
        assert.are.same({ row }, overlay_rows(left.bufnr))
        assert.are.same({ row }, overlay_rows(right.bufnr))
        vim.cmd("noautocmd close")
        v:close()
    end)

    it("leaves a split column bare when its own window has cursorline off", function()
        local v, left, right, row = split_on_change()
        vim.wo[right.winid].cursorline = false
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = left.bufnr })
        assert.are.same({ row }, overlay_rows(left.bufnr))
        assert.are.same({}, overlay_rows(right.bufnr))
        v:close()
    end)

    it("tints the cursor overlay by the row's add/delete kind", function()
        vim.cmd("silent! only")
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        local line_hl = extmarks(buf)
        local add_row, del_row, ctx_row
        for row = 0, vim.api.nvim_buf_line_count(buf) - 1 do
            if line_hl[row] == "differLineAdd" then
                add_row = add_row or row
            elseif line_hl[row] == "differLineDelete" then
                del_row = del_row or row
            elseif line_hl[row] == nil then
                ctx_row = ctx_row or row
            end
        end
        assert.is_not_nil(add_row)
        assert.is_not_nil(del_row)

        local function hl_at(row)
            vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
            vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
            return overlay_hl(buf, row)
        end
        assert.are.equal("differCursorLineAdd", hl_at(add_row))
        assert.are.equal("differCursorLineDelete", hl_at(del_row))
        if ctx_row then
            assert.are.equal("differCursorLine", hl_at(ctx_row)) -- neutral off the change
        end
        v:close()
    end)

    it("falls back to a neutral overlay when cursorline_tint is false", function()
        vim.cmd("silent! only")
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
            cursorline_tint = false,
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        local line_hl = extmarks(buf)
        local chg_row
        for row = 0, vim.api.nvim_buf_line_count(buf) - 1 do
            if line_hl[row] == "differLineAdd" or line_hl[row] == "differLineDelete" then
                chg_row = row
                break
            end
        end
        assert.is_not_nil(chg_row)
        vim.api.nvim_win_set_cursor(win, { chg_row + 1, 0 })
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
        assert.are.equal("differCursorLine", overlay_hl(buf, chg_row)) -- no tint
        v:close()
    end)

    it("paints no overlay when cursorline is off", function()
        vim.cmd("silent! only")
        vim.o.cursorline = false
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        assert.are.same({}, overlay_rows(buf))

        vim.api.nvim_win_set_cursor(win, { 1, 0 })
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
        assert.are.same({}, overlay_rows(buf)) -- and stays clean as the cursor moves
        v:close()
    end)

    it("repaints when cursorline is toggled on the diff window mid-session", function()
        vim.cmd("silent! only")
        vim.o.cursorline = false
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        assert.are.same({}, overlay_rows(buf))

        -- a :setlocal cursorline inside the diff paints without a cursor move
        vim.api.nvim_set_option_value("cursorline", true, { scope = "local", win = win })
        local cur = vim.api.nvim_win_get_cursor(win)[1] - 1
        assert.are.same({ cur }, overlay_rows(buf))

        -- and turning it back off wipes the overlay already painted
        vim.api.nvim_set_option_value("cursorline", false, { scope = "local", win = win })
        assert.are.same({}, overlay_rows(buf))
        v:close()
    end)

    it("paints no overlay when cursorlineopt only highlights the number", function()
        vim.cmd("silent! only")
        vim.o.cursorlineopt = "number"
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        assert.are.same({}, overlay_rows(buf))

        vim.api.nvim_win_set_cursor(win, { 1, 0 })
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
        assert.are.same({}, overlay_rows(buf))
        v:close()
    end)

    it("paints the overlay for every cursorlineopt that highlights the line", function()
        vim.cmd("silent! only")
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        local cur = vim.api.nvim_win_get_cursor(win)[1] - 1
        for _, opt in ipairs({ "line", "screenline", "line,number", "number,screenline" }) do
            vim.api.nvim_set_option_value("cursorlineopt", opt, { scope = "local", win = win })
            assert.are.same({ cur }, overlay_rows(buf), opt)
        end
        v:close()
    end)

    it("repaints when cursorlineopt changes on the diff window mid-session", function()
        vim.cmd("silent! only")
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        local cur = vim.api.nvim_win_get_cursor(win)[1] - 1
        assert.are.same({ cur }, overlay_rows(buf))

        vim.api.nvim_set_option_value("cursorlineopt", "number", { scope = "local", win = win })
        assert.are.same({}, overlay_rows(buf))

        vim.api.nvim_set_option_value("cursorlineopt", "both", { scope = "local", win = win })
        assert.are.same({ cur }, overlay_rows(buf))
        v:close()
    end)
end)

describe("view close guard", function()
    local function two_windows()
        vim.cmd("silent! only")
        vim.cmd("new") -- a second window so the diff window is never the last one
    end

    it("tears the bare view down when its diff window is closed", function()
        two_windows()
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        vim.api.nvim_win_close(win, true) -- a user :q on the diff window
        vim.wait(500, function()
            return not vim.api.nvim_buf_is_valid(buf)
        end)
        assert.is_false(vim.api.nvim_buf_is_valid(buf)) -- the whole view tore down
        assert.are.equal(0, #v.columns)
    end)

    it("tears down but keeps the window when a buffer is swapped into the diff window", function()
        two_windows()
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        local buf, win = v.columns[1].bufnr, v.columns[1].winid
        local other = vim.api.nvim_create_buf(true, false) -- a file the user picks
        vim.api.nvim_win_set_buf(win, other) -- a picker / :edit into the diff window
        vim.wait(500, function()
            return not vim.api.nvim_buf_is_valid(buf)
        end)
        assert.is_false(vim.api.nvim_buf_is_valid(buf)) -- the diff tore down
        assert.are.equal(0, #v.columns)
        assert.is_true(vim.api.nvim_win_is_valid(win)) -- but the navigated window and
        assert.are.equal(other, vim.api.nvim_win_get_buf(win)) -- its buffer survive
    end)

    it("survives a layout toggle that closes one of its own windows", function()
        two_windows()
        local v = View.new(model("a\nb\nc\n", "a\nB\nc\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        assert.are.equal(2, #v.columns)
        v:toggle_layout() -- split -> stacked: closes the second column's window
        vim.wait(100) -- give any (wrongly) scheduled teardown a chance to fire
        assert.are.equal(1, #v.columns) -- still alive, just one column now
        assert.is_true(vim.api.nvim_buf_is_valid(v.columns[1].bufnr))
        v:close()
    end)
end)

describe("command router", function()
    local command = require("differ.command")

    it("dispatches layout + context against the current view", function()
        vim.cmd("silent! only")
        local v = View.new(model("1\n2\n3\n4\n5\n6\n7\n8\n9\n", "1\nX\n3\n4\n5\n6\n7\nY\n9\n"), {
            layout = "stacked",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        v:open()
        vim.api.nvim_set_current_win(v.columns[1].winid)
        assert.are.equal(v, View.current())

        command.dispatch({ "layout", "split" })
        assert.are.equal(2, #v.columns)

        command.dispatch({ "context", "1" })
        assert.are.equal(1, v.context)
        v:close()
    end)

    it("completes subcommands and values", function()
        local subs = command.complete("", "Differ ")
        table.sort(subs)
        assert.are.same({
            "base",
            "cache",
            "close",
            "context",
            "edit",
            "gofile",
            "layout",
            "log",
            "mergetool",
            "panel",
            "pr",
            "sidecar",
        }, subs)
        assert.are.same(
            { "split", "stacked" },
            (function()
                local v = command.complete("s", "Differ layout s")
                table.sort(v)
                return v
            end)()
        )
    end)
end)

-- a view's windows and buffers are its own, but the hooks and maps it hangs off them
-- aren't all reclaimed by a buffer delete: the cursor-line group outlives the buffer it
-- was keyed to, the zoom hook is global, and g? lands on the user's real file
describe("view teardown", function()
    -- nvim_get_autocmds errors on an unknown group and returns {} for an empty one,
    -- so a pcall is the existence check
    local function group_exists(name)
        return (pcall(vim.api.nvim_get_autocmds, { group = name }))
    end

    local function differ_bufs()
        local out = {}
        for _, b in ipairs(vim.api.nvim_list_bufs()) do
            local name = vim.api.nvim_buf_get_name(b)
            if vim.api.nvim_buf_is_valid(b) and name:find("differ://", 1, true) then
                out[#out + 1] = name:gsub(".*differ://", "differ://")
            end
        end
        table.sort(out)
        return out
    end

    -- differ.highlights is deliberately process-lifetime (one ColorScheme hook, registered
    -- on first use), so it isn't part of what a session has to give back
    local function differ_autocmds()
        local n = 0
        for _, ac in ipairs(vim.api.nvim_get_autocmds({})) do
            local g = ac.group_name
            if g and g:find("^differ%.") and g ~= "differ.highlights" then
                n = n + 1
            end
        end
        return n
    end

    local function differ_maps(buf)
        local out = {}
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
            if (m.desc or ""):find("differ", 1, true) then
                out[#out + 1] = m.lhs
            end
        end
        return out
    end

    local function open_view(dir)
        write(dir, "f.txt", "a\nB\nc\n")
        local v = View.new(worktree_model(dir, "f.txt", "a\nb\nc\n", "a\nB\nc\n"), {
            layout = "split",
            context = math.huge,
            deep_diff = { enabled = true },
        })
        return v:open()
    end

    it("leaves no buffers, hooks or maps behind after an open/close cycle", function()
        vim.cmd("silent! only")
        local bufs, autocmds = differ_bufs(), differ_autocmds()
        local v = open_view(vim.fn.tempname())
        local column_bufs = {}
        for _, col in ipairs(v.columns) do
            column_bufs[#column_bufs + 1] = col.bufnr
        end
        v:edit_file() -- the real file beside the diff: binds g? on a buffer we don't own
        local real = vim.api.nvim_get_current_buf()

        assert.is_true(#differ_bufs() > #bufs)
        assert.is_true(group_exists("differ.cursorline." .. column_bufs[1]))
        assert.are.same({ "g?" }, differ_maps(real))

        v:close()
        assert.are.same(bufs, differ_bufs())
        assert.are.equal(autocmds, differ_autocmds())
        assert.are.same({}, differ_maps(real)) -- the real file is the user's again
        for _, bufnr in ipairs(column_bufs) do
            assert.is_false(group_exists("differ.cursorline." .. bufnr))
        end
        assert.is_false(group_exists("differ.viewclose." .. v.id))
        assert.is_false(group_exists("differ.view.edit." .. v.id))
    end)

    describe("the edit window's g?", function()
        local function help_desc(buf)
            local m = vim.api.nvim_buf_call(buf, function()
                return vim.fn.maparg("g?", "n", false, true)
            end)
            return m.buffer == 1 and m.desc or nil
        end

        -- `f.txt` loaded ahead of the session with a buffer-local g? of its own
        local function file_with_map(dir, desc)
            write(dir, "f.txt", "a\nB\nc\n")
            vim.cmd.edit(vim.fn.fnameescape(dir .. "/f.txt"))
            local buf = vim.api.nvim_get_current_buf()
            vim.keymap.set("n", "g?", function() end, { buffer = buf, desc = desc })
            return buf
        end

        it("puts the file's own map back on teardown", function()
            vim.cmd("silent! only")
            local dir = vim.fn.tempname()
            local real = file_with_map(dir, "mine")
            local v = open_view(dir)
            v:edit_file()
            assert.are.equal(real, vim.api.nvim_get_current_buf())
            assert.are.equal("differ: keymap help", help_desc(real))

            v:close()
            assert.are.equal("mine", help_desc(real))
        end)

        it("keeps the file's own map as the one to restore across a re-arm", function()
            vim.cmd("silent! only")
            local dir = vim.fn.tempname()
            local real = file_with_map(dir, "mine")
            local v = open_view(dir)
            v:edit_file()
            local edit_win = vim.api.nvim_get_current_win()

            vim.keymap.del("n", "g?", { buffer = real }) -- taken off under us
            vim.cmd("wincmd p")
            vim.api.nvim_set_current_win(edit_win) -- focus fires the re-arm
            assert.are.equal("differ: keymap help", help_desc(real))

            v:close()
            assert.are.equal("mine", help_desc(real))
        end)

        it("leaves a map set over differ's mid-edit in place", function()
            vim.cmd("silent! only")
            local dir = vim.fn.tempname()
            local v = open_view(dir)
            v:edit_file()
            local real = vim.api.nvim_get_current_buf()
            vim.keymap.set("n", "g?", function() end, { buffer = real, desc = "later" })

            v:close()
            assert.are.equal("later", help_desc(real))
        end)
    end)

    it("drops the zoom-return hook when the session ends before the zoom tab", function()
        vim.cmd("silent! only")
        local v = open_view(vim.fn.tempname())
        v:edit_tab() -- the real file full-screen in its own tab, arming the return hook
        local zoom_tab = v.zoom_tab
        assert.is_true(group_exists("differ.view.zoom." .. v.id))

        v:close() -- the session ends first; the zoom tab is the user's, so it stays
        assert.is_false(group_exists("differ.view.zoom." .. v.id))
        assert.is_true(vim.api.nvim_tabpage_is_valid(zoom_tab))
        vim.api.nvim_set_current_tabpage(zoom_tab)
        if #vim.api.nvim_list_tabpages() > 1 then
            vim.cmd("tabclose") -- closing the view can have collapsed the invoking tab
        end
    end)

    it("keeps one edit-window hook across repeated edit-in-review, not one per file", function()
        vim.cmd("silent! only")
        local dir = vim.fn.tempname()
        local v = open_view(dir)
        local function win_closed_hooks()
            local grouped, ungrouped = 0, 0
            for _, ac in ipairs(vim.api.nvim_get_autocmds({ event = "WinClosed" })) do
                if ac.group then
                    grouped = grouped + 1
                else
                    ungrouped = ungrouped + 1
                end
            end
            return grouped, ungrouped
        end
        local before_grouped, before_ungrouped = win_closed_hooks()
        for i = 1, 3 do
            v:edit_file()
            -- an unsaved edit window is kept at release, so nothing closes it for us and
            -- its hook would sit there for the rest of the nvim session
            vim.api.nvim_buf_set_lines(0, 0, 0, false, { "unsaved " .. i })
            v:_release_edit_window()
        end
        local grouped, ungrouped = win_closed_hooks()
        assert.are.equal(before_ungrouped, ungrouped) -- nothing ungrouped to accrue
        assert.are.equal(before_grouped + 1, grouped) -- one hook, for the newest window
        v:close()
        assert.is_false(group_exists("differ.view.edit." .. v.id))
    end)
end)
