-- view lifecycle: own one derived buffer per render column, lay them into windows
-- (one for stacked, a scroll-bound pair for split), and hold each column's map.
-- buffers + maps are regenerated atomically on re-render; the gutter rail, the
-- diff highlight layer, and the treesitter syntax pass are refreshed from
-- the map; overlays are extmark-only

local render = require("differ.render")
local paint = require("differ.ui.paint")
local syntax = require("differ.syntax")
local statuscolumn = require("differ.ui.statuscolumn")
local nav = require("differ.nav")
local keymap = require("differ.util.keymap")
local bind = keymap.bind
local find_buf = require("differ.util.buf").find
local to_lines = require("differ.util.text").to_lines

local ns = vim.api.nvim_create_namespace("differ")
local staged_ns = vim.api.nvim_create_namespace("differ.staging")
local cursor_ns = vim.api.nvim_create_namespace("differ.cursorline")
-- dimmed deep-diff groups for staged hunks, keyed by rail kind (mirrors ui.paint)
local STAGED_LINE_HL = { old = "differStagedLineDelete", new = "differStagedLineAdd" }
local STAGED_WORD_HL = { old = "differStagedWordDelete", new = "differStagedWordAdd" }
-- options that decide how many screen rows a line takes; split rows only line up when
-- both columns share them
local WRAP_OPTIONS = { "wrap", "linebreak", "breakindent" }

local STATUSCOLUMN_EXPR = '%!v:lua.require("differ.ui.statuscolumn").render()'
local FOLDTEXT_EXPR = 'v:lua.require("differ.ui.foldtext").render()'
local CTRL_D = vim.api.nvim_replace_termcodes("<C-d>", true, false, true)
local CTRL_U = vim.api.nvim_replace_termcodes("<C-u>", true, false, true)
local ESC = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
-- where the first narrow step lands when coming down from whole-file, which has no
-- finite neighbour to decrement
local FULL_STEP_DOWN = 10
-- the display width the walk's last word gives to naming leftover files
local LEFTOVER_WIDTH = 40

local set_wo = require("differ.util.win").set_local
local on_disk = require("differ.util.fs").on_disk

---@type table<integer, differ.View> -- bufnr -> owning view, for command dispatch
local by_buf = {}

-- place the cursor at (line, col) in the current window, clamping the column to the
-- target line's length so a column past EOL doesn't fail the set and strand us at the
-- top of the file. used by de/df, which carry the diff cursor's column to the real file
---@param line integer
---@param col integer
local function place_cursor(line, col)
    local text = vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1] or ""
    pcall(vim.api.nvim_win_set_cursor, 0, { line, math.min(col, #text) })
    vim.cmd("normal! zz")
end

-- `lines` as text, ending the way `like` does: only a changed line moves a position
---@param lines string[]
---@param like string
---@return string
local function joined(lines, like)
    if #lines == 0 then
        return ""
    end
    return table.concat(lines, "\n") .. (like:sub(-1) == "\n" and "\n" or "")
end

-- `line` of text `a` carried to where it sits in text `b`, `b_count` lines long
---@return integer line, boolean unchanged
local function carry(a, b, b_count, line)
    local hunks = vim.text.diff(a, b, { result_type = "indices", algorithm = "histogram" })
    ---@cast hunks integer[][]
    return nav.carry_line(hunks, line, b_count)
end

-- monotonic per-view id, for a stable per-view augroup name (the close guard)
local view_seq = 0
local function next_id()
    view_seq = view_seq + 1
    return view_seq
end

-- the most recently laid-out view: only it owns the diff-window-close teardown. there
-- is one live session at a time, so a superseded view's stale WinClosed (window ids get
-- recycled) must not tear down a newer session
local armed_view = nil

---@class differ.ViewColumn
---@field bufnr integer
---@field winid integer|nil
---@field map differ.LineMap
---@field side differ.ColumnSide
---@field folds? differ.FoldRange[]

-- X on lines, and the revert it wrote, as select_worktree gives it; no revert where
-- the source re-reads the view itself
---@alias differ.view.RevertLines
---| fun(model: differ.DiffModel, lines: differ.model.Selection): boolean, boolean?, differ.DiffModel?

-- the hunk-staging capability the git frontend supplies per source. the view keeps its
-- diff frozen and reads staged state from `marks`, which the source keeps current;
-- `apply` stages one hunk (`reverse` unstages it) and returns ok, and `refresh`
-- repaints the panel counts once after a single toggle or a whole S/U batch.
-- `apply` and `revert` are independently optional, and each one's absence gates its own
-- keys rather than the whole capability. `revert` throws a hunk away instead of moving
-- it between index and worktree. `revert_label` names the consequence for a file whose
-- whole content is one hunk, where reverting isn't a partial act: the frontend knows
-- what it will do to the file, the view words the question
---@class differ.view.Staging
---@field initial? differ.model.HunkState  -- a whole-file source: where it starts
-- `whole_file` stages as a unit: the keys act on the file, and its diff shares one
-- staged-state slot
---@field whole_file? boolean
-- `apply` takes a nil hunk on a whole-file source, which ignores it
-- the second return says the op refused because this hunk can't move on its own, as
-- against a failure: the source has named the view that can take it whole
---@field apply? fun(model: differ.DiffModel, hunk: differ.Hunk|nil, reverse: boolean): boolean, boolean|nil
---@field apply_lines? fun(model: differ.DiffModel, lines: differ.model.Selection, reverse: boolean): boolean, boolean?
---@field revert? fun(model: differ.DiffModel, idx: integer): boolean
---@field revert_lines? differ.view.RevertLines
---@field refuses_revert? fun(model: differ.DiffModel, idx: integer): boolean  -- said why, before X's prompt
---@field refuses_revert_lines? fun(model: differ.DiffModel, lines: differ.model.Selection): boolean  -- said why
---@field revert_label? string  -- e.g. "deletes the file"
---@field no_revert? string  -- why X does nothing here, in place of the default refusal
---@field no_revert_lines? string  -- why X on a selection does nothing here
---@field no_stage? string  -- why s and S do nothing here, in place of the default refusal
---@field no_stage_lines? string  -- why s / u on a selection do nothing here
---@field refresh fun()
---@field marks? differ.model.Marks  -- HEAD<->worktree source: which lines the index holds, kept current by the source
---@field hidden? boolean  -- HEAD<->worktree source: some staged content isn't on screen
---@field hidden_in? integer[]  -- the hunks marked `!`: they touch staged content the whole change can't show
---@field toggle_local? fun()  -- a partly staged file: swap between the whole change and its local view
---@field no_local? string  -- why dw does nothing here, in place of the default
---@field leave? fun()  -- a frozen view: back to the whole change, whose new side is the file to edit
---@field badge? string  -- winbar tag naming a view that isn't the whole change
---@field unstage_hidden? fun(idx: integer): boolean  -- u on a `!` hunk: drop the staged change it undoes
-- `unheld` says u on slot `idx`, or U when it's nil, drops staged content neither HEAD
-- nor the file holds, so the key confirms first
---@field unheld? fun(model: differ.DiffModel, idx: integer|nil): boolean
---@field drops_entry? boolean  -- an add: its one hunk is the file, and u takes it out of the index
---@field confirm_stage? fun(): string|nil  -- read at the keypress: the prompt s and S ask first, `%s` the path
-- `drop_scope` names the lines u on `!` hunk `idx` takes back, when wider than the hunk
---@field drop_scope? fun(idx: integer): string|nil
-- `set_all` runs S / U on the whole file at once, and says whether the index moved
-- the second return says the op refused (a stale drawing, an unreadable index), as
-- against there being nothing to move
---@field set_all? fun(model: differ.DiffModel, staged: boolean): boolean, boolean|nil

---@class differ.View
---@field columns differ.ViewColumn[]
---@field model differ.DiffModel
---@field layout differ.Layout
---@field context number
---@field counter boolean  -- hunk-counter winbar on the diff windows
---@field cursorline_tint boolean  -- tint the cursor line by add/delete kind
---@field deep_diff table
---@field keymaps table
---@field can_stage boolean  -- session-level: bind s/u (worktree-status panels)
---@field staging differ.view.Staging|nil  -- per-source capability (nil off-side)
---@field commit_preview fun()|nil  -- session-level: ds flips the panel's listing
---@field fold_memory table<string, differ.view.OpenedFolds>  -- diff_key -> its open folds when last left
---@field marks differ.model.Marks  -- which lines the index holds; hunk state rolls up from it
---@field stuck table<string, table<integer, boolean>>  -- hunks a key refused to move, by the state it wanted
---@field extra_keymaps differ.panel.ExtraMap[]|nil  -- session-supplied buffer maps (pr unviewed nav)
---@field on_rerender fun()|nil  -- session hook after a re-render, to re-apply overlays (pr threads)
---@field on_cursor fun()|nil  -- session hook on cursor move in a diff window (pr thread cursor-expand)
---@field on_repurpose fun(buf: integer): boolean|nil  -- claim a buffer swapped into diff window; true skips teardown
---@field edit_win integer|nil  -- transient editable real-file window (edit-in-review)
---@field id integer  -- per-view id, for the close-guard augroup name
---@field _suppress_close boolean  -- true while we close a diff window ourselves (relayout/teardown)
---@field _closing boolean  -- re-entrancy guard once a user close has begun
---@field _close_group integer|nil  -- augroup id for the WinClosed close guard
---@field _zoom_group integer|nil  -- augroup id for the zoom-tab return hook
---@field _edit_group integer|nil  -- augroup id for the edit window's WinClosed sync
---@field _lockstep_group integer|nil  -- augroup id for the split fold + scroll sync
---@field _synced table<integer, differ.view.Scroll>  -- where the last scroll sync left each column
---@field _edit_map differ.view.EditMap|nil  -- g? held on a real file buffer
local View = {}
View.__index = View

---@class differ.view.EditMap
---@field buf integer
---@field spec string|string[]|false
---@field fn fun()
---@field held differ.keymap.Held[]

---@class differ.view.Opts
---@field layout differ.Layout
---@field context number
---@field counter? boolean
---@field cursorline_tint? boolean
---@field deep_diff table
---@field keymaps? table
---@field staging? differ.view.Staging
---@field can_stage? boolean
---@field commit_preview? fun()  -- session-level: ds flips the panel's listing
---@field extra_keymaps? differ.panel.ExtraMap[]
---@field on_rerender? fun()
---@field on_cursor? fun()
---@field on_repurpose? fun(buf: integer): boolean

-- build a view for a model. buffers and data are created here; windows are not
-- touched until :open(), so a View can be constructed headlessly for tests
---@param model differ.DiffModel
---@param opts differ.view.Opts
---@return differ.View
function View.new(model, opts)
    local self = setmetatable({
        columns = {},
        model = model,
        layout = opts.layout,
        context = opts.context,
        counter = opts.counter ~= false, -- default on; only an explicit false disables it
        cursorline_tint = opts.cursorline_tint ~= false, -- default on; explicit false disables
        deep_diff = opts.deep_diff,
        -- the diff surface's resolved action -> lhs map; default to the shared
        -- defaults so a directly-constructed View still binds (merge keeps partials)
        keymaps = vim.tbl_extend(
            "force",
            require("differ.config").defaults.keymaps,
            opts.keymaps or {}
        ),
        can_stage = opts.can_stage or false,
        staging = opts.staging,
        -- the session's own listing flip, so ds reads the same either side of the diff
        commit_preview = opts.commit_preview,
        -- session-supplied maps the generic diff surface doesn't own (pr unviewed nav)
        extra_keymaps = opts.extra_keymaps,
        on_rerender = opts.on_rerender,
        on_cursor = opts.on_cursor,
        on_repurpose = opts.on_repurpose,
        fold_memory = {},
        marks = { old = {}, new = {} },
        stuck = { staged = {}, unstaged = {} },
        id = next_id(),
        _suppress_close = false,
        _closing = false,
        _synced = {},
    }, View)
    self:_init_staged()
    self:rerender(opts)
    return self
end

-- seed staged state for the current source. a hunk-level source hands over its marks
-- and keeps them current itself; a whole-file one starts from `initial`
function View:_init_staged()
    self:_forget_stuck()
    local staging = self.staging
    if staging and staging.marks then
        self.marks = staging.marks
        return
    end
    self.marks = { old = {}, new = {} }
    if staging and self:_whole_file() then
        self.marks.whole = staging.initial
    end
end

-- drop the record of hunks a key has refused to move. any op moves what the index
-- holds, so what was unreachable before it may not be after
function View:_forget_stuck()
    self.stuck = { staged = {}, unstaged = {} }
end

-- a stable, file-shaped buffer name so the statusline/winbar shows the file path
-- instead of `[Scratch]`. the `differ://` scheme keeps it distinct from the
-- real file (a bare relative name would resolve to the same absolute path and
-- collide) and marks it non-editable; the path stays last so `:t` is the basename.
-- the default stacked view is just `differ://<path>`; a split's two columns get an
-- old/new segment to stay distinct
---@param model differ.DiffModel
---@param side differ.ColumnSide
---@return string
local function buf_name(model, side)
    if side == "unified" then
        return "differ://" .. model.path
    end
    return ("differ://%s/%s"):format(side, model.path)
end

-- name `bufnr` for `side`, falling back to a bufnr-suffixed name if that exact
-- name is somehow already taken (E95), e.g. a second concurrent view
---@param bufnr integer
---@param model differ.DiffModel
---@param side differ.ColumnSide
local function name_buffer(bufnr, model, side)
    local name = buf_name(model, side)
    if not pcall(vim.api.nvim_buf_set_name, bufnr, name) then
        pcall(vim.api.nvim_buf_set_name, bufnr, name .. "#" .. bufnr)
    end
end

-- a private filetype rather than the source one: the buffer holds interleaved
-- old+new lines that aren't valid source and differ paints its own syntax (the
-- syntax module reads the language off the path, not this option), so a native
-- highlighter would only mangle it. a source `FileType <lang>` would also attach
-- lsp, lint and semantic-token churn to a throwaway differ:// buffer, which is what
-- breaks which-key's trigger windows on .cs/roslyn diffs. the source filetype is
-- stashed in a buffer var for a lualine component that wants the language label
local DIFF_FILETYPE = "differdiff"
---@param bufnr integer
---@param path string
local function set_filetype(bufnr, path)
    vim.b[bufnr].differ_filetype = vim.filetype.match({ filename = path }) or ""
    if vim.bo[bufnr].filetype ~= DIFF_FILETYPE then
        vim.bo[bufnr].filetype = DIFF_FILETYPE
    end
    pcall(vim.treesitter.stop, bufnr)
    vim.bo[bufnr].syntax = "OFF"
end

-- gitsigns never attaches to our synthetic buffers, so a lualine that reads its
-- status dict shows no branch/diffstat. populate those vars ourselves from the
-- model: counts come from the hunks, the branch from model.head (frontend-set)
---@param bufnr integer
---@param model differ.DiffModel
local function set_git_status(bufnr, model)
    local added, changed, removed = 0, 0, 0
    for _, h in ipairs(model.hunks) do
        local common = math.min(h.old_count, h.new_count)
        changed = changed + common
        added = added + (h.new_count - common)
        removed = removed + (h.old_count - common)
    end
    vim.b[bufnr].gitsigns_status_dict =
        { added = added, changed = changed, removed = removed, head = model.head }
    vim.b[bufnr].gitsigns_head = model.head
end

-- the map for a side, or the unified map. consumers (]c, staging, comment
-- anchoring) read this rather than branching on layout themselves
---@param side differ.ColumnSide
---@return differ.LineMap|nil
function View:map_for(side)
    for _, col in ipairs(self.columns) do
        if col.side == side or col.side == "unified" then
            return col.map
        end
    end
    return nil
end

-- the column (bufnr + map) backing a side, for consumers that set extmarks on the
-- right buffer (the thread overlay). a stacked view's single "unified" column backs
-- both sides; a split returns the matching old/new column
---@param side differ.ColumnSide
---@return differ.ViewColumn|nil
function View:column_for(side)
    for _, col in ipairs(self.columns) do
        if col.side == side or col.side == "unified" then
            return col
        end
    end
    return nil
end

-- re-render the active model and atomically replace each column's content, map,
-- gutter rail, and highlight layer. window layout is unchanged; if a re-render
-- changes the column count (a layout toggle), call :open() to relayout
---@param opts { layout: differ.Layout, context: number, deep_diff: table }
function View:rerender(opts)
    self.layout = opts.layout
    self.context = opts.context
    self.deep_diff = opts.deep_diff
    local result = render.render(self.model, opts)

    for i, col in ipairs(result.columns) do
        local existing = self.columns[i]
        local bufnr = existing and existing.bufnr or vim.api.nvim_create_buf(false, true)
        name_buffer(bufnr, self.model, col.side)
        set_filetype(bufnr, self.model.path)
        set_git_status(bufnr, self.model)
        vim.bo[bufnr].modifiable = true
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, col.lines)
        vim.bo[bufnr].modifiable = false
        paint.apply(bufnr, ns, col)
        syntax.apply(bufnr, col, self.model)
        statuscolumn.set(bufnr, statuscolumn.format(col))
        statuscolumn.set_no_eol(bufnr, col.map)
        self.columns[i] = {
            bufnr = bufnr,
            winid = existing and existing.winid or nil,
            map = col.map,
            side = col.side,
            folds = col.folds,
        }
        by_buf[bufnr] = self
    end
    -- shrinking column count (split -> stacked): drop the surplus buffers/windows
    for i = #result.columns + 1, #self.columns do
        self:_discard(self.columns[i])
        self.columns[i] = nil
    end
    self:_paint_staged() -- overlay marks for staged hunks (no-op off a staging view)
    self:_paint_cursorline() -- our cursor-line overlay (no-op until windows exist)
    if self.on_rerender then
        self.on_rerender() -- re-apply session overlays (the pr thread overlay) onto the fresh buffers
    end
    -- folds are a window concern, not buffer content: the callers that change the
    -- ranges or the windows reapply them (set_context/set_source in place, _relayout
    -- on open / layout toggle), so rerender doesn't, avoiding a double-apply
end

-- overlay the staged-hunk marks: a dimmed deep diff over every line of a staged hunk
-- plus the gutter glyph. repaints the line in the quieter staged add/delete shade and
-- its word spans in the staged word shade, above the live diff bg + word spans, so a
-- staged hunk reads as set-aside yet still shows what changed. repainted on every
-- render and on each toggle; buffer content is untouched (the diff stays frozen).
-- a no-op off a staging view, which leaves the gutter at its normal width
function View:_paint_staged()
    if not self.can_stage then
        return
    end
    local hidden = {}
    for _, h in ipairs(self.staging and self.staging.hidden_in or {}) do
        hidden[h] = true
    end
    for _, col in ipairs(self.columns) do
        local opening, seen = {}, {}
        for i, line in ipairs(col.map.lines) do
            local h = line.hunk
            if h and hidden[h] and not seen[h] then
                seen[h], opening[i] = true, true
            end
        end
        statuscolumn.set_hidden(col.bufnr, opening)
        vim.api.nvim_buf_clear_namespace(col.bufnr, staged_ns, 0, -1)
        local staged_lines = {}
        for i, line in ipairs(col.map.lines) do
            if self:_line_staged(line) then
                local row = i - 1
                -- char-level fill with hl_eol, not line_hl_group: a line_hl_group covers
                -- the text but loses the past-EOL tail to the diff bg's own hl_eol (it
                -- can't be raised above it), leaking the vivid colour into the tail. as a
                -- char fill it spans the whole row and, above the live add/delete bg AND
                -- word spans, recolours the line in the quieter staged shade
                vim.api.nvim_buf_set_extmark(col.bufnr, staged_ns, row, 0, {
                    end_row = i,
                    end_col = 0,
                    hl_group = STAGED_LINE_HL[line.kind] or "differStagedLine",
                    hl_eol = true,
                    priority = 210, -- above the live add/delete bg (100) and word spans (200)
                })
                -- the changed words a notch above the staged line so the deep diff still reads
                local word_hl = STAGED_WORD_HL[line.kind]
                if word_hl and line.spans then
                    for _, span in ipairs(line.spans) do
                        vim.api.nvim_buf_set_extmark(col.bufnr, staged_ns, row, span.col_start, {
                            end_col = span.col_end,
                            hl_group = word_hl,
                            priority = 215,
                        })
                    end
                end
                staged_lines[i] = true
            end
        end
        statuscolumn.set_staged(col.bufnr, staged_lines)
    end
end

-- 'cursorlineopt' values that highlight the line text; screenline still gets the
-- whole line, an extmark can't target one screen row
local CURSORLINE_TEXT = { line = true, screenline = true, both = true }

-- reads the window's effective values, so a :setlocal inside the diff wins over the global
---@param win integer
---@return boolean
local function highlights_cursor_text(win)
    if not vim.api.nvim_get_option_value("cursorline", { scope = "local", win = win }) then
        return false
    end
    local opt = vim.api.nvim_get_option_value("cursorlineopt", { scope = "local", win = win })
    for value in opt:gmatch("[^,]+") do
        if CURSORLINE_TEXT[value] then
            return true
        end
    end
    return false
end

-- repaint our own cursor line above the diff backgrounds, since a no-foreground
-- CursorLine is low-priority and gets buried by them. mirrors the diff line bg
-- (a char-level fill with hl_eol so it spans the whole row past EOL) but at a higher
-- priority so it wins; bg-only, so syntax foreground and word spans still show
-- through. with cursorline_tint on, the fill takes the row's add/delete shade so the
-- change kind reads under the cursor instead of a neutral wash. every column paints
-- its own window's cursor row by its own line, as native cursorline draws in an
-- unfocused window. driven by CursorMoved / WinEnter and after each render
function View:_paint_cursorline()
    for _, col in ipairs(self.columns) do
        if col.bufnr and vim.api.nvim_buf_is_valid(col.bufnr) then
            vim.api.nvim_buf_clear_namespace(col.bufnr, cursor_ns, 0, -1)
            self:_paint_cursorline_in(col)
        end
    end
end

---@param col differ.ViewColumn
function View:_paint_cursorline_in(col)
    local win = col.winid
    if not (win and vim.api.nvim_win_is_valid(win)) then
        return
    end
    if not highlights_cursor_text(win) then
        return
    end
    local row = vim.api.nvim_win_get_cursor(win)[1] - 1
    local line = col.map.lines[row + 1]
    -- tint the cursor line by the row's change kind so the add/remove colour survives
    -- under the cursor (a neutral overlay would bury it); plain neutral when off
    local hl = "differCursorLine"
    if self.cursorline_tint then
        local kind = line and line.kind
        if kind == "new" then
            hl = "differCursorLineAdd"
        elseif kind == "old" then
            hl = "differCursorLineDelete"
        end
    end
    -- a staged line is recoloured above the live word spans (210/215); lift the cursor
    -- tint over that so the cursor line still lights up in its kind. on a normal line
    -- stay under the word spans (200) so changed words show through under the cursor
    local staged = self.can_stage and line ~= nil and self:_line_staged(line)
    vim.api.nvim_buf_set_extmark(col.bufnr, cursor_ns, row, 0, {
        end_row = row + 1,
        end_col = 0,
        hl_group = hl,
        hl_eol = true, -- fill past EOL so the whole row is covered, like the diff bg
        priority = staged and 220 or 160,
    })
end

-- open folds by the rail lines at their ends, with the texts those line numbers refer to
---@class differ.view.OpenedFolds
---@field old_text? string
---@field new_text? string
---@field runs { first: differ.RailLine, last: differ.RailLine }[]

---@type differ.view.OpenedFolds
local NONE_OPENED = { runs = {} }

-- the side whose line numbers mean the same lines in `opened` and `model`: one whose
-- text is unchanged. nil when both changed
---@param opened differ.view.OpenedFolds
---@param model differ.DiffModel
---@return "old"|"new"|nil
local function anchor_side(opened, model)
    if opened.old_text == model.old_text then
        return "old"
    end
    if opened.new_text == model.new_text then
        return "new"
    end
    return nil
end

-- whether fold `f` of column `col` shares a line with an opened run, on `side`
---@param opened differ.view.OpenedFolds
---@param side "old"|"new"
---@param col differ.ViewColumn
---@param f differ.FoldRange
---@return boolean
local function was_opened(opened, side, col, f)
    local first, last = col.map.lines[f.first][side], col.map.lines[f.last][side]
    for _, run in ipairs(opened.runs) do
        if first <= run.last[side] and run.first[side] <= last then
            return true
        end
    end
    return false
end

-- (re)create each column's native folds, closed unless they share a line with an
-- opened run
---@param opened differ.view.OpenedFolds
function View:_apply_folds(opened)
    local side = anchor_side(opened, self.model)
    for _, col in ipairs(self.columns) do
        local win = col.winid
        if win and vim.api.nvim_win_is_valid(win) then
            set_wo(win, "foldmethod", "manual")
            set_wo(win, "foldtext", FOLDTEXT_EXPR)
            set_wo(win, "foldenable", true)
            vim.api.nvim_win_call(win, function()
                vim.cmd("silent! normal! zE") -- drop existing folds before rebuilding
                for _, f in ipairs(col.folds or {}) do
                    if f.last > f.first then
                        vim.cmd(("silent! %d,%dfold"):format(f.first, f.last)) -- :fold starts closed
                        if side and was_opened(opened, side, col, f) then
                            vim.cmd(("silent! %dfoldopen"):format(f.first))
                        end
                    end
                end
            end)
        end
    end
end

-- whether each fold of `col` is closed in its window
---@param col differ.ViewColumn
---@return boolean[]
local function closed_folds(col)
    return vim.api.nvim_win_call(col.winid, function()
        return vim.tbl_map(function(f)
            return vim.fn.foldclosed(f.first) ~= -1
        end, col.folds or {})
    end)
end

-- set `col`'s folds to the states in `closed`, and its foldenable to `enabled`.
-- whether anything changed
---@param col differ.ViewColumn
---@param enabled boolean
---@param closed boolean[]
---@return boolean
local function set_folds(col, enabled, closed)
    local changed = vim.wo[col.winid].foldenable ~= enabled
    if changed then
        set_wo(col.winid, "foldenable", enabled) -- zn / zN / zi
    end
    if not enabled then
        return changed
    end
    local here = closed_folds(col)
    vim.api.nvim_win_call(col.winid, function()
        for i, f in ipairs(col.folds or {}) do
            if f.last > f.first and here[i] ~= closed[i] then
                local cmd = closed[i] and "foldclose" or "foldopen"
                vim.cmd(("silent! %d%s"):format(f.first, cmd))
                changed = true
            end
        end
    end)
    return changed
end

-- copy the focused split column's fold state onto the other column, so their rows stay
-- aligned. the split columns share one fold list, so fold i is the same rows in both.
-- cursorbind synced before the folds matched, so redo the row and the scroll on a change
function View:_mirror_folds()
    local from = self:_focused_column()
    if from.winid ~= vim.api.nvim_get_current_win() then
        return
    end
    local enabled = vim.wo[from.winid].foldenable
    local closed = closed_folds(from)
    local row = vim.api.nvim_win_get_cursor(from.winid)[1]
    local changed = false
    for _, col in ipairs(self.columns) do
        if col ~= from and col.winid and vim.api.nvim_win_is_valid(col.winid) then
            if set_folds(col, enabled, closed) then
                pcall(vim.api.nvim_win_set_cursor, col.winid, { row, 0 })
                changed = true
            end
        end
    end
    if changed then
        self:_sync_scroll(from)
    end
end

-- copy an option just set in one split column onto the others
---@param opt string
function View:_mirror_option(opt)
    local current = vim.api.nvim_get_current_win()
    local source
    for _, col in ipairs(self.columns) do
        if col.winid == current then
            source = col
        end
    end
    if not source then
        return
    end
    for _, col in ipairs(self.columns) do
        if col ~= source and col.winid and vim.api.nvim_win_is_valid(col.winid) then
            set_wo(col.winid, opt, vim.wo[current][opt])
        end
    end
    self:_sync_scroll(source)
end

---@class differ.view.Scroll
---@field topline integer
---@field leftcol integer

---@param win integer
---@return differ.view.Scroll
local function scroll_of(win)
    local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
    return { topline = view.topline, leftcol = view.leftcol }
end

-- copy `from`'s top line, left column and cursor row onto the other split columns. the
-- row is the one cursorbind set, unless a wheel scroll moved `from`'s cursor into view.
-- a column whose rows wrap taller stops short where its cursor would leave the screen.
-- where every column lands is kept in `_synced`, so the WinScrolled this fires changes
-- nothing
---@param from differ.ViewColumn
function View:_sync_scroll(from)
    local scroll = scroll_of(from.winid)
    local target = vim.tbl_extend("force", scroll, {
        lnum = vim.api.nvim_win_get_cursor(from.winid)[1],
    })
    for _, col in ipairs(self.columns) do
        if col ~= from and col.winid and vim.api.nvim_win_is_valid(col.winid) then
            vim.api.nvim_win_call(col.winid, function()
                vim.fn.winrestview(target)
                vim.fn.winline() -- settle the top line now, not at the next redraw
            end)
        end
    end
    self._synced = {}
    for _, col in ipairs(self.columns) do
        if col.winid and vim.api.nvim_win_is_valid(col.winid) then
            self._synced[col.winid] = scroll_of(col.winid)
        end
    end
end

-- the column the others follow after a WinScrolled: the current window if it moved
-- since the last sync, else one moved without focus (the mouse wheel)
---@return differ.ViewColumn|nil
function View:_scroll_source()
    local current = vim.api.nvim_get_current_win()
    local source
    for _, col in ipairs(self.columns) do
        local win = col.winid
        local moved = win ~= nil
            and vim.api.nvim_win_is_valid(win)
            and not vim.deep_equal(self._synced[win], scroll_of(win))
        if moved and win == current then
            return col
        end
        if moved and not source then
            source = col
        end
    end
    return source
end

-- keep the split columns in lockstep beyond cursorbind: the same folds, scroll and
-- wrapping. fold commands and `foldopen` act on the current window only and fire neither
-- CursorMoved nor WinScrolled, so the fold mirror runs on SafeState, after every command.
-- scroll is copied as an absolute top line on WinScrolled. stacked clears them all
function View:_arm_lockstep()
    self._lockstep_group =
        vim.api.nvim_create_augroup("differ.view.lockstep." .. self.id, { clear = true })
    if #self.columns < 2 then
        return
    end
    vim.api.nvim_create_autocmd("SafeState", {
        group = self._lockstep_group,
        callback = function()
            self:_mirror_folds()
        end,
    })
    vim.api.nvim_create_autocmd("WinScrolled", {
        group = self._lockstep_group,
        callback = function()
            local source = self:_scroll_source()
            if source then
                self:_sync_scroll(source)
            end
        end,
    })
    vim.api.nvim_create_autocmd("OptionSet", {
        group = self._lockstep_group,
        pattern = WRAP_OPTIONS,
        callback = function(args)
            self:_mirror_option(args.match)
        end,
    })
    self:_sync_scroll(self.columns[1])
end

-- the open folds of every column, against the current model's texts
---@return differ.view.OpenedFolds
function View:_opened_folds()
    local opened = { old_text = self.model.old_text, new_text = self.model.new_text, runs = {} }
    for _, col in ipairs(self.columns) do
        local win = col.winid
        if win and vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_call(win, function()
                for _, f in ipairs(col.folds or {}) do
                    if f.last > f.first and vim.fn.foldclosed(f.first) == -1 then
                        opened.runs[#opened.runs + 1] =
                            { first = col.map.lines[f.first], last = col.map.lines[f.last] }
                    end
                end
            end)
        end
    end
    return opened
end

-- the view owning the current buffer, if any. commands dispatch through this
---@return differ.View|nil
function View.current()
    return by_buf[vim.api.nvim_get_current_buf()]
end

-- the view owning `bufnr`, if any. lets the panel reach the diff view it drives
-- (via its origin window's buffer) so panel-side keys act on that view
---@param bufnr integer
---@return differ.View|nil
function View.for_buf(bufnr)
    return by_buf[bufnr]
end

-- whether the view's primary window is still alive (panel uses this to decide
-- between re-sourcing in place and opening fresh)
---@return boolean
function View:is_open()
    local col = self.columns[1]
    return col ~= nil and col.winid ~= nil and vim.api.nvim_win_is_valid(col.winid)
end

-- one key per diff: the file and the revs it is diffed between
---@param model differ.DiffModel
---@return string
local function diff_key(model)
    return table.concat({ model.path, model.old_rev, model.new_rev }, "\0")
end

-- store the open folds of the diff on screen, dropping its entry when none are open
---@param opened differ.view.OpenedFolds
function View:_remember_folds(opened)
    local key = diff_key(self.model)
    if #opened.runs == 0 then
        self.fold_memory[key] = nil
    else
        self.fold_memory[key] = opened
    end
end

---@class differ.view.SourceOpts
---@field focus_line? integer
---@field focus_col? integer
---@field keep_folds? boolean

-- swap the diffed file in place: same windows/layout/context, new model. the
-- panel calls this when a different file is selected so the View is re-sourced,
-- not recreated (separation of concerns). column count is layout-determined,
-- so it never changes here, no relayout. `staging` rides along because the stage
-- direction is per-file (a staged entry unstages, an unstaged one stages).
-- `opts.focus_line` holds the cursor on a new-side line, else it lands on the first
-- unstaged hunk; `opts.keep_folds` keeps the folds on screen over the diff's memory
---@param model differ.DiffModel
---@param staging differ.view.Staging|nil
---@param opts? differ.view.SourceOpts
function View:set_source(model, staging, opts)
    -- a switch to a different file leaves any edit window stale; drop it. a same-file
    -- re-source (the watcher after a `:w`) keeps it so editing continues uninterrupted
    if self.edit_win and self.model.path ~= model.path then
        self:_release_edit_window()
    end
    local on_screen = self:_opened_folds()
    self:_remember_folds(on_screen)
    self.model = model
    self.staging = staging
    self:_init_staged() -- a new file: reseed staged state from the fresh git read
    self:rerender({ layout = self.layout, context = self.context, deep_diff = self.deep_diff })
    if opts and opts.keep_folds then
        self:_apply_folds(on_screen)
    else
        self:_apply_folds(self.fold_memory[diff_key(model)] or NONE_OPENED)
    end
    if opts and opts.focus_line then
        -- hold the precise position across a refresh
        self:focus_new_line(opts.focus_line, true, opts.focus_col)
    else
        self:_focus_first_hunk() -- land on the first unstaged hunk of the new file
    end
end

-- swap the layout for this view (a pure re-render behind the map contract).
-- column count changes (1 <-> 2), so re-lay the windows after
---@param layout differ.Layout
function View:set_layout(layout)
    if layout == self.layout then
        return
    end
    local opened = self:_opened_folds() -- before rerender replaces the columns
    self:rerender({ layout = layout, context = self.context, deep_diff = self.deep_diff })
    self:_relayout(opened)
end

-- flip stacked <-> split
function View:toggle_layout()
    self:set_layout(self.layout == "stacked" and "split" or "stacked")
end

-- dw: swap a partly staged file between its whole change (HEAD<->worktree) and what
-- changed since staging (index<->worktree)
-- ds: the same flip the panel's key does. the session owns the listing, so the view
-- only asks for it
function View:toggle_commit_preview()
    if not self.commit_preview then
        return vim.notify("differ: no commit preview here", vim.log.levels.INFO)
    end
    self.commit_preview()
end

function View:toggle_local()
    local toggle = self.staging and self.staging.toggle_local
    if not toggle then
        local why = self.staging and self.staging.no_local
            or "only a partly staged file has a local view"
        return vim.notify("differ: " .. why, vim.log.levels.WARN)
    end
    toggle()
end

-- set the per-view context line count (math.huge = whole file). same column
-- count, so no relayout, content/map/gutter/highlights refresh in place
---@param n number
function View:set_context(n)
    local opened = self:_opened_folds() -- before rerender replaces col.folds
    self:rerender({ layout = self.layout, context = n, deep_diff = self.deep_diff })
    self:_apply_folds(opened) -- ranges shifted with the context; windows unchanged
end

-- widen/narrow context by `delta`. narrowing from whole-file seeds FULL_STEP_DOWN
---@param delta integer
function View:adjust_context(delta)
    if self.context == math.huge then
        if delta >= 0 then
            return
        end
        return self:set_context(FULL_STEP_DOWN)
    end
    self:set_context(math.max(0, self.context + delta))
end

-- goto_hunk's fallback for the diff window's own ]c/[c: past the last/first hunk,
-- defer to a live history session's own fallback (steps within the current commit
-- in range mode; a no-op everywhere else, leaving the plain stop-and-notify boundary)
---@param direction "next"|"prev"
---@param view differ.View
---@param keep_focus boolean
---@return boolean moved
local function history_hunk_fallback(direction, view, keep_focus)
    local history = require("differ.history").current()
    return history ~= nil and history:goto_hunk_fallback(direction, view, keep_focus)
end

-- per-window appearance + buffer-local motions. our own dual-rail gutter replaces
-- the native gutter; ]c / [c jump between hunks via the active column's map
---@param winid integer
---@param bufnr integer
function View:_setup_window(winid, bufnr)
    vim.api.nvim_win_set_buf(winid, bufnr)
    set_wo(winid, "number", false)
    set_wo(winid, "relativenumber", false)
    set_wo(winid, "signcolumn", "no")
    set_wo(winid, "foldcolumn", "0")
    set_wo(winid, "list", false) -- no listchars markers; we own rendering
    set_wo(winid, "spell", false) -- syntax is OFF here, so spell would check every word, not just comments
    if self.counter then
        -- a `%!` expression so the hunk count tracks the cursor on every redraw
        set_wo(winid, "winbar", '%!v:lua.require("differ.ui.winbar").diff()')
    end
    set_wo(winid, "scrollbind", false) -- split syncs scroll itself (_arm_lockstep)
    set_wo(winid, "cursorbind", false)
    set_wo(winid, "statuscolumn", STATUSCOLUMN_EXPR)
    -- own the cursor line: a no-fg CursorLine is low-priority and lost under the diff
    -- backgrounds, so repaint it as an extmark on cursor move / window focus
    local group = vim.api.nvim_create_augroup("differ.cursorline." .. bufnr, { clear = true })
    vim.api.nvim_create_autocmd({ "CursorMoved", "WinEnter", "BufEnter" }, {
        group = group,
        buffer = bufnr,
        callback = function()
            self:_paint_cursorline()
            if self.on_cursor then
                self.on_cursor() -- session cursor hook (the pr thread cursor-expand)
            end
        end,
    })
    -- toggling cursorline mid-session repaints straight away instead of waiting for
    -- the next cursor move. OptionSet takes the option name as its pattern, so it
    -- can't also be buffer-scoped: skip the fire unless this view holds focus
    vim.api.nvim_create_autocmd("OptionSet", {
        group = group,
        pattern = { "cursorline", "cursorlineopt" },
        callback = function()
            if vim.api.nvim_get_current_buf() == bufnr then
                self:_paint_cursorline()
            end
        end,
    })
    local km = self.keymaps
    bind(bufnr, km.next_hunk, function()
        self:goto_hunk("next", {
            fallback = function(direction, keep_focus)
                return history_hunk_fallback(direction, self, keep_focus)
            end,
        })
    end, "differ: next hunk")
    bind(bufnr, km.prev_hunk, function()
        self:goto_hunk("prev", {
            fallback = function(direction, keep_focus)
                return history_hunk_fallback(direction, self, keep_focus)
            end,
        })
    end, "differ: previous hunk")
    bind(bufnr, km.more_context, function()
        self:adjust_context(1)
    end, "differ: more context")
    bind(bufnr, km.less_context, function()
        self:adjust_context(-1)
    end, "differ: less context")
    -- go-to-file: leave the session and open the real file. available wherever
    -- the source is file-backed (jump_to_file notifies if not)
    bind(bufnr, km.goto_file, function()
        self:jump_to_file()
    end, "differ: go to the real file")
    -- edit-in-review: only on an uncommitted diff (worktree or staged), where
    -- the file on disk is editable. rev-pair / history / PR diffs aren't
    if self:_editable_source() then
        bind(bufnr, km.edit_file, function()
            self:edit_file()
        end, "differ: edit the real file")
    end
    -- next/prev file drive the file panel's (or history's) selection in lockstep,
    -- keeping focus here in the diff window (no-op when neither is open)
    bind(bufnr, km.next_file, function()
        self:step_file("next")
    end, "differ: next file")
    bind(bufnr, km.prev_file, function()
        self:step_file("prev")
    end, "differ: previous file")
    bind(bufnr, km.scroll_down, function()
        self:quarter_scroll("down")
    end, "differ: scroll down a quarter page")
    bind(bufnr, km.scroll_up, function()
        self:quarter_scroll("up")
    end, "differ: scroll up a quarter page")
    bind(bufnr, km.help, function()
        self:show_help()
    end, "differ: keymap help")
    -- session verbs that were otherwise only reachable as :Differ subcommands. close
    -- routes through the command layer because it picks the live session (merge, pr or
    -- local); layout is this view's own, so call it directly
    bind(bufnr, km.close, function()
        require("differ.command").close()
    end, "differ: close the session")
    bind(bufnr, km.toggle_panel, function()
        require("differ.command").panel()
    end, "differ: toggle the file panel")
    bind(bufnr, km.toggle_layout, function()
        self:toggle_layout()
    end, "differ: toggle the layout")
    -- stage / unstage the hunk under the cursor, hunk-level here vs file-level
    -- in the panel. bound for the whole worktree-status session; the per-file
    -- direction is checked at call time (the buffer is read-only, so shadowing native
    -- substitute / undo is harmless)
    if self.can_stage then
        bind(bufnr, km.stage, function()
            self:stage_hunk()
        end, "differ: stage hunk")
        bind(bufnr, km.unstage, function()
            self:unstage_hunk()
        end, "differ: unstage hunk")
        bind(bufnr, km.stage, function()
            self:stage_lines()
        end, "differ: stage selected lines", "x")
        bind(bufnr, km.unstage, function()
            self:unstage_lines()
        end, "differ: unstage selected lines", "x")
        bind(bufnr, km.stage_all, function()
            self:stage_all()
        end, "differ: stage all hunks")
        bind(bufnr, km.unstage_all, function()
            self:unstage_all()
        end, "differ: unstage all hunks")
        bind(bufnr, km.toggle_local, function()
            self:toggle_local()
        end, "differ: toggle the local view")
        if self.commit_preview then
            bind(bufnr, km.commit_preview, function()
                self:toggle_commit_preview()
            end, "differ: toggle the commit preview")
        end
        -- hunk-level here vs the panel's file-level discard, and destructive either
        -- way, so it confirms rather than acting straight off the key
        bind(bufnr, km.discard, function()
            self:revert_hunk()
        end, "differ: revert hunk")
        bind(bufnr, km.discard, function()
            self:revert_lines()
        end, "differ: revert selected lines", "x")
    end
    for _, m in ipairs(self.extra_keymaps or {}) do
        bind(bufnr, m.spec, m.fn, m.desc, m.mode)
    end
end

-- step the file panel's selection (and re-source this view) without leaving the diff
-- window, the in-view counterpart to the panel's own ]f / [f. `wrap` defaults on (for
-- ]f / [f); the staging review flow passes false so s/S/u/U stop at the list ends.
-- `keep_focus` defaults on; false returns focus to the panel (its own ]c / [c).
-- returns whether a file/commit was actually opened (false at a no-wrap list end),
-- which the hunk-nav and review callers use to notify at the change-set boundary
---@param direction "next"|"prev"
---@param wrap? boolean
---@param keep_focus? boolean
---@return boolean moved
function View:step_file(direction, wrap, keep_focus)
    if keep_focus == nil then
        keep_focus = true
    end
    local panel = require("differ.panel").current()
    -- stepping off a file the s walk stopped on leaves it: the walk doesn't come back
    if panel and self:_can_stage_hunk() and self:_review_done(false) then
        panel:accept_review(false)
    end
    if panel and panel:is_open() then
        return panel:goto_file(direction, keep_focus, wrap)
    end
    -- file history: one file, so ]f / [f step commits instead
    local history = require("differ.history").current()
    if history and history:is_open() then
        return history:step(direction, true)
    end
    -- sidebar hidden but the panel session is live: step from internal selection so
    -- ]f / [f still walk files with no panel window to read the cursor from
    if panel then
        return panel:goto_file(direction, keep_focus, wrap)
    end
    return false
end

-- scroll a quarter of the window height, cursor following (count-prefixed <C-d>/
-- <C-u>, which clamp at the buffer ends)
---@param direction "down"|"up"
function View:quarter_scroll(direction)
    local n = math.max(1, math.floor(vim.api.nvim_win_get_height(0) / 4))
    vim.api.nvim_feedkeys(n .. (direction == "down" and CTRL_D or CTRL_U), "nx", false)
end

-- g?: a floating keymap cheatsheet for the diff window, mirroring the panel's.
-- rows come from the live keymaps (so a configured lhs shows correctly) and list
-- only the keys actually bound for this source: staging, edit-in-review, and the
-- session's extra maps (the pr unviewed nav and thread/comment verbs)
function View:show_help()
    local km = self.keymaps
    local help = require("differ.ui.help")
    local fmt, row = help.fmt, help.row
    -- an extra map that reuses a fixed lhs overrides its bind (extras bind later), so
    -- the fixed row is dropped in favour of the extra's own. goto_file is the one
    -- fixed action a session overrides today (the pr zoom edit)
    local shadowed = {}
    for _, m in ipairs(self.extra_keymaps or {}) do
        local lhs = fmt(m.spec)
        if lhs then
            shadowed[lhs] = true
        end
    end
    local rows = {
        row(km.next_hunk, km.prev_hunk, "%s hunk", "next", "previous"),
        row(km.next_file, km.prev_file, "%s file", "next", "previous"),
        row(km.scroll_down, km.scroll_up, "scroll %s", "down", "up"),
        row(km.more_context, km.less_context, "%s context", "more", "less"),
        { fmt(km.toggle_layout), "toggle layout (stacked / split)" },
        { fmt(km.toggle_panel), "toggle the file panel" },
    }
    if not shadowed[fmt(km.goto_file)] then
        rows[#rows + 1] = { fmt(km.goto_file), "go to the real file" }
    end
    if self:_editable_source() then
        rows[#rows + 1] = { fmt(km.edit_file), "edit the real file (in review)" }
    end
    -- per-file, not session-wide: a source without `apply` would advertise keys that refuse
    if self:_can_stage_hunk() then
        local what = "%s hunk"
        if self:_whole_file() and self:_can_stage_lines() then
            what = "%s file (visual: selected lines)"
        elseif self:_whole_file() then
            what = "%s file"
        elseif self:_can_stage_lines() then
            what = "%s hunk (visual: selected lines)"
        end
        rows[#rows + 1] = row(km.stage, km.unstage, what, "stage", "unstage")
        rows[#rows + 1] = row(km.stage_all, km.unstage_all, "%s all", "stage", "unstage")
    end
    if self.staging and self.staging.revert then
        local what = "revert hunk (confirm)"
        if self.staging.revert_lines then
            what = "revert hunk (visual: selected lines, confirm)"
        end
        rows[#rows + 1] = { fmt(km.discard), what }
    end
    if self.staging and self.staging.toggle_local then
        local what = self.staging.badge == "LOCAL" and "back to the whole change"
            or "changes since staging"
        rows[#rows + 1] = { fmt(km.toggle_local), what }
    end
    if self.commit_preview then
        local what = "commit preview: staged changes only"
        if self.staging and self.staging.badge == "STAGED" then
            what = "back to every change"
        end
        rows[#rows + 1] = { fmt(km.commit_preview), what }
    end
    for _, m in ipairs(self.extra_keymaps or {}) do
        rows[#rows + 1] = { fmt(m.spec), m.desc }
    end
    rows[#rows + 1] = { fmt(km.close), "close the session" }
    rows[#rows + 1] = { fmt(km.help), "this help" }

    -- dismiss on the configured help key too, not just the hardcoded g?
    local dismiss = { "q", "<Esc>" }
    vim.list_extend(dismiss, type(km.help) == "table" and km.help or { km.help })
    help.show(help.lines(rows), { title = " Differ: diff ", dismiss = dismiss })
end

-- the column whose window is currently focused, defaulting to the first. split
-- can focus either pane, so motions/jumps read this rather than assuming column 1
---@return differ.ViewColumn
function View:_focused_column()
    local win = vim.api.nvim_get_current_win()
    for _, c in ipairs(self.columns) do
        if c.winid == win then
            return c
        end
    end
    return self.columns[1]
end

-- put the cursor on `row` in every column. vim syncs cursor-bound windows only from
-- the current one after a normal command, so a move through the api leaves the
-- other split column on its old row
---@param row integer
function View:_set_row(row)
    for _, c in ipairs(self.columns) do
        if c.winid and vim.api.nvim_win_is_valid(c.winid) then
            pcall(vim.api.nvim_win_set_cursor, c.winid, { row, 0 })
        end
    end
end

-- every column's hunks on one map, so a split row resolves to its hunk from either
-- column, filler rows included. stacked has one column and passes it through
---@return differ.LineMap
function View:_hunk_map()
    return nav.merge(vim.tbl_map(function(c)
        return c.map
    end, self.columns))
end

local function run_hunk_fallback(direction, opts, keep_focus)
    return opts and opts.fallback and opts.fallback(direction, keep_focus)
end

---@return boolean
function View:_has_focus()
    local win = vim.api.nvim_get_current_win()
    for _, c in ipairs(self.columns) do
        if c.winid == win then
            return true
        end
    end
    return false
end

-- move the cursor to the next/prev hunk in the focused column. at a change-set
-- boundary it flows into the adjacent file (no wrap); a log/history session is the
-- exception: hunk nav stays within the current commit's diff (commits step via ]f/[f),
-- so it stops at the first/last hunk rather than crossing into the next commit
-- `fallback` runs past the first/last hunk (a history session steps within its commit).
-- crossing a file keeps focus where it started: the diff window, or the panel
---@class differ.HunkNavOpts
---@field fallback? fun(direction: "next"|"prev", keep_focus: boolean): boolean|nil

---@param direction "next"|"prev"
---@param opts? differ.HunkNavOpts
function View:goto_hunk(direction, opts)
    local col = self:_focused_column()
    local win = col.winid or vim.api.nvim_get_current_win()
    local lnum = vim.api.nvim_win_get_cursor(col.winid or win)[1]
    -- explicit branch, not `a and next() or prev()`: next_hunk returns nil at the
    -- last hunk, which the and/or idiom would wrongly fall through to prev_hunk
    local map = self:_hunk_map()
    local target
    if direction == "next" then
        target = nav.next_hunk(map, lnum)
    else
        target = nav.prev_hunk(map, lnum)
    end
    if target then
        return vim.api.nvim_win_set_cursor(col.winid or win, { target, 0 })
    end
    -- at a boundary. in a log/history session the change set is a single commit, so
    -- don't flow into the adjacent commit (that's ]f/[f); just stop with a notice
    local history = require("differ.history").current()
    local in_history = history ~= nil and history:is_open()
    local keep_focus = self:_has_focus()
    if direction == "next" then
        -- past the last hunk: flow into the next file (no wrap), or notify at the last one
        if in_history or not self:step_file("next", false, keep_focus) then
            if not run_hunk_fallback(direction, opts, keep_focus) then
                vim.notify("differ: no next hunk", vim.log.levels.INFO)
            end
        end
    elseif not in_history and self:step_file("prev", false, keep_focus) then
        self:_focus_last_hunk() -- landed on the previous file: continue the backward flow
    else
        if not run_hunk_fallback(direction, opts, keep_focus) then
            vim.notify("differ: no previous hunk", vim.log.levels.INFO)
        end
    end
end

-- a hunk filter for the review scans: `staged` picks the side, so false matches every
-- hunk with something left to stage and true every one with something left to unstage.
-- a partial hunk matches both; one the key has already refused to move matches neither,
-- so the walk reads the file as done rather than circling the hunk it can't take. a `!`
-- hunk u can drop counts as something left to unstage
---@param staged boolean
---@return fun(hunk: integer): boolean
function View:_review_filter(staged)
    local done = staged and "unstaged" or "staged"
    local refused = self.stuck[done]
    return function(hunk)
        if refused[hunk] then
            return false
        end
        if staged and self:_drops_hidden(hunk) then
            return true
        end
        return self:_hunk_state(hunk) ~= done
    end
end

-- the buffer line to land on when a file opens: the start of the first
-- unstaged hunk, the natural place to begin reviewing, falling back to the first
-- hunk when everything is already staged, or nil for a file with no hunks
---@return integer|nil
function View:_first_review_line()
    local map = self:_hunk_map()
    return nav.first_hunk(map, self:_review_filter(false)) or nav.first_hunk(map)
end

-- move the primary window's cursor to the first unstaged hunk (or first hunk). run
-- on open and on every file switch so ]f / [f and selecting a file drop you on the
-- first thing to review rather than wherever the cursor happened to be
function View:_focus_first_hunk()
    local col = self.columns[1]
    if not (col and col.winid and vim.api.nvim_win_is_valid(col.winid)) then
        return
    end
    local lnum = self:_first_review_line()
    if lnum then
        self:_set_row(lnum)
    end
end

-- the new-side file position the cursor currently sits on, for holding it across an
-- in-place re-source (an external refresh of the same file). read from the new-side
-- column (the unified column in stacked, the right column in split) so it pairs with
-- focus_new_line; nil when there's no live new side. the column rides along under the
-- same rule the edit verbs use: only when the cursor's own line maps 1:1 to a new-side
-- line, since a deleted/meta row redirects to a different line entirely
---@return integer|nil line, integer col
function View:cursor_new_line()
    -- while editing, the live position is in the edit window (the real worktree file,
    -- which is the new side), so use it directly; the diff window's own cursor is
    -- stale there. this makes a post-`:w` re-source focus the line just edited
    if self.edit_win and vim.api.nvim_win_is_valid(self.edit_win) then
        local lnum, ccol = unpack(vim.api.nvim_win_get_cursor(self.edit_win))
        if not self:_new_side_off_disk() then
            return lnum, ccol
        end
        local lines =
            vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(self.edit_win), 0, -1, false)
        local new_text = self.model.new_text --[[@as string]]
        local new_count = #to_lines(new_text)
        local line, unchanged = carry(joined(lines, new_text), new_text, new_count, lnum)
        return line, unchanged and ccol or 0
    end
    local col = self.columns[#self.columns]
    if not (col and col.winid and vim.api.nvim_win_is_valid(col.winid)) then
        return nil, 0
    end
    return self:_file_pos(col, col.winid)
end

-- position the new side near `new_lnum` (where the cursor was, or the line just
-- edited) across an in-place re-source. with `exact` (open-on-origin, or a re-source
-- holding the precise line), when that line maps to a rendered *changed* line, land on
-- it and centre it so an edit deep in a hunk shows the edit, not the hunk's top. a
-- cursor parked on an unchanged/context line (e.g. opening from the top of the file)
-- falls back to the nearest hunk's start, landing on the change you were by, not on the
-- leading context (this is what open-on-origin wants)
---@param new_lnum integer
---@param exact? boolean
---@param new_col? integer  -- the origin's byte column, held only on an exact landing
function View:focus_new_line(new_lnum, exact, new_col)
    local col = self.columns[#self.columns] -- the new side: the unified col, or right in split
    if not (col and col.winid and vim.api.nvim_win_is_valid(col.winid)) then
        return
    end
    -- the line maps straight to a rendered changed line (the line just edited, or the
    -- origin line :Differ was run from); hold it exactly rather than snapping to the hunk
    local at = col.map.from_new[new_lnum]
    if exact and at and col.map.lines[at] and col.map.lines[at].hunk then
        -- the same line, so the origin's column still means something; clamp it to the
        -- rendered text so a column past EOL doesn't fail the set. the fallback below
        -- lands on a *different* line, where the old column would be meaningless
        local text = vim.api.nvim_buf_get_lines(col.bufnr, at - 1, at, false)[1] or ""
        self:_set_row(at)
        pcall(vim.api.nvim_win_set_cursor, col.winid, { at, math.min(new_col or 0, #text) })
        pcall(vim.api.nvim_win_call, col.winid, function()
            vim.cmd("normal! zz")
        end)
        return
    end
    local hunks = self.model.hunks
    if #hunks == 0 then
        return
    end
    local best, best_dist = 1, nil
    for idx, h in ipairs(hunks) do
        local lo, hi = h.new_start, h.new_start + math.max(h.new_count, 1) - 1
        local dist = 0
        if new_lnum < lo then
            dist = lo - new_lnum
        elseif new_lnum > hi then
            dist = new_lnum - hi
        end
        if not best_dist or dist < best_dist then
            best, best_dist = idx, dist
        end
    end
    for i, line in ipairs(col.map.lines) do
        if line.hunk == best then
            self:_set_row(i)
            return
        end
    end
end

-- the mirror of _first_review_line: the start of the last hunk still staged, where the
-- backward review flow lands when it steps into another file (so u keeps unstaging
-- through it), falling back to the last hunk when none of them are staged
---@return integer|nil
function View:_last_review_line()
    local map = self:_hunk_map()
    return nav.last_hunk(map, self:_review_filter(true)) or nav.last_hunk(map)
end

-- move the primary window's cursor to the last staged hunk (backward file-step landing)
function View:_focus_last_hunk()
    local col = self.columns[1]
    if not (col and col.winid and vim.api.nvim_win_is_valid(col.winid)) then
        return
    end
    local lnum = self:_last_review_line()
    if lnum then
        self:_set_row(lnum)
    end
end

-- the index of the hunk on the cursor's row (staging). nil on a context / meta /
-- unchanged row that belongs to no hunk in any column
---@return integer|nil
function View:_hunk_index_under_cursor()
    local col = self:_focused_column()
    local win = col.winid or vim.api.nvim_get_current_win()
    local line = self:_hunk_map().lines[vim.api.nvim_win_get_cursor(win)[1]]
    return line and line.hunk or nil
end

-- whether the staging keys act here: the session allows staging and this file's
-- capability implements it
---@return boolean
function View:_can_stage_hunk()
    return self.can_stage and self.staging ~= nil and self.staging.apply ~= nil
end

---@param want_staged boolean
function View:_refuse_stage(want_staged)
    local why = "hunk staging isn't available here"
    if want_staged and self.staging and self.staging.no_stage then
        why = self.staging.no_stage
    end
    vim.notify("differ: " .. why, vim.log.levels.WARN)
end

---@return boolean
function View:_can_stage_lines()
    return self:_can_stage_hunk() and self.staging.apply_lines ~= nil
end

-- whether this file stages as one unit (e.g. a new/deleted file, a binary one,
-- a change with no lines to show).
---@return boolean
function View:_whole_file()
    return (self.staging and self.staging.whole_file) == true
end

-- how many staged-state slots this source has. a whole-file source has one, whatever
-- its diff shows
---@return integer
function View:_slot_count()
    if self:_whole_file() then
        return 1
    end
    return #self.model.hunks
end

-- whether a rail line's content is already in the index
---@param line differ.RailLine
---@return boolean
function View:_line_staged(line)
    if not line.hunk then
        return false
    end
    if self:_whole_file() then
        return self.marks.whole == "staged"
    end
    if line.kind == "old" then
        return self.marks.old[line.old] or false
    end
    if line.kind == "new" then
        return self.marks.new[line.new] or false
    end
    return false
end

-- a slot's staged state. only a HEAD<->worktree source has a middle: a hunk git merged out
-- of a change staged and another made after it holds some lines the index has and some it
-- doesn't, and s and u both have work to do on it
---@param idx integer
---@return differ.model.HunkState
function View:_hunk_state(idx)
    if self:_whole_file() then
        return self.marks.whole or "unstaged"
    end
    local h = self.model.hunks[idx]
    if not h then
        return "unstaged"
    end
    return require("differ.model.marks").state(self.marks, h)
end

-- how many of the file's hunks the index holds, and how many it holds part of. nil off
-- a hunk-staging source, which has nothing to tally
---@return { staged: integer, partial: integer, total: integer }|nil
function View:hunk_tally()
    if not self:_can_stage_hunk() or self:_whole_file() then
        return nil
    end
    local counts = { staged = 0, partial = 0, total = #self.model.hunks }
    for i = 1, counts.total do
        local state = self:_hunk_state(i)
        if state == "staged" or state == "partial" then
            counts[state] = counts[state] + 1
        end
    end
    return counts
end

-- the slot the staging keys act on: slot 1 for a whole-file source, backed by a hunk
-- or not; anything else takes the hunk under the cursor
---@return integer|nil
function View:_target_index()
    if self:_whole_file() then
        return 1
    end
    return self:_hunk_index_under_cursor()
end

-- move hunk `idx` to `want_staged` in the index from the hunk model (never buffer
-- text), and mark it. no panel refresh / repaint, so callers can batch. returns
-- whether it changed, and whether the source refused because this hunk can't move on
-- its own (as against a failure, which leaves the cursor where it is)
---@param idx integer
---@param want_staged boolean
---@return boolean changed, boolean|nil stuck
function View:_apply_hunk(idx, want_staged)
    local apply = self.staging and self.staging.apply
    local want = want_staged and "staged" or "unstaged"
    if not apply or self:_hunk_state(idx) == want then
        return false
    end
    -- reverse unstages: the change leaves the index
    local changed, stuck = apply(self.model, self.model.hunks[idx], not want_staged)
    if not changed then
        return false, stuck
    end
    if self:_whole_file() then
        self.marks.whole = want
    end
    return true
end

-- s: stage the hunk under the cursor, or advance if there's nothing to stage here.
-- the review flow: the first s on a hunk stages it (staying put so the mark is
-- visible), a second s (now staged) moves on to the next hunk left to stage. so
-- repeated s walks the whole change set, accepting hunk by hunk
function View:stage_hunk()
    if not self:_can_stage_hunk() then
        return self:_refuse_stage(true)
    end
    local idx = self:_target_index()
    if idx and self:_hunk_state(idx) ~= "staged" then
        if not self:_stage_confirmed() then
            return
        end
        self:_toggle_hunk(true)
    else
        self:_step_review("next")
    end
end

-- whether s / S may go ahead where staging drops content too
---@return boolean
function View:_stage_confirmed()
    local prompt = self.staging and self.staging.confirm_stage and self.staging.confirm_stage()
    return not prompt or self:_confirmed(prompt:format(self.model.path))
end

-- u: the mirror of s. unstage the staged hunk under the cursor, or retreat to the
-- previous hunk left to unstage, so repeated u walks the change set backward
function View:unstage_hunk()
    if not self:_can_stage_hunk() then
        return vim.notify("differ: hunk staging isn't available here", vim.log.levels.WARN)
    end
    local idx = self:_target_index()
    if idx and self:_hunk_state(idx) ~= "unstaged" then
        if self:_drops_unheld(idx) and not self:_confirmed(self:_drop_prompt(idx)) then
            return
        end
        self:_toggle_hunk(false)
    elseif idx and self:_drops_hidden(idx) then
        self:_drop_hidden(idx)
    else
        self:_step_review("prev")
    end
end

-- the changed lines in the visual selection, leaving visual mode. a split row range
-- covers both columns, so a row pairing a deleted and an added line takes both
---@return differ.model.Selection|nil
function View:_selected_lines()
    local r1, r2 = vim.fn.line("v"), vim.fn.line(".")
    vim.cmd.normal({ ESC, bang = true })
    if r1 > r2 then
        r1, r2 = r2, r1
    end
    local selection = { old = {}, new = {} }
    local any = false
    for _, col in ipairs(self.columns) do
        for row = r1, r2 do
            local line = col.map.lines[row]
            if line and line.kind == "old" then
                selection.old[line.old] = true
                any = true
            elseif line and line.kind == "new" then
                selection.new[line.new] = true
                any = true
            end
        end
    end
    if not any then
        return nil
    end
    return selection
end

-- s / u on a visual selection: those lines alone move, and the cursor stays put
---@param want_staged boolean
function View:_toggle_lines(want_staged)
    local selection = self:_selected_lines()
    if not self:_can_stage_lines() then
        local why = self.staging and self.staging.no_stage_lines
        if not why and self:_whole_file() then
            why = "this file stages whole, not by line"
        end
        why = why or "line staging isn't available here"
        return vim.notify("differ: " .. why, vim.log.levels.WARN)
    end
    if not selection then
        return vim.notify("differ: no changed lines selected", vim.log.levels.WARN)
    end
    if self.staging.apply_lines(self.model, selection, not want_staged) then
        self:_after_staging()
    end
end

function View:stage_lines()
    self:_toggle_lines(true)
end

function View:unstage_lines()
    self:_toggle_lines(false)
end

-- ask `prompt` before an op that drops content, and whether to go ahead. the prompt
-- drains scheduled callbacks, so the model is checked again after it
---@param prompt string
---@return boolean
function View:_confirmed(prompt)
    local asked_on = self.model
    if vim.fn.confirm(prompt, "&Yes\n&No", 2) ~= 1 then
        return false
    end
    if self.model ~= asked_on then
        vim.notify(
            "differ: the diff changed while the prompt was up; nothing was changed",
            vim.log.levels.WARN
        )
        return false
    end
    return true
end

-- the confirm for dropping the staged change in slot `idx`, or in the whole file
---@param idx integer|nil
---@return string
function View:_drop_prompt(idx)
    local scope = idx and self.staging.drop_scope and self.staging.drop_scope(idx)
    if scope then
        return ("Unstage %s in %s? The staged change will be lost."):format(scope, self.model.path)
    end
    if idx and not self:_whole_file() and not self.staging.drops_entry then
        return ("Unstage hunk %d/%d in %s? The staged change will be lost."):format(
            idx,
            #self.model.hunks,
            self.model.path
        )
    end
    return ("Unstage %s? The staged change will be lost."):format(self.model.path)
end

-- u on a `!` hunk drops staged content no other side holds, so it confirms like X does
---@param idx integer
function View:_drop_hidden(idx)
    if self:_confirmed(self:_drop_prompt(idx)) then
        self.staging.unstage_hidden(idx)
    end
end

-- whether u on slot `idx`, or U when it's nil, needs a confirm before it runs
---@param idx integer|nil
---@return boolean
function View:_drops_unheld(idx)
    local unheld = self.staging and self.staging.unheld
    return unheld ~= nil and unheld(self.model, idx)
end

-- whether u on unmarked hunk `idx` drops staged content the whole change can't show
---@param idx integer
---@return boolean
function View:_drops_hidden(idx)
    if not (self.staging and self.staging.unstage_hidden) then
        return false
    end
    return vim.tbl_contains(self.staging.hidden_in or {}, idx)
end

-- hand the file-level half of the review walk to the panel: the next file with work
-- left on the `staged` pair, cycling past the list ends. s stops instead on a file whose
-- local view has something left, until dw finishes it or ]f leaves it. not View:step_file, which also
-- serves ]f / [f and file history; the review flow needs a worktree-status panel (it's
-- the only source that stages) and the state-aware step only that panel can make
---@param direction "next"|"prev"
---@param staged boolean
---@param refused boolean|nil  -- a hunk just refused: no stop or wrap notice
---@return boolean handled  -- moved, or stopped on this file
function View:_step_review_file(direction, staged, refused)
    local panel = require("differ.panel").current()
    if not panel then
        return false
    end
    local st = self.staging
    local offers_local = st ~= nil and st.toggle_local ~= nil and st.badge ~= "LOCAL"
    if not staged and offers_local and panel:has_local_work() then
        if refused then
            return true
        end
        local key = require("differ.ui.help").key(self.keymaps, "toggle_local")
        local msg = ("differ: %s has local changes: %s shows them"):format(self.model.path, key)
        vim.notify(msg, vim.log.levels.INFO)
        return true
    end
    if self:_review_done(staged) then
        panel:accept_review(staged)
    end
    return panel:step_review(direction, staged, true, refused)
end

-- whether no hunk here has anything left for the walk's key: stepping off leaves the
-- rest of the file as it is shown
---@param staged boolean
---@return boolean
function View:_review_done(staged)
    local want = self:_review_filter(staged)
    for i = 1, self:_slot_count() do
        if want(i) then
            return false
        end
    end
    return true
end

-- `names` joined while they fit LEFTOVER_WIDTH, the first always and whole, and the rest
-- as a count
---@param names string[]
---@return string
local function fit_names(names)
    local shown, width = { names[1] }, vim.api.nvim_strwidth(names[1])
    for i = 2, #names do
        width = width + 2 + vim.api.nvim_strwidth(names[i])
        if width > LEFTOVER_WIDTH then
            break
        end
        shown[i] = names[i]
    end
    local out = table.concat(shown, ", ")
    if #shown < #names then
        out = ("%s +%d"):format(out, #names - #shown)
    end
    return out
end

-- the walk's end: nothing left for the key. s names the rows it passed with changes
-- only the local view shows; what u leaves staged there (a move, a mode) isn't dw's
---@param staged boolean
function View:_walk_done(staged)
    local msg = staged and "differ: nothing left to unstage" or "differ: nothing left to stage"
    local panel = require("differ.panel").current()
    local left = (panel and not staged) and panel:review_leftover() or {}
    if #left > 0 then
        local paths = {}
        for i, e in ipairs(left) do
            paths[i] = e.path
        end
        local verb = #left == 1 and "has" or "have"
        local key = require("differ.ui.help").key(self.keymaps, "toggle_local")
        msg = ("%s (%s %s local changes: %s shows them)"):format(msg, fit_names(paths), verb, key)
    end
    vim.notify(msg, vim.log.levels.INFO)
end

-- the second tap of s / u: move to the next hunk that still has work left on it,
-- searching by staged state rather than by position, since the review rarely runs
-- start to finish in list order. three places to look, in order:
--
--   1. onward within this file, past hunks already dealt with
--   2. back round to this file's own remaining hunks, behind the cursor
--   3. the next file holding anything on this pair, cycling past the list ends
--
-- this file's leftovers come before the next file: you're already reading it, and
-- entering partway down is the usual way to end up with hunks behind the cursor. the
-- wrap lands on a hunk skipped on purpose too, which is what ]f is for. the
-- announcement only claims there's nothing left once all three have come up empty
---@param direction "next"|"prev"
---@param refused boolean|nil  -- the hunk under the cursor just refused: the walk says nothing of its own
function View:_step_review(direction, refused)
    local forward = direction == "next"
    local staged = not forward -- s hunts what's unstaged, u what's staged
    local col = self:_focused_column()
    local win = col.winid or vim.api.nvim_get_current_win()
    local lnum = vim.api.nvim_win_get_cursor(win)[1]
    local want = self:_review_filter(staged)

    local map = self:_hunk_map()
    local onward = (forward and nav.next_hunk or nav.prev_hunk)(map, lnum, want)
    if onward then
        return vim.api.nvim_win_set_cursor(win, { onward, 0 })
    end

    local back = (forward and nav.first_hunk or nav.last_hunk)(map, want)
    if back then
        vim.api.nvim_win_set_cursor(win, { back, 0 })
        if refused then
            return
        end
        return vim.notify(
            forward and "differ: wrapped to the first hunk left to stage"
                or "differ: wrapped to the last hunk left to unstage",
            vim.log.levels.INFO
        )
    end

    if self:_step_review_file(direction, staged, refused) then
        -- forward opens on the file's first unstaged hunk already; backward has to
        -- reach for the far end so u keeps unstaging through it
        if not forward then
            self:_focus_last_hunk()
        end
        return
    end

    if refused then
        return
    end
    self:_walk_done(staged)
end

-- toggle the staged state of the hunk under the cursor, marking it in place
-- rather than re-reading: the diff stays put and the opposite key (u after s) keeps
-- working on it
---@param want_staged boolean
function View:_toggle_hunk(want_staged)
    if not self:_can_stage_hunk() then
        return vim.notify("differ: hunk staging isn't available here", vim.log.levels.WARN)
    end
    local idx = self:_target_index()
    if not idx then
        return vim.notify("differ: no hunk under the cursor", vim.log.levels.WARN)
    end
    -- a partial hunk is neither, and both keys have something to do on it: s takes the
    -- lines the index is missing, u gives back the ones it holds
    local state = self:_hunk_state(idx)
    if state == (want_staged and "staged" or "unstaged") then
        return vim.notify(
            "differ: hunk already " .. (want_staged and "staged" or "unstaged"),
            vim.log.levels.INFO
        )
    end
    local changed, stuck = self:_apply_hunk(idx, want_staged)
    if changed then
        return self:_after_staging()
    end
    -- the source has said where this hunk's change can be taken whole, so carry the
    -- walk on rather than parking on a hunk this key can never move
    if stuck then
        self.stuck[want_staged and "staged" or "unstaged"][idx] = true
        self:_step_review(want_staged and "next" or "prev", true)
    end
end

-- repaint after a staging op: the panel counts, the staged shade, and the winbar
-- tally, which a `%!` winbar only redraws on its own when the cursor moves
function View:_after_staging()
    self:_forget_stuck()
    self.staging.refresh()
    self:_paint_staged()
    self:_paint_cursorline() -- re-lift the cursor tint above the fresh staged fill
    -- deferred past the mapping: on nvim 0.12 a repaint inside it leaves a `%S` statusline
    -- showing the key as `~@<fd>`
    vim.schedule(function()
        vim.cmd.redrawstatus({ bang = true })
    end)
end

-- S: stage every hunk in the file, or, when they're all staged already (nothing left to
-- do here), move on to the next file with something to stage. the file-level echo of s
-- advancing past the last hunk, minus its in-file wrap: S leaves no hunk behind to come
-- back for
function View:stage_all()
    if self:_can_stage_hunk() and not self:_review_done(false) and not self:_stage_confirmed() then
        return
    end
    local changed, refused = self:_toggle_all(true)
    if not changed and not refused and self:_can_stage_hunk() then
        if not self:_step_review_file("next", false) then
            self:_walk_done(false)
        end
    end
end

-- U: unstage every hunk, or, when none are staged (nothing to do), step back to the
-- previous file with something staged, landing on its last staged hunk
function View:unstage_all()
    if self:_can_stage_hunk() and self:_drops_unheld(nil) then
        local prompt = "Unstage all of %s? Some staged changes will be lost."
        if not self:_confirmed(prompt:format(self.model.path)) then
            return
        end
    end
    local changed, refused = self:_toggle_all(false)
    if not changed and not refused and self:_can_stage_hunk() then
        if self:_step_review_file("prev", true) then
            self:_focus_last_hunk() -- only when a previous file actually opened
        else
            self:_walk_done(true)
        end
    end
end

-- stage / unstage every hunk, through the source's whole-file op when it has one; the
-- panel refreshes once after the batch. returns whether anything changed (false when
-- already wholly in the target state), so S/U can fall through to file stepping, and
-- whether the source refused, which stays put instead
---@param want_staged boolean
---@return boolean changed, boolean refused
function View:_toggle_all(want_staged)
    if not self:_can_stage_hunk() then
        self:_refuse_stage(want_staged)
        return false, false
    end
    local changed, refused = false, false ---@type boolean, boolean|nil
    if self.staging.set_all then
        changed, refused = self.staging.set_all(self.model, want_staged)
    else
        local want = want_staged and "staged" or "unstaged"
        for i = 1, self:_slot_count() do
            if self:_hunk_state(i) ~= want then
                local moved, stuck = self:_apply_hunk(i, want_staged)
                if moved then
                    changed = true
                elseif not stuck then
                    refused = true
                    break
                end
            end
        end
    end
    if changed then
        self:_after_staging()
    end
    return changed, refused == true
end

-- the new-side line to land on once `h` is reverted: the cursor's own line, shifted by
-- whatever the revert added or removed above it. a cursor inside the reverted region
-- has no line of its own to return to, so it lands at the region's start
---@param h differ.Hunk
---@param lnum integer  -- the new-side line the cursor was on
---@return integer
local function reverted_focus(h, lnum)
    -- a zero-count hunk sits *after* new_start rather than covering it, which makes the
    -- region empty and every line either side of it fall through to the shift
    local first = h.new_count > 0 and h.new_start or h.new_start + 1
    local last = first + h.new_count - 1
    if lnum < first then
        return lnum
    end
    if lnum > last then
        return lnum + (h.old_count - h.new_count)
    end
    return first
end

-- put the new side's cursor on the buffer line rendering `new_lnum`, else the nearest
-- rendered line either side. unlike focus_new_line this never snaps to a hunk: the
-- line a revert leaves you on is unchanged context by definition, and staying on it is
-- the whole point
---@param new_lnum integer
function View:_hold_new_line(new_lnum)
    local col = self.columns[#self.columns]
    if not (col and col.winid and vim.api.nvim_win_is_valid(col.winid)) then
        return
    end
    local at, d = col.map.from_new[new_lnum], 1
    while not at and d <= #col.map.lines do
        at = col.map.from_new[new_lnum - d] or col.map.from_new[new_lnum + d]
        d = d + 1
    end
    if at then
        self:_set_row(at)
    end
end

-- X: throw the hunk under the cursor away, after a confirm. unlike s/u this doesn't
-- move a change between index and worktree, it destroys it, so the frozen model can't
-- just be marked: the hunk is spliced out and the diff re-renders around it. bound for
-- the whole worktree-status session; what's actually revertable is checked here
function View:revert_hunk()
    if not (self.can_stage and self.staging) then
        return vim.notify("differ: hunk revert isn't available here", vim.log.levels.WARN)
    end
    local revert = self.staging.revert
    if not revert then
        local why = self.staging.no_revert or "this hunk can't be reverted"
        return vim.notify("differ: " .. why, vim.log.levels.WARN)
    end
    -- a whole-file source reverts as one unit, so it takes slot 1 even where the diff
    -- draws a notice rather than hunks (a mode change, a bare rename, a submodule)
    local idx = self:_target_index()
    if not idx then
        return vim.notify("differ: no hunk under the cursor", vim.log.levels.WARN)
    end
    if self.staging.refuses_revert and self.staging.refuses_revert(self.model, idx) then
        return
    end
    -- a whole-file revert isn't partial, so it says so rather than counting hunks
    local label = self.staging.revert_label
    local prompt = label and ("Revert all of %s? This %s."):format(self.model.path, label)
        or ("Revert hunk %d/%d in %s?"):format(idx, #self.model.hunks, self.model.path)
    -- confirm() drains scheduled callbacks while it blocks, so the fs-watcher can
    -- re-source the view mid-prompt. idx and the prompt name the model that was on
    -- screen when it was asked; against a new one they'd take a different hunk, or a
    -- hunk in whatever file the panel moved to
    local asked_on = self.model
    if vim.fn.confirm(prompt, "&Yes\n&No", 2) ~= 1 then
        return
    end
    if self.model ~= asked_on then
        return vim.notify(
            "differ: the diff changed while the prompt was up; nothing was reverted",
            vim.log.levels.WARN
        )
    end

    -- a whole-file revert, or one taking the file's last hunk, leaves no diff at all
    local emptied = label ~= nil or #self.model.hunks == 1
    local hunk = self.model.hunks[idx] -- captured before the model is replaced
    local focus = self:cursor_new_line()

    if not revert(self.model, idx) then
        return
    end
    if emptied then
        return self:_show_reverted(nil)
    end
    -- stay where the reverted hunk was rather than being pulled to the next one
    self:_show_reverted(
        require("differ.model.diff").revert_hunk(self.model, idx),
        focus and reverted_focus(hunk, focus)
    )
end

-- rerender on `model` after a revert, the cursor held on its new-side line `focus`.
-- nil `model` is a revert that left no diff
---@param model differ.DiffModel|nil
---@param focus? integer
function View:_show_reverted(model, focus)
    -- nothing left to show here, and the refresh has just dropped the entry from the
    -- panel: hand over to whatever took its place rather than stranding the window on
    -- an empty diff
    if not model then
        self.staging.refresh()
        -- that refresh ends the session when this was the change set's last change, and
        -- reports it; only speak up when the panel is still there but has nowhere to go
        local panel = require("differ.panel").current()
        if panel and not panel:open_nearest(true) then
            vim.notify("differ: no changes left", vim.log.levels.INFO)
        end
        return
    end
    local opened = self:_opened_folds() -- before rerender replaces col.folds
    self:_forget_stuck() -- the hunks renumber around the ones that just left
    self.model = model
    self:rerender({ layout = self.layout, context = self.context, deep_diff = self.deep_diff })
    self:_apply_folds(opened)
    if focus then
        self:_hold_new_line(focus)
    end
    self.staging.refresh()
    self:_paint_staged()
    self:_paint_cursorline()
end

-- X on a visual selection: those lines go back to the view's old side, after a confirm.
-- the view rebuilds its model from the reverted text, as revert_hunk does
function View:revert_lines()
    local selection = self:_selected_lines()
    local revert = self.staging and self.staging.revert_lines
    if not revert then
        local why = self.staging and self.staging.no_revert_lines
        if not why and self:_whole_file() then
            why = "this file reverts whole, not by line"
        end
        why = why or "line revert isn't available here"
        return vim.notify("differ: " .. why, vim.log.levels.WARN)
    end
    if not selection then
        return vim.notify("differ: no changed lines selected", vim.log.levels.WARN)
    end
    local refuses = self.staging.refuses_revert_lines
    if refuses and refuses(self.model, selection) then
        return
    end
    local n = vim.tbl_count(selection.old) + vim.tbl_count(selection.new)
    local unit = "lines"
    if n == 1 then
        unit = "line"
    end
    if not self:_confirmed(("Revert %d %s in %s?"):format(n, unit, self.model.path)) then
        return
    end

    local focus = self:cursor_new_line()
    local ok, _, reverted = revert(self.model, selection)
    if not ok then
        return
    end
    -- a frozen source re-reads the view itself, from the panel list refreshed here
    if not reverted then
        return self.staging.refresh()
    end

    local model = self.model
    if reverted.old_text == model.old_text then
        return self:_show_reverted(nil)
    end
    if focus then
        -- last to first, so a hunk's worktree lines are still where `focus` counts them
        for i = #reverted.hunks, 1, -1 do
            focus = reverted_focus(reverted.hunks[i], focus)
        end
    end
    self:_show_reverted(
        require("differ.model.diff").build({
            path = model.path,
            old_rev = model.old_rev,
            new_rev = model.new_rev,
            old_text = model.old_text,
            new_text = reverted.old_text,
            head = model.head,
            root = model.root,
        }),
        focus
    )
end

-- jump-to-file (the `de` verb): leave the diff and open the real file on disk
-- at the line under the cursor, mapped to its new-side line. the session lives
-- in its own tabpage, so this ends it (dropping that tab) and opens the real
-- file back in the tab :Differ was invoked from, where you'll keep working
function View:jump_to_file()
    local root = self.model.root
    if not root then
        vim.notify("differ: this diff has no file to jump to", vim.log.levels.WARN)
        return
    end
    local abs = root .. "/" .. self.model.path
    if not on_disk(abs) then
        -- e.g. a pure deletion: the new side has no file on disk to open
        vim.notify(("differ: %s is not on disk"):format(self.model.path), vim.log.levels.WARN)
        return
    end

    local col = self:_focused_column()
    local win = (col.winid and vim.api.nvim_win_is_valid(col.winid)) and col.winid
        or vim.api.nvim_get_current_win()
    local target, tcol = self:_disk_pos(col, win, abs)

    -- end the session: closing the panel/history tabcloses the differ tab (via its
    -- on_close). then hop back to the invoking tab and open the real file there, so
    -- the diff tab doesn't linger. the owner carries the tab to return to
    local owner = require("differ.panel").current() or require("differ.history").current()
    local return_tab = owner and owner.return_tab
    if owner then
        owner:close()
    else
        self:close()
    end
    if return_tab and vim.api.nvim_tabpage_is_valid(return_tab) then
        vim.api.nvim_set_current_tabpage(return_tab)
    end
    -- if abs is already loaded (e.g. edited but left unsaved after a prior
    -- jump-to-file), switch to that buffer instead of :edit, which would force a
    -- disk reload and refuse with E37 over the unsaved changes
    local bufnr = find_buf(abs)
    if bufnr and vim.api.nvim_buf_is_loaded(bufnr) then
        vim.api.nvim_win_set_buf(0, bufnr)
    else
        vim.cmd.edit(vim.fn.fnameescape(abs))
    end
    if target then
        place_cursor(target, tcol)
    end
end

-- the real-file (new-side) position for de/df: the cursor line's mapped `new` line
-- plus its column, but the column is carried only when the cursor's own line
-- maps 1:1 to a new-side line. a deleted/meta line redirects to a different line where
-- the column is meaningless, so it lands at column 0 there
---@param col differ.ViewColumn
---@param win integer
---@return integer|nil line, integer col
function View:_file_pos(col, win)
    local crow, ccol = unpack(vim.api.nvim_win_get_cursor(win))
    local target = nav.file_line(col.map, crow)
    local here = col.map.lines[crow]
    local tcol = (target and here and here.new == target) and ccol or 0
    return target, tcol
end

-- whether the new side is some other text than the worktree file: the index in the
-- commit preview, a commit, a pr head
---@return boolean
function View:_new_side_off_disk()
    return self.model.new_rev ~= "WORKTREE" and self.model.new_text ~= nil
end

-- _file_pos carried into the worktree file `abs`: its loaded buffer, unsaved edits
-- included, else the file on disk. the column holds only on a line that carries unchanged
---@param col differ.ViewColumn
---@param win integer
---@param abs string
---@return integer|nil line, integer col
function View:_disk_pos(col, win, abs)
    local target, tcol = self:_file_pos(col, win)
    if not (target and self:_new_side_off_disk()) then
        return target, tcol
    end
    local bufnr = find_buf(abs)
    local lines ---@type string[]
    if bufnr and vim.api.nvim_buf_is_loaded(bufnr) then
        lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    elseif vim.fn.filereadable(abs) == 1 then
        lines = vim.fn.readfile(abs)
    else
        return nil, 0 -- unreadable: nvim opens it empty, so there's no line to carry to
    end
    local new_text = self.model.new_text --[[@as string]]
    local line, unchanged = carry(new_text, joined(lines, new_text), #lines, target)
    return line, unchanged and tcol or 0
end

-- whether edit-in-review applies: the diff is the working tree (or index) against its
-- immediate committed/staged base, so every shown hunk is an uncommitted change and the
-- file on disk is the editable target. the daily staging sources qualify (HEAD<->worktree,
-- INDEX<->worktree, HEAD<->index); a `<rev><->worktree` open (`:Differ HEAD~1`, `main...`)
-- does not, since it folds in committed history you can't edit in place, and committed
-- sources (rev<->rev, history, PR) never do
---@return boolean
function View:_editable_source()
    return require("differ.git.rev").editable(self.model.old_rev, self.model.new_rev)
end

-- edit-in-review: pop the real working-tree file into a transient editable
-- window at the cursor's mapped new-side line, keeping the session. unlike
-- jump_to_file this never tears down the diff: you edit, `:w`, and the worktree
-- watcher re-sources the diff in place (cursor held near its hunk). the projection
-- buffer and line map are untouched (invariant 2); you edit the real file's own
-- buffer, so LSP / treesitter / undo all work natively. a file not on disk (a
-- deletion) has nothing to edit, and _edit_target says so
function View:edit_file()
    if not self:_editable_source() then
        return vim.notify(
            "differ: editing applies to uncommitted (worktree/staged) changes only",
            vim.log.levels.WARN
        )
    end
    -- read before leave: leaving re-sources the view and moves its cursor
    local t = self:_edit_target()
    if not t then
        return
    end
    if self.staging and self.staging.leave then
        self.staging.leave()
    end
    self:_open_edit_window(t.abs, t.target, t.tcol, t.anchor_win)
end

-- edit-beside for committed sources (the pr review): the same split mechanics as
-- edit_file but without the uncommitted-source gate. the caller owns the policy; the
-- split shows the worktree file while the diff keeps its pinned source, so no live
-- re-source follows a :w
function View:edit_beside()
    local t = self:_edit_target()
    if not t then
        return
    end
    self:_open_edit_window(t.abs, t.target, t.tcol, t.anchor_win)
end

-- zoom-edit (the pr `de`): open the real on-disk file full-screen in its own tabpage
-- at the cursor's mapped new-side line, leaving the invoking tab untouched; the
-- diff, panel and cursor are exactly as left when the zoom closes. a repeat while the
-- zoom tab is open refocuses it rather than stacking tabs
function View:edit_tab()
    local t = self:_edit_target()
    if not t then
        return
    end
    local return_tab = vim.api.nvim_get_current_tabpage()
    if self.zoom_tab and vim.api.nvim_tabpage_is_valid(self.zoom_tab) then
        vim.api.nvim_set_current_tabpage(self.zoom_tab)
    else
        vim.cmd.tabnew()
        self.zoom_tab = vim.api.nvim_get_current_tabpage()
        self:_arm_zoom_return(self.zoom_tab, return_tab)
    end
    -- if abs is already loaded (e.g. unsaved edits from an earlier zoom), switch to
    -- that buffer instead of :edit, which would refuse with E37 over the changes
    local bufnr = find_buf(t.abs)
    if bufnr and vim.api.nvim_buf_is_loaded(bufnr) then
        local prev = vim.api.nvim_get_current_buf()
        vim.api.nvim_win_set_buf(0, bufnr)
        -- drop the fresh tabnew scratch so repeated zooms don't leak no-name buffers
        if
            prev ~= bufnr
            and vim.api.nvim_buf_get_name(prev) == ""
            and not vim.bo[prev].modified
        then
            pcall(vim.api.nvim_buf_delete, prev, {})
        end
    else
        vim.cmd.edit(vim.fn.fnameescape(t.abs))
    end
    if t.target then
        place_cursor(t.target, t.tcol)
    end
end

-- hop back to `return_tab` once the zoom tab closes (:q on its last window).
-- TabClosed reports shifting tab numbers, not handles, so the callback just checks
-- the zoom tab's validity; the hop is scheduled because the closing tab is still
-- collapsing when the autocmd fires. splits inside the zoom tab don't trigger it,
-- only the tab itself going away does
---@param zoom_tab integer
---@param return_tab integer
function View:_arm_zoom_return(zoom_tab, return_tab)
    -- key on self.id so a second view's zoom doesn't clobber this one's guard
    local group = vim.api.nvim_create_augroup("differ.view.zoom." .. self.id, { clear = true })
    self._zoom_group = group -- a session that ends with the zoom tab still open drops it
    vim.api.nvim_create_autocmd("TabClosed", {
        group = group,
        callback = function()
            if vim.api.nvim_tabpage_is_valid(zoom_tab) then
                return -- some other tab closed
            end
            pcall(vim.api.nvim_del_augroup_by_id, group)
            self._zoom_group = nil
            vim.schedule(function()
                if vim.api.nvim_tabpage_is_valid(return_tab) then
                    vim.api.nvim_set_current_tabpage(return_tab)
                end
            end)
        end,
    })
end

-- resolve the on-disk file + the cursor's mapped new-side position for the edit
-- verbs, or nil (with a notification) when the source has no root or the file isn't
-- on disk (e.g. a pure deletion)
---@return { abs: string, target: integer|nil, tcol: integer, anchor_win: integer|nil }|nil
function View:_edit_target()
    local root = self.model.root
    if not root then
        vim.notify("differ: this diff has no file to edit", vim.log.levels.WARN)
        return nil
    end
    local abs = root .. "/" .. self.model.path
    if not on_disk(abs) then
        vim.notify(("differ: %s is not on disk"):format(self.model.path), vim.log.levels.WARN)
        return nil
    end
    local col = self:_focused_column()
    local win = (col.winid and vim.api.nvim_win_is_valid(col.winid)) and col.winid
        or vim.api.nvim_get_current_win()
    local target, tcol = self:_disk_pos(col, win, abs)
    return { abs = abs, target = target, tcol = tcol, anchor_win = col.winid }
end

-- open (or reuse) the edit window and load `abs` at `target`. split off the diff
-- window so the diff stays visible and live-updates beside the edit; a WinClosed
-- hook keeps `edit_win` in sync when the user closes it natively (`:q`)
---@param abs string
---@param target integer|nil
---@param tcol integer  -- the new-side column carried from the diff cursor
---@param anchor_win integer|nil  -- a diff window to split from
function View:_open_edit_window(abs, target, tcol, anchor_win)
    if self.edit_win and vim.api.nvim_win_is_valid(self.edit_win) then
        vim.api.nvim_set_current_win(self.edit_win)
    else
        -- split from the diff window, not the panel (`:Differ edit` runs with the
        -- panel focused), so the new window lands beside the diff
        if anchor_win and vim.api.nvim_win_is_valid(anchor_win) then
            vim.api.nvim_set_current_win(anchor_win)
        end
        vim.cmd("rightbelow split")
        local win = vim.api.nvim_get_current_win()
        require("differ.git").exempt(win)
        self.edit_win = win
        -- grouped, not a bare `once`: a window the user never closes would otherwise
        -- leave an autocmd nothing can reach to remove
        self._edit_group =
            vim.api.nvim_create_augroup("differ.view.edit." .. self.id, { clear = true })
        vim.api.nvim_create_autocmd("WinClosed", {
            pattern = tostring(win),
            group = self._edit_group,
            once = true,
            callback = function()
                if self.edit_win == win then
                    self.edit_win = nil
                end
            end,
        })
        vim.api.nvim_create_autocmd("WinEnter", {
            group = self._edit_group,
            callback = function()
                self:_rearm_edit_map()
            end,
        })
    end
    vim.cmd.edit(vim.fn.fnameescape(abs))
    if target then
        place_cursor(target, tcol)
    end
    -- bind g? on the real-file buffer too, so the cheatsheet is reachable from the
    -- edit window (shadows native g?/rot13, inert in this review flow). recorded
    -- because that buffer is the user's: teardown has to take the map off by hand
    self:_drop_edit_map() -- a reused edit window may hold an earlier file's map
    self:_bind_edit_map(vim.api.nvim_get_current_buf())
end

-- hold g? on `buf`, keeping the file's own buffer-local map for teardown to put back
---@param buf integer
function View:_bind_edit_map(buf)
    local fn = function()
        self:show_help()
    end
    local held = keymap.hold(buf, self.keymaps.help, fn, "differ: keymap help")
    self._edit_map = { buf = buf, spec = self.keymaps.help, fn = fn, held = held }
end

-- the real file buffer is shared (the merge tool loads the same bufnr on a conflicted
-- path), so g? can be taken off under us. re-arm on focus, leaving any other buffer-local
-- g? in place
function View:_rearm_edit_map()
    local m = self._edit_map
    if not m or not self.edit_win or vim.api.nvim_get_current_win() ~= self.edit_win then
        return
    end
    -- only the buffer we bound; a file swapped into the window isn't ours to map
    if
        not vim.api.nvim_buf_is_valid(m.buf)
        or vim.api.nvim_win_get_buf(self.edit_win) ~= m.buf
        or keymap.mapped(m.buf, m.spec)
    then
        return
    end
    -- the same fn so release still matches it; holding again would record no prior and
    -- lose the first hold's
    bind(m.buf, m.spec, m.fn, "differ: keymap help")
end

-- take our g? back off the real file buffer and put back what it replaced. it isn't
-- ours to delete, so nothing reclaims the mapping for us
function View:_drop_edit_map()
    if not self._edit_map then
        return
    end
    keymap.release(self._edit_map.buf, self._edit_map.held)
    self._edit_map = nil
end

-- drop the edit window without losing work: a window holding unsaved edits is left
-- open (it's a normal file window, harmless to keep), otherwise it's closed. either
-- way `edit_win` is cleared. called on a file switch (stale window) and on teardown
function View:_release_edit_window()
    self:_drop_edit_map()
    local win = self.edit_win
    self.edit_win = nil
    if not (win and vim.api.nvim_win_is_valid(win)) then
        return
    end
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].modified then
        return -- keep the user's unsaved real-file window
    end
    pcall(vim.api.nvim_win_close, win, false)
end

-- the diff buffer is the session anchor: when it leaves its window the whole session
-- ends, so there's never a live state without the diff on screen. each column's window
-- is guarded against a swap-in-place (a picker / :edit loading another file into it)
-- and a close (`:q`). re-armed after every relayout since the windows change
function View:_arm_close_guard()
    armed_view = self -- this view now owns the close-teardown; supersede any prior one
    local group = vim.api.nvim_create_augroup("differ.viewclose." .. self.id, { clear = true })
    self._close_group = group
    for _, col in ipairs(self.columns) do
        local win = col.winid
        if
            col.bufnr
            and vim.api.nvim_buf_is_valid(col.bufnr)
            and win
            and vim.api.nvim_win_is_valid(win)
        then
            local tab = vim.api.nvim_win_get_tabpage(win)
            require("differ.git").guard(win, col.bufnr, {
                group = group,
                on_away = function()
                    self:_on_diff_lost(tab)
                end,
            })
            vim.api.nvim_create_autocmd("WinClosed", {
                group = group,
                pattern = tostring(win),
                callback = function()
                    -- our own programmatic closes (layout toggle, teardown)
                    if self._suppress_close then
                        return
                    end
                    -- window changes (closing the panel, the session tab) aren't
                    -- allowed inside WinClosed
                    vim.schedule(function()
                        self:_on_diff_lost(tab)
                    end)
                end,
            })
        end
    end
end

-- a diff column's window was swapped away or closed: tear down the whole session via
-- its owner, or just this view when nothing in `tab` carries out
---@param tab integer  the session's tab, possibly closed by now
function View:_on_diff_lost(tab)
    -- only the current session's view tears down (a recycled buffer can fire a stale
    -- view's guard); a newer session may have armed, or this view been torn down another
    -- way, since the leave
    if self ~= armed_view or self._closing or #self.columns == 0 then
        return
    end
    self._closing = true
    -- an aborted switch (e.g. :edit of an unreadable file) can leave the diff fully on
    -- screen: only skip when every column is still shown. any column gone (a
    -- swap-in-place, a split-pane :q) means the diff is broken, so tear the session down
    local all_shown = true
    local repurposed -- a buffer the user navigated to in a surviving diff window
    for _, col in ipairs(self.columns) do
        if not (col.bufnr and #vim.fn.win_findbuf(col.bufnr) > 0) then
            all_shown = false
            if col.winid and vim.api.nvim_win_is_valid(col.winid) then
                local newbuf = vim.api.nvim_win_get_buf(col.winid)
                if newbuf ~= col.bufnr then
                    repurposed = newbuf -- a picker / :edit loaded this in place
                end
            end
        end
    end
    if all_shown then
        self._closing = false
        return
    end
    -- a session may own the swapped-in buffer as an in-session page (pr's overview,
    -- reached by a Ctrl-O jump / :edit into the diff window): let it re-enter that
    -- page in place instead of tearing the session down
    if repurposed and self.on_repurpose and self.on_repurpose(repurposed) then
        self._closing = false -- kept alive as an in-session page, like every other keep-alive
        return
    end
    -- end the session, carrying any swapped-in buffer out to the launch tab
    require("differ.git").navigate_away(repurposed, self, tab)
end

-- lay the columns into windows. the first column anchors on its existing window
-- (or the current one on first open); extra columns reuse their window or vsplit
-- a fresh one; >1 column cursor-binds and syncs scroll. single authority for open +
-- layout toggle
---@param opened differ.view.OpenedFolds
function View:_relayout(opened)
    local anchor = self.columns[1].winid
    if not (anchor and vim.api.nvim_win_is_valid(anchor)) then
        anchor = vim.api.nvim_get_current_win()
        self.columns[1].winid = anchor
    end
    self:_setup_window(anchor, self.columns[1].bufnr)
    vim.api.nvim_set_current_win(anchor)

    for i = 2, #self.columns do
        local col = self.columns[i]
        if not (col.winid and vim.api.nvim_win_is_valid(col.winid)) then
            vim.cmd("rightbelow vsplit")
            col.winid = vim.api.nvim_get_current_win()
        end
        self:_setup_window(col.winid, col.bufnr)
        -- a :setlocal in the first column doesn't reach a new buffer
        for _, opt in ipairs(WRAP_OPTIONS) do
            set_wo(col.winid, opt, vim.wo[anchor][opt])
        end
    end

    if #self.columns > 1 then
        for _, col in ipairs(self.columns) do
            set_wo(col.winid, "cursorbind", true)
        end
        vim.api.nvim_set_current_win(self.columns[1].winid)
    end
    self:_apply_folds(opened) -- windows now exist; build the folds over unchanged regions
    self:_arm_lockstep()
    self:_paint_cursorline() -- windows now exist; show the cursor line over the bg
    self:_arm_close_guard() -- re-arm now the winids are current
end

-- open the view: stacked takes the current window, split adds a pane in lockstep
---@return differ.View
function View:open()
    self:_relayout(NONE_OPENED)
    self:_focus_first_hunk() -- land on the first hunk; the tinted cursor line shows its kind
    self:_paint_cursorline()
    return self
end

-- tear down a single column's window (if any) and buffer. `keep_win` spares that
-- window from closing (the pr overview repurposes it for the page), still dropping
-- the synthetic buffer
---@param col differ.ViewColumn|nil
---@param keep_win integer|nil
function View:_discard(col, keep_win)
    if not col then
        return
    end
    by_buf[col.bufnr] = nil
    statuscolumn.clear(col.bufnr)
    -- the buffer delete below takes the cursor-line autocmds with it, but not the group
    -- they sat in; drop that too so a long session doesn't accrue one per diff buffer
    pcall(vim.api.nvim_del_augroup_by_name, "differ.cursorline." .. col.bufnr)
    -- only close a window we still own: if the user swapped another buffer into it
    -- (a picker / :edit), it's theirs now, so leave it (and the navigation) alone
    if
        col.winid
        and col.winid ~= keep_win
        and vim.api.nvim_win_is_valid(col.winid)
        and vim.api.nvim_win_get_buf(col.winid) == col.bufnr
    then
        -- our own close: don't let the close guard mistake it for a user close
        self._suppress_close = true
        pcall(vim.api.nvim_win_close, col.winid, true)
        self._suppress_close = false
    end
    -- the forced wipe below closes any window still showing the buffer, which would
    -- defeat keep_win; hand that window a throwaway first (the caller repaints over
    -- it, and bufhidden=wipe drops it then)
    if
        col.winid
        and col.winid == keep_win
        and vim.api.nvim_win_is_valid(col.winid)
        and vim.api.nvim_win_get_buf(col.winid) == col.bufnr
    then
        local placeholder = vim.api.nvim_create_buf(false, true)
        vim.bo[placeholder].bufhidden = "wipe"
        vim.api.nvim_win_set_buf(col.winid, placeholder)
    end
    if vim.api.nvim_buf_is_valid(col.bufnr) then
        vim.api.nvim_buf_delete(col.bufnr, { force = true })
    end
end

-- close all windows and delete all buffers owned by the view. `keep_win` leaves
-- one window open for the caller to repurpose (the pr overview paints its page
-- into it)
---@param keep_win integer|nil
function View:close(keep_win)
    self._closing = true -- block the WinClosed guard for the duration of teardown
    if armed_view == self then
        armed_view = nil
    end
    for _, field in ipairs({ "_close_group", "_zoom_group", "_edit_group", "_lockstep_group" }) do
        if self[field] then
            pcall(vim.api.nvim_del_augroup_by_id, self[field])
            self[field] = nil
        end
    end
    self:_release_edit_window() -- drop any edit-in-review window (keeps it if unsaved)
    for _, col in ipairs(self.columns) do
        self:_discard(col, keep_win)
    end
    self.columns = {}
end

return View
