-- file panel: the persistent sidebar listing a change set. source-agnostic
-- by design: it renders FileEntry sections, owns fold/listing state and the
-- window, and calls `on_select(entry)` when a file is chosen. the local frontend
-- feeds it git changes (phase 2); the PR frontend reuses it verbatim (phase 4),
-- only swapping the model source. it owns *which file*; the View owns *how it
-- renders*, so selecting a file re-sources the existing View (separation of
-- concerns). pure tree/line logic lives in panel/tree.lua + panel/render.lua

local tree = require("differ.panel.tree")
local render = require("differ.panel.render")
local set_wo = require("differ.util.win").set_local
local no_columns = require("differ.util.win").no_columns
local ensure_origin = require("differ.util.win").ensure_origin
local bind = require("differ.util.keymap").bind
local highlights = require("differ.ui.highlights")

local ns = vim.api.nvim_create_namespace("differ.panel")
local open_ns = vim.api.nvim_create_namespace("differ.panel.open")
local WINBAR_EXPR = '%!v:lua.require("differ.ui.winbar").panel()'
local CTRL_D = vim.api.nvim_replace_termcodes("<C-d>", true, false, true)
local CTRL_U = vim.api.nvim_replace_termcodes("<C-u>", true, false, true)

---@type differ.Panel|nil -- the live panel, for runtime API (Panel.current())
local current = nil

-- a file entry's identity across a list rebuild: every path holds one row
---@param entry differ.FileEntry|nil
---@return string|nil
local function entry_key(entry)
    if not entry then
        return nil
    end
    return entry.path
end

-- a `(glyph, hl)` provider backed by nvim-web-devicons, or nil when it's absent
-- (icons degrade away cleanly). resolved once per panel
---@return nil|fun(path: string): string|nil, string|nil
local function devicon_provider()
    local ok, devicons = pcall(require, "nvim-web-devicons")
    if not ok then
        return nil
    end
    return function(path, nested)
        if nested then
            return devicons.get_icon(".git", "git", { default = true })
        end
        local name = path:match("[^/]+$") or path
        local ext = name:match("%.([^.]+)$")
        return devicons.get_icon(name, ext, { default = true })
    end
end

-- rows painted from column 0 to the line's end, or to the operation row's verb_end
---@type table<string, string>
local LINE_HL = {
    root = "differPanelRoot",
    operation = "differPanelOperation",
    continue = "differPanelContinue",
    help = "differPanelHelp",
    footrev = "differPanelHelp",
}

-- `one` takes the path; `many` the names of the files that lose content
---@class differ.panel.DropPrompt
---@field one string
---@field many string

---@class differ.panel.DropPrompts
---@field stage differ.panel.DropPrompt
---@field unstage differ.panel.DropPrompt

---@class differ.panel.Section
---@field title string|nil
---@field entries differ.FileEntry[]

-- file-level staging hooks (slice C); supplied by the local frontend for the
-- working-tree source, nil otherwise (rev-pair lists aren't stageable)
---@class differ.panel.Actions
---@field stage fun(entry: differ.FileEntry): boolean|nil  -- false: refused, nothing moved
---@field unstage fun(entry: differ.FileEntry)
---@field stage_drops? fun(entries: differ.FileEntry[]): table<differ.FileEntry, true>  -- s/S warn on these
---@field drop_prompts? differ.panel.DropPrompts  -- what s/S and u/U ask when a drops hook says so
---@field unstage_drops? fun(entries: differ.FileEntry[]): table<differ.FileEntry, true>  -- u/U warn on these
---@field stage_all fun(): boolean|nil  -- false: refused, nothing moved
---@field unstage_all fun()
---@field discard fun(entry: differ.FileEntry)
---@field discard_refusals? fun(entries: differ.FileEntry[]): table<differ.FileEntry, string>  -- X's refusals
---@field discard_prompt? fun(entry: differ.FileEntry): string|nil  -- X's confirm where it isn't a discard
-- recompute sections after an op. `reads` is opaque here: the chrome sources and
-- on_refresh get it back
---@field reload fun(): differ.panel.Section[], any

---@class differ.Panel
---@field bufnr integer
---@field winid integer|nil
---@field origin_win integer|nil
---@field return_tab integer|nil
---@field session_tab integer|nil
---@field reopen (fun(): differ.vim_session.Reopen)|nil -- set by the local git session
---@field root string|nil -- the repo's absolute path: local git panels, pr panels with a local clone
---@field progress boolean  -- file-position meter in the panel winbar
---@field sections differ.panel.Section[]
---@field listing "tree"|"name"
---@field collapsed table<string, table<string, boolean>>  -- section key -> dir path -> folded
---@field on_select fun(entry: differ.FileEntry): boolean|nil -- false = stale, already reported
---@field on_close fun()|nil
---@field on_external_change fun()|nil
---@field on_empty fun()|nil
---@field on_refresh fun(reads: any)|nil
---@field on_staged fun(paths: table<string, boolean>|nil, reads: any)|nil
---@field header_label string|nil
---@field chrome_sources { footer?: string|(fun(reads: any): string|nil), operation?: (fun(reads: any): string|nil) }
---@field chrome { footer?: string, operation?: string } -- chrome_sources as last read
---@field actions differ.panel.Actions|nil
---@field keymaps table<string, string|string[]|false>
-- session-supplied buffer maps (e.g. pr viewed nav) the generic panel doesn't own
---@field extra_keymaps differ.panel.ExtraMap[]|nil
-- fired after a ]f/[f step, for an optional session hook (the pr forward-auto-mark)
---@field on_step fun(direction: "next"|"prev", left: differ.FileEntry|nil, new: differ.FileEntry)|nil
---@field review differ.panel.ReviewHooks|nil
---@field walk_order string[]|nil  -- the file rows' keys, in list order, when the open file opened
---@field icon_for nil|fun(path: string, nested: boolean|nil): string|nil, string|nil
---@field position string
---@field height integer
---@field width integer
---@field content_width integer|nil  -- column the list + pinned counts occupy; capped under window width for top/bottom
---@field lines string[]
---@field meta differ.panel.LineMeta[]
---@field file_total integer|nil  -- total files in the change set (fold-independent)
---@field file_numbers table<string, integer>|nil  -- path -> 1-based position in the change set (fold-independent)
---@field add_total integer|nil  -- total additions across the change set (diff --stat, on the help line)
---@field del_total integer|nil  -- total deletions across the change set
---@field augroup integer|nil  -- autocmd group for the external-change refresh
---@field win_augroup integer|nil  -- autocmd group for the resize re-fit
---@field selected_row integer|nil  -- meta row of the open file, nil while a fold hides it
---@field selected_key string|nil  -- that file's identity, so render can re-derive the
---  row after a rebuild shuffles it
---@field left_at integer|nil  -- the row the opened file sat at when a rebuild dropped it
local Panel = {}
Panel.__index = Panel

---@class differ.panel.Opts
---@field sections differ.panel.Section[]
---@field on_select fun(entry: differ.FileEntry): boolean|nil -- false = stale, already reported
---@field on_close? fun()  -- runs on :close (e.g. tear down the driven view)
---@field on_external_change? fun() -- re-source list + diff after an outside git change
-- fired when a refresh leaves the change set empty; the session decides what that means
-- (the local frontend ends the session). only reachable with `actions`, so rev-pair and
-- pr panels, whose lists never reload, never fire it
---@field on_empty? fun()
-- fired after every list reload, whatever drove it. the local frontend re-baselines its
-- change signature here, so the panel's own staging keys are recorded as differ's doing
-- and the watcher doesn't read them back as an outside change
---@field on_refresh? fun(reads: any)
-- fired after the panel's own staging keys, so the session can re-source the diff it
-- drives, with the reads of the reload just before it. separate from on_refresh, which
-- every reload fires: the diff window's own s / u keep their frozen marks
---@field on_staged? fun(paths: table<string, boolean>|nil, reads: any)
---@field header_label? string  -- the header line: a repo path, or "owner/repo" for a pr
-- rev spec shown under "Showing changes for:"; a function is re-read on every reload, as
-- is `operation`, the in-progress git operation
---@field footer? string|fun(reads: any): string|nil
---@field operation? fun(reads: any): string|nil
---@field reads? any -- what the opening listing read, for the first chrome read
---@field actions? differ.panel.Actions -- file-level staging hooks (slice C)
---@field keymaps? table<string, string|string[]|false> -- resolved panel action -> lhs
---@field extra_keymaps? differ.panel.ExtraMap[] -- session maps (pr viewed nav)
---@field on_step? fun(direction: "next"|"prev", left: differ.FileEntry|nil, new: differ.FileEntry)
---@field review? differ.panel.ReviewHooks -- the staging walk's memory of rows passed as they are
---@field icons? boolean -- filetype devicons (default true when available)
---@field listing? "tree"|"name"
---@field position? "bottom"|"top"|"left"|"right"
---@field height? integer
---@field width? integer
---@field progress? boolean -- file-position meter in the panel winbar (default on)

-- rows the review walk has stepped off with nothing left for its key, remembered by the
-- session until the file or its index entry changes. `staged` is the walk: false for s
---@class differ.panel.ReviewHooks
---@field accept fun(entry: differ.FileEntry, staged: boolean)
---@field accepted fun(entry: differ.FileEntry, staged: boolean): boolean
---@field has_local fun(entry: differ.FileEntry): boolean  -- the row has a local view to send it to
---@field local_paths fun(): table<string, boolean>  -- the paths whose local view has lines to show

---@class differ.panel.ExtraMap
---@field spec string|string[]|false  -- resolved lhs (a keymaps value)
---@field fn fun()
---@field desc string
---@field mode? string|string[] -- keymap mode (default normal; pr range-comment uses "x")

-- build a panel (buffer only; the window is created on :open, so it's headless-
-- constructible for tests)
---@param opts differ.panel.Opts
---@return differ.Panel
function Panel.new(opts)
    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.bo[bufnr].buftype = "nofile"
    -- "hide", not "wipe": set_position closes + reopens the window, and the panel
    -- owns the buffer's lifecycle explicitly via :close()
    vim.bo[bufnr].bufhidden = "hide"
    vim.bo[bufnr].swapfile = false
    vim.bo[bufnr].filetype = "differpanel"
    vim.bo[bufnr].modifiable = false
    -- name it so the statusline shows "differ://panel" rather than "[Scratch]"
    -- (#bufnr fallback guards the rare case the bare name is already taken)
    if not pcall(vim.api.nvim_buf_set_name, bufnr, "differ://panel") then
        pcall(vim.api.nvim_buf_set_name, bufnr, "differ://panel#" .. bufnr)
    end
    local self = setmetatable({
        bufnr = bufnr,
        sections = opts.sections,
        on_select = opts.on_select,
        on_close = opts.on_close,
        on_external_change = opts.on_external_change,
        on_empty = opts.on_empty,
        on_refresh = opts.on_refresh,
        on_staged = opts.on_staged,
        header_label = opts.header_label,
        chrome_sources = { footer = opts.footer, operation = opts.operation },
        chrome = {},
        actions = opts.actions,
        extra_keymaps = opts.extra_keymaps,
        on_step = opts.on_step,
        review = opts.review,
        keymaps = vim.tbl_extend(
            "force",
            require("differ.config").defaults.keymaps,
            opts.keymaps or {}
        ),
        icon_for = opts.icons ~= false and devicon_provider() or nil,
        listing = opts.listing or "tree",
        position = opts.position or "bottom",
        height = opts.height or 7,
        width = opts.width or 35,
        progress = opts.progress ~= false, -- default on; only an explicit false disables it
        collapsed = {},
        lines = {},
        meta = {},
    }, Panel)
    self:_read_chrome(opts.reads)
    return self
end

-- 1-based line of the first file row, or 1 if there are none
---@return integer
function Panel:_first_file_line()
    for i, m in ipairs(self.meta) do
        if m.kind == "file" then
            return i
        end
    end
    return 1
end

-- move the cursor to the first file row
function Panel:focus_first_changed()
    local row = self:_edge_file_row("first")
    if row then
        pcall(vim.api.nvim_win_set_cursor, self.winid, { row, 0 })
    end
end

-- move the cursor to `path`'s file row if it's currently rendered, returning whether
-- it was found; lets :Differ open on the current file rather than the first
---@param path string -- repo-relative
---@return boolean
function Panel:focus_file(path)
    local pick
    for i, m in ipairs(self.meta) do
        if m.kind == "file" and m.entry.path == path then
            pick = i
            break
        end
    end
    if not pick then
        return false
    end
    if self:is_open() then
        pcall(vim.api.nvim_win_set_cursor, self.winid, { pick, 0 })
    end
    return true
end

-- a stable per-section fold namespace: the title (unique, and survives the index
-- shuffle when an empty section drops on refresh) or the index when untitled
---@param i integer
---@return string
function Panel:_section_key(i)
    local sec = self.sections[i]
    return (sec and sec.title) or ("#" .. i)
end

-- build a section's tree the way render does: in tree mode, strip the shared dir
-- prefix when it's 2+ levels deep (that's where indentation hurts, and a single
-- shared dir is worth keeping as a foldable row), shown once as a header subtitle.
-- returns the root and that stripped prefix ("" when none). fold-all ops reuse this
-- so their collapse keys match the dir.path values tree.rows reads
---@param sec differ.panel.Section
---@return differ.panel.Node root, string strip
function Panel:_section_root(sec)
    local strip = ""
    if self.listing == "tree" then
        local common = tree.common_dir(sec.entries)
        local _, levels = common:gsub("/", "")
        if levels >= 2 then
            strip = common
        end
    end
    return tree.build(sec.entries, strip), strip
end

-- re-flatten the sections (honouring listing + fold state) and repaint the
-- buffer. cursor line is preserved across re-renders (clamped)
function Panel:render()
    local blocks = {}
    -- absolute file numbering across the whole change set, in display order and
    -- independent of which dirs are folded, so the section counts + winbar meter
    -- stay accurate when collapsed (entry -> 1-based index)
    local abs_of, numbers, total = {}, {}, 0
    -- diff --stat totals, summed over every file (fold-independent, like the count)
    local add_total, del_total = 0, 0
    for bi, sec in ipairs(self.sections) do
        local root, strip = self:_section_root(sec)
        for _, row in ipairs(tree.rows(root, "tree", {})) do -- fully expanded
            if row.kind == "file" then
                total = total + 1
                abs_of[row.entry] = total
                numbers[entry_key(row.entry)] = total
                add_total = add_total + (row.entry.additions or 0)
                del_total = del_total + (row.entry.deletions or 0)
            end
        end
        blocks[#blocks + 1] = {
            title = sec.title,
            prefix = strip ~= "" and strip or nil,
            count = #sec.entries,
            -- fold state is namespaced per section: the same dir path can list under
            -- two sections at once (e.g. an untracked src/ and an unstaged src/), so a
            -- shared key would collapse both rows from one toggle
            rows = tree.rows(root, self.listing, self.collapsed[self:_section_key(bi)]),
        }
    end
    self.file_total, self.file_numbers = total, numbers
    -- diff --stat totals, painted on the help line (the file count already sits in the
    -- winbar meter, so the totals show the +A -B the count doesn't repeat)
    self.add_total, self.del_total = add_total, del_total
    local header ---@type differ.panel.Header|nil
    if self.header_label then
        header = { path = self.header_label, operation = self.chrome.operation, help = "g?" }
        if header.operation then
            header.continue = require("differ.merge.continue").hint(self.keymaps)
        end
    end
    -- live window width, falling back to the configured width when the window
    -- isn't open yet (headless construction / tests)
    local live = self:is_open() and vim.api.nvim_win_get_width(self.winid) or self.width
    -- a top/bottom panel spans the full editor width, so the window's right edge
    -- is far from the file list. rather than cap the content column at the fixed
    -- configured width (which truncates names that would otherwise fit), fit it to
    -- the content: render untruncated, measure the longest name plus its pinned
    -- counts, and anchor the column just past it. floor at the configured width so
    -- a short list keeps a stable column; cap at the live width so an overflowing
    -- list still truncates at the editor edge
    local horizontal = self.position == "top" or self.position == "bottom"
    local out, width
    if horizontal then
        out = render.lines(blocks, header, self.icon_for, self.chrome.footer, nil)
        local needed = 0
        for i, m in ipairs(out.meta) do
            if m.kind == "file" then
                local e = m.entry
                local reserve = (e.additions and (e.additions > 0 or e.deletions > 0))
                        and #("+" .. e.additions) + #("-" .. e.deletions) + 2
                    or 0
                needed = math.max(needed, #out.lines[i] + reserve)
            end
        end
        width = math.min(live, math.max(needed, self.width))
        -- the untruncated render stands unless the content overflows the window, in
        -- which case re-render truncated to the live edge
        if width < needed then
            out = render.lines(blocks, header, self.icon_for, self.chrome.footer, width)
        end
    else
        width = live
        out = render.lines(blocks, header, self.icon_for, self.chrome.footer, width)
    end
    self.content_width = width
    self.lines, self.meta = out.lines, out.meta
    for _, m in ipairs(self.meta) do
        if m.kind == "file" then
            m.file_index = abs_of[m.entry]
        end
    end
    -- rows shuffle on every rebuild (a fold toggle, a listing swap, an entry leaving
    -- the change set), so re-derive the selection from the opened file's identity
    -- rather than let a stale row number name a different file to ]f / [f. a file that
    -- left the change set outright clears it: keeping the number would leave it naming
    -- whatever slid into that row, or pointing past the end of a shorter list
    if self.selected_key then
        local was = self.selected_row
        self.selected_row = self:_row_of_key(self.selected_key)
        if not self.selected_row then
            self.left_at = was or self.left_at
        end
    end

    vim.bo[self.bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(self.bufnr, 0, -1, false, out.lines)
    vim.bo[self.bufnr].modifiable = false
    self:_highlight()
    self:_paint_open()
end

-- paint section/dir/status highlights from the line metadata
function Panel:_highlight()
    vim.api.nvim_buf_clear_namespace(self.bufnr, ns, 0, -1)
    for i, m in ipairs(self.meta) do
        local row = i - 1
        local eol = #self.lines[i]
        local line_hl = LINE_HL[m.kind]
        if line_hl then
            vim.api.nvim_buf_set_extmark(
                self.bufnr,
                ns,
                row,
                0,
                { end_col = m.verb_end or eol, hl_group = line_hl }
            )
        end
        if m.kind == "help" then
            -- the diff --stat totals ride the (otherwise sparse) help line, pinned to
            -- the same content column as the per-file counts so they stack directly
            -- above them as a column total. virt_text, not line text, so it can't be
            -- clipped the way a winbar segment is on a narrow panel
            if (self.add_total or 0) > 0 or (self.del_total or 0) > 0 then
                local label = "--stat"
                local add = ("+%d"):format(self.add_total)
                local del = ("-%d"):format(self.del_total)
                local reserve = #label + 1 + #add + #del + 2
                vim.api.nvim_buf_set_extmark(self.bufnr, ns, row, 0, {
                    virt_text = {
                        { label, "differPanelContext" },
                        { " ", "Normal" },
                        { add, "differPanelCountAdd" },
                        { " ", "Normal" },
                        { del, "differPanelCountDelete" },
                        { " ", "Normal" },
                    },
                    virt_text_win_col = math.max((self.content_width or 0) - reserve, 0),
                })
            end
        elseif m.kind == "header" or m.kind == "foothead" then
            local title_end = m.prefix_col or eol
            vim.api.nvim_buf_set_extmark(
                self.bufnr,
                ns,
                row,
                0,
                { end_col = title_end, hl_group = "differPanelHeader" }
            )
            if m.prefix_col then
                vim.api.nvim_buf_set_extmark(
                    self.bufnr,
                    ns,
                    row,
                    m.prefix_col,
                    { end_col = m.prefix_end, hl_group = "differPanelContext" }
                )
            end
        elseif m.kind == "dir" then
            vim.api.nvim_buf_set_extmark(
                self.bufnr,
                ns,
                row,
                m.name_col,
                { end_col = eol, hl_group = "differPanelDir" }
            )
        elseif m.kind == "file" then
            local hl = highlights.STATUS[m.status]
            if hl then
                vim.api.nvim_buf_set_extmark(
                    self.bufnr,
                    ns,
                    row,
                    m.status_col,
                    { end_col = m.status_col + #m.status, hl_group = hl }
                )
            end
            if m.icon_col and m.icon_hl then
                vim.api.nvim_buf_set_extmark(
                    self.bufnr,
                    ns,
                    row,
                    m.icon_col,
                    { end_col = m.icon_end, hl_group = m.icon_hl }
                )
            end
            if m.context_col then
                vim.api.nvim_buf_set_extmark(
                    self.bufnr,
                    ns,
                    row,
                    m.context_col,
                    { end_col = m.context_end, hl_group = "differPanelContext" }
                )
            end
            -- dim a viewed PR file's checkbox so reviewed files recede
            if m.viewed_col and m.entry and m.entry.viewed then
                vim.api.nvim_buf_set_extmark(
                    self.bufnr,
                    ns,
                    row,
                    m.viewed_col,
                    { end_col = m.viewed_end, hl_group = "differPanelContext" }
                )
            end
            local e = m.entry
            if e and (e.additions > 0 or e.deletions > 0) then
                -- pin the diffstat to the content column as virtual text, so it sits
                -- next to the tree regardless of panel orientation (the line text
                -- holds no counts; render.lines reserves the room and truncates the
                -- name to the same width). win_col, not right_align: a top/bottom
                -- panel's right edge is the full editor width, far from the list
                local add = ("+%d"):format(e.additions)
                local del = ("-%d"):format(e.deletions)
                local reserve = #add + #del + 2
                vim.api.nvim_buf_set_extmark(self.bufnr, ns, row, 0, {
                    virt_text = {
                        { add, "differPanelCountAdd" },
                        { " ", "Normal" },
                        { del, "differPanelCountDelete" },
                        { " ", "Normal" },
                    },
                    virt_text_win_col = math.max((self.content_width or 0) - reserve, 0),
                })
            end
        end
    end
end

-- mark the open file's row, which the cursor needn't be on
function Panel:_paint_open()
    if self.progress and self:is_open() then
        set_wo(self.winid, "winbar", WINBAR_EXPR) -- redraws the meter; an extmark alone doesn't
    end
    vim.api.nvim_buf_clear_namespace(self.bufnr, open_ns, 0, -1)
    local m = self.selected_row and self.meta[self.selected_row]
    if not (m and m.kind == "file") then
        return
    end
    vim.api.nvim_buf_set_extmark(self.bufnr, open_ns, self.selected_row - 1, m.name_col, {
        end_col = m.context_col or #self.lines[self.selected_row],
        hl_group = "differPanelOpen",
    })
end

-- `reads` is what the reload behind this one read from git, nil outside a reload
---@param reads? any
function Panel:_read_chrome(reads)
    for key, source in pairs(self.chrome_sources) do
        if type(source) == "function" then
            source = source(reads)
        end
        self.chrome[key] = source
    end
end

-- replace the file-list model and repaint (used on refresh / source change)
---@param sections differ.panel.Section[]
---@param reads? any -- passed through to the chrome sources
function Panel:set_sections(sections, reads)
    self.sections = sections
    self:_read_chrome(reads)
    self:render()
end

-- the line of the dir row for `path` in `section`, or nil when it isn't rendered
---@param section integer
---@param path string
---@return integer|nil
function Panel:_dir_line(section, path)
    for i, m in ipairs(self.meta) do
        if m.kind == "dir" and m.section == section and m.path == path then
            return i
        end
    end
    return nil
end

-- toggle the fold state of a section's directory and repaint, anchoring the cursor
-- to the toggled dir row (its line number shifts when folds above it change height)
---@param section integer
---@param path string
function Panel:toggle_fold(section, path)
    local key = self:_section_key(section)
    local sub = self.collapsed[key]
    if not sub then
        sub = {}
        self.collapsed[key] = sub
    end
    sub[path] = not sub[path]
    local lnum = self.winid and vim.api.nvim_win_get_cursor(self.winid)[1] or 1
    self:render()
    if self.winid and vim.api.nvim_win_is_valid(self.winid) then
        local row = self:_dir_line(section, path) or math.min(lnum, math.max(#self.lines, 1))
        vim.api.nvim_win_set_cursor(self.winid, { row, 0 })
    end
end

-- the line of the nearest dir row above `lnum` with a shallower depth: the parent
-- directory of the row at `lnum`, or nil if it's already top-level
---@param lnum integer
---@return integer|nil
function Panel:_parent_dir_line(lnum)
    local m = self.meta[lnum]
    if not m or not m.depth then
        return nil
    end
    for i = lnum - 1, 1, -1 do
        local p = self.meta[i]
        if p and p.kind == "dir" and (p.depth or 0) < m.depth then
            return i
        end
    end
    return nil
end

-- c: close the directory under the cursor. on an open dir, collapse it; on a file
-- or an already-closed dir, collapse its parent and move there (tree-nav idiom)
function Panel:close_node()
    if not self:is_open() then
        return
    end
    local lnum = vim.api.nvim_win_get_cursor(self.winid)[1]
    local m = self.meta[lnum]
    if not m then
        return
    end
    if m.kind == "dir" then
        local folded = (self.collapsed[self:_section_key(m.section)] or {})[m.path]
        if not folded then
            self:toggle_fold(m.section, m.path)
            return
        end
    end
    local parent = self:_parent_dir_line(lnum)
    if parent then
        local pm = self.meta[parent]
        vim.api.nvim_win_set_cursor(self.winid, { parent, 0 })
        self:toggle_fold(pm.section, pm.path)
    end
end

-- set every directory's fold state and repaint, keeping the cursor put. C / O bind
-- collapse-all / expand-all to this
---@param collapsed boolean
function Panel:set_all_folds(collapsed)
    if collapsed then
        for bi, sec in ipairs(self.sections) do
            local sub = {}
            for _, path in ipairs(tree.dir_paths((self:_section_root(sec)))) do
                sub[path] = true
            end
            self.collapsed[self:_section_key(bi)] = sub
        end
    else
        self.collapsed = {}
    end
    local lnum = self.winid and vim.api.nvim_win_get_cursor(self.winid)[1] or 1
    self:render()
    if self.winid and vim.api.nvim_win_is_valid(self.winid) then
        vim.api.nvim_win_set_cursor(self.winid, { math.min(lnum, math.max(#self.lines, 1)), 0 })
    end
end

-- the main content window the panel drives (where diffs and the overview page open),
-- carving a fresh split off the panel if none survives. exposed for the pr overview
---@return integer
function Panel:content_win()
    return self:_ensure_origin()
end

---@return integer
function Panel:_ensure_origin()
    self.origin_win = ensure_origin(self.winid, self.origin_win)
    return self.origin_win
end

-- open `entry`'s diff in the main window. by default focus returns to the panel so
-- file browsing keeps flowing; `keep_focus` leaves it in the diff window (used when
-- stepping files from inside the diff via `]f`/`[f`)
-- `on_select` returning false means the entry was stale (nothing left to diff) and it
-- has already refreshed the list and said so; sources that can't fail return nothing,
-- which counts as landed. the identity is recorded only on success, so a failed open
-- leaves the selection on the file the caller came from rather than on a dead row
---@param entry differ.FileEntry
---@param keep_focus boolean|nil
---@return boolean opened
function Panel:_open(entry, keep_focus)
    vim.api.nvim_set_current_win(self:_ensure_origin())
    local opened = self.on_select(entry) ~= false
    if opened then
        -- on_select can refresh the list, which moves rows
        self.selected_key = entry_key(entry)
        self.selected_row = self:_row_of_key(self.selected_key)
        if self:is_open() and self.selected_row then
            vim.api.nvim_win_set_cursor(self.winid, { self.selected_row, 0 })
        end
        self.left_at = nil
        self.walk_order = self:_file_keys()
        self:_paint_open()
    end
    if not keep_focus and self.winid and vim.api.nvim_win_is_valid(self.winid) then
        vim.api.nvim_set_current_win(self.winid)
    end
    return opened
end

-- <CR>/o: open a file, or toggle a directory's fold. `keep_focus` leaves the cursor
-- in the diff window (used by the open-and-show entry so :Differ lands you in the diff)
---@param keep_focus boolean|nil
---@return boolean opened -- false unless a file row opened
function Panel:select(keep_focus)
    local lnum = vim.api.nvim_win_get_cursor(self.winid)[1]
    local m = self.meta[lnum]
    if not m then
        return false
    end
    if m.kind == "dir" then
        self:toggle_fold(m.section, m.path)
    elseif m.kind == "file" then
        return self:_open(m.entry, keep_focus)
    end
    return false
end

-- every FileEntry under a directory row, scoped to that row's own section (the same
-- dir path can list under Staged and Unstaged at once, so a section-blind path match
-- would stage the wrong side). collapsed dirs work too: this reads the section's
-- entries, not the rendered rows
---@param m differ.panel.LineMeta -- a dir row's meta
---@return differ.FileEntry[]
function Panel:_dir_entries(m)
    local sec = self.sections[m.section]
    if not sec then
        return {}
    end
    local prefix = m.dir_path .. "/"
    local out = {}
    for _, e in ipairs(sec.entries) do
        if e.path:sub(1, #prefix) == prefix then
            out[#out + 1] = e
        end
    end
    return out
end

-- the entries a stage/unstage/discard acts on from the cursor row: the single file
-- under the cursor, every file beneath a directory row, or every file in a section
-- when the cursor is on its header (the only target for a section whose shared deep
-- prefix is stripped to a subtitle, leaving no dir row). empty when the cursor isn't
-- on a file, dir, or header row
---@return differ.FileEntry[]
function Panel:_op_targets()
    local m = self.winid and self.meta[vim.api.nvim_win_get_cursor(self.winid)[1]]
    if not m then
        return {}
    end
    if m.kind == "file" then
        return { m.entry }
    end
    if m.kind == "dir" then
        return self:_dir_entries(m)
    end
    if m.kind == "header" then
        local sec = self.sections[m.section]
        return sec and vim.list_slice(sec.entries) or {}
    end
    return {}
end

-- re-read the model (after a stage op or on focus) and repaint, keeping the cursor
-- line (clamped). no-op without staging actions (rev-pair panels aren't reloadable).
-- gated on liveness, not visibility: a hidden sidebar is still a live session driving a
-- visible diff, so its model tracks git either way. every reload reports itself through
-- `on_refresh` (whatever drove it, including the panel's own staging keys), and one that
-- empties the change set hands over to `on_empty`, which may end the session, so nothing
-- touches self after it. returns the reload's reads
---@return any
function Panel:refresh()
    if not self.actions or not self:is_alive() then
        return nil
    end
    return self:relist(self.actions.reload())
end

-- refresh's repaint half, for a listing read elsewhere (a background refresh)
---@param sections differ.panel.Section[]
---@param reads any
---@return any
function Panel:relist(sections, reads)
    if not self:is_alive() then
        return nil
    end
    local anchor = self:_cursor_anchor()
    self:set_sections(sections, reads)
    if self.on_refresh then
        self.on_refresh(reads)
    end
    if self.file_total == 0 and self.on_empty then
        self.on_empty()
        return reads
    end
    self:_restore_anchor(anchor)
    return reads
end

-- the full "git may have moved outside differ" refresh: re-source the list *and* the
-- diff the panel drives, falling back to the list alone for a session without the hook.
-- what R and the external-change autocmds both want; refresh() is the list-only half,
-- which on its own would re-baseline the session's change signature and so stop the
-- watcher from ever catching the diff up
function Panel:reload()
    if self.on_external_change then
        self.on_external_change()
    else
        self:refresh()
    end
end

-- s/u/S/U: stage or unstage the cursor's target (a file, or every file under a
-- directory row) or all, then refresh
---@param op "stage"|"unstage"|"stage_all"|"unstage_all"
function Panel:stage_op(op)
    if not self.actions then
        return
    end
    local verb = "unstage" ---@type "stage"|"unstage"
    if op == "stage" or op == "stage_all" then
        verb = "stage"
    end
    local paths ---@type table<string, boolean>|nil -- nil: the op moved every file
    if op == "stage_all" or op == "unstage_all" then
        if not self:_drop_confirmed(verb, self:_all_entries()) then
            return
        end
        if self.actions[op]() == false then
            return
        end
    else
        local entries = self:_op_targets()
        if #entries == 0 then
            return
        end
        if not self:_drop_confirmed(verb, entries) then
            return
        end
        paths = {}
        for _, e in ipairs(entries) do
            if self.actions[op](e) ~= false then
                paths[e.path] = true
            end
        end
        if next(paths) == nil then
            return
        end
    end
    self:_after_stage_op(paths)
end

---@return differ.FileEntry[]
function Panel:_all_entries()
    local entries = {}
    for _, sec in ipairs(self.sections) do
        vim.list_extend(entries, sec.entries)
    end
    return entries
end

-- s/S or u/U on `entries`: asks first when any of them holds staged content nothing
-- else has
---@param verb "stage"|"unstage"
---@param entries differ.FileEntry[]
---@return boolean
function Panel:_drop_confirmed(verb, entries)
    local drops = self.actions[verb .. "_drops"]
    local prompts = self.actions.drop_prompts
    if not drops or not prompts then
        return true
    end
    local dropping = drops(entries)
    local lost = {} ---@type string[]
    for _, e in ipairs(entries) do
        if dropping[e] then
            lost[#lost + 1] = e.path
        end
    end
    if #lost == 0 then
        return true
    end
    local prompt
    if #entries == 1 then
        prompt = prompts[verb].one:format(lost[1])
    else
        local names = table.concat(vim.list_slice(lost, 1, 3), ", ")
        if #lost > 3 then
            names = ("%s, +%d more"):format(names, #lost - 3)
        end
        prompt = prompts[verb].many:format(names)
    end
    return vim.fn.confirm(prompt, "&Yes\n&No", 2) == 1
end

-- reload the list after one of the panel's own staging ops, then let the session
-- re-source the diff it drives. `paths` is what the op moved, nil meaning every file
---@param paths table<string, boolean>|nil
function Panel:_after_stage_op(paths)
    local reads = self:refresh()
    if self.on_staged and self:is_alive() then
        self.on_staged(paths, reads)
    end
end

-- what X names in its confirm: undoing a rename puts the old path back on disk too
---@param e differ.FileEntry
---@return string
local function discard_label(e)
    if e.status == "R" and e.previous_path then
        return ("%s (restoring %s)"):format(e.path, e.previous_path)
    end
    return e.path
end

-- X's confirm, naming the first few of `entries`
---@param actions differ.panel.Actions
---@param entries differ.FileEntry[]
---@return string
local function discard_prompt(actions, entries)
    if #entries == 1 then
        local prompt
        if actions.discard_prompt then
            prompt = actions.discard_prompt(entries[1])
        end
        return prompt or ("Discard changes to %s?"):format(discard_label(entries[1]))
    end
    local list = table.concat(vim.tbl_map(discard_label, vim.list_slice(entries, 1, 3)), ", ")
    if #entries > 3 then
        list = ("%s, +%d more"):format(list, #entries - 3)
    end
    return ("Discard changes to %s?"):format(list)
end

---@param skipped string[]
local function notify_skipped(skipped)
    local lines = vim.tbl_map(function(why)
        return "differ: discard skipped: " .. why
    end, skipped)
    vim.notify(table.concat(lines, "\n"), vim.log.levels.WARN)
end

-- X: discard the cursor's target after a confirm (destructive), then refresh. on a
-- directory row, discards every file beneath it except the ones X refuses
function Panel:discard()
    if not self.actions then
        return
    end
    local targets = self:_op_targets()
    if #targets == 0 then
        return
    end
    local refused = {} ---@type table<differ.FileEntry, string>
    if self.actions.discard_refusals then
        refused = self.actions.discard_refusals(targets)
    end
    local entries, skipped = {}, {} ---@type differ.FileEntry[], string[]
    for _, e in ipairs(targets) do
        local why = refused[e]
        if why then
            skipped[#skipped + 1] = why
        else
            entries[#entries + 1] = e
        end
    end
    if #entries == 0 then
        if #skipped > 0 then
            notify_skipped(skipped)
        end
        return
    end
    if vim.fn.confirm(discard_prompt(self.actions, entries), "&Yes\n&No", 2) ~= 1 then
        return
    end
    local paths = {}
    for _, e in ipairs(entries) do
        self.actions.discard(e)
        paths[e.path] = true
    end
    if #skipped > 0 then
        notify_skipped(skipped)
    end
    self:_after_stage_op(paths)
end

-- the next/prev file row from `lnum`. wraps past the ends by default so ]f / [f
-- stepping is cyclic (you often open mid-list); `wrap == false` bounds it instead,
-- returning nil at the first/last file so the staging review flow stops at the ends.
-- nil too when there are no file rows at all. the second return reports whether
-- reaching it actually crossed an end, so goto_file can notify on a wrap
---@param lnum integer
---@param direction "next"|"prev"
---@param wrap? boolean  -- default true; false stops at the list ends
---@return integer|nil row, boolean wrapped
function Panel:_file_row(lnum, direction, wrap)
    local n = #self.meta
    if n == 0 then
        return nil, false
    end
    local step = direction == "prev" and -1 or 1
    local i = lnum + step
    while i >= 1 and i <= n do
        if self.meta[i] and self.meta[i].kind == "file" then
            return i, false
        end
        i = i + step
    end
    if wrap == false then
        return nil, false
    end
    for k = 1, n do
        local j = ((lnum - 1 + step * k) % n) + 1
        local m = self.meta[j]
        if m and m.kind == "file" then
            return j, true
        end
    end
    return nil, false
end

-- open the file row at or after the open file's place, else the nearest one before it.
-- for when the open file leaves the list (a whole-file revert): the diff window would
-- otherwise be left showing something that no longer exists. false when the list holds
-- no files at all
---@param keep_focus boolean|nil
---@return boolean opened
function Panel:open_nearest(keep_focus)
    if not self:is_alive() then
        return false
    end
    local lnum = self:_open_row() or self:_cursor_row() or self:_first_file_line()
    -- _file_row starts one past its argument, so step back one to include the row
    -- itself: after a refresh that's the entry which slid up into the departed one
    local row = self:_file_row(lnum - 1, "next", false) or self:_file_row(lnum, "prev", false)
    if not row then
        return false
    end
    self:_open(self.meta[row].entry, keep_focus)
    return true
end

-- the open file's entry and section index, whether or not a fold hides its row
---@return differ.FileEntry|nil entry, integer|nil section
function Panel:open_entry()
    for si, sec in ipairs(self.sections) do
        for _, e in ipairs(sec.entries) do
            if entry_key(e) == self.selected_key then
                return e, si
            end
        end
    end
    return nil, nil
end

---@return integer|nil
function Panel:_cursor_row()
    return self:is_open() and vim.api.nvim_win_get_cursor(self.winid)[1] or nil
end

-- where the open file sat before it left the list, nil while it's listed
---@return integer|nil
function Panel:_vacated_row()
    if not self.left_at or self:open_entry() then
        return nil
    end
    return math.min(self.left_at, #self.meta + 1)
end

-- the collapsed dir row hiding the open file
---@return integer|nil
function Panel:_folded_row()
    local entry, section = self:open_entry()
    if not entry then
        return nil
    end
    for i, m in ipairs(self.meta) do
        if m.kind == "dir" and m.collapsed and m.section == section then
            if vim.startswith(entry.path, m.dir_path .. "/") then
                return i
            end
        end
    end
    return nil
end

-- the row standing for the open file, nil when nothing has been opened
---@return integer|nil
function Panel:_open_row()
    return self.selected_row or self:_folded_row() or self:_vacated_row()
end

-- the panel's ]f / [f: open the next/prev file row from the cursor
---@param direction "next"|"prev"
---@param keep_focus boolean|nil
---@param wrap? boolean  -- default true; false stops at the list ends
---@return boolean moved
function Panel:goto_file(direction, keep_focus, wrap)
    local from = self:_cursor_row() or self:_open_row() or self:_first_file_line()
    return self:_step_from(from, direction, keep_focus, wrap)
end

-- the diff's file steps: open the next/prev file row from the open file, wherever the
-- panel cursor is
---@param direction "next"|"prev"
---@param keep_focus boolean|nil
---@param wrap? boolean  -- default true; false stops at the list ends
---@return boolean moved
function Panel:step_open_file(direction, keep_focus, wrap)
    local from = self:_open_row() or self:_cursor_row() or self:_first_file_line()
    return self:_step_from(from, direction, keep_focus, wrap)
end

-- every file a step from `from` can reach, nearest first
---@param from integer
---@param direction "next"|"prev"
---@param wrap? boolean
---@return { key: string, wrapped: boolean }[]
function Panel:_steps_from(from, direction, wrap)
    local out = {}
    local row, wrapped = self:_file_row(from, direction, wrap)
    local first, came_round = row, false
    while row do
        came_round = came_round or wrapped
        out[#out + 1] = { key = entry_key(self.meta[row].entry), wrapped = came_round }
        row, wrapped = self:_file_row(row, direction, wrap)
        if row == first then
            break
        end
    end
    return out
end

-- open the next/prev file row from `from`, passing any that fail to open. wraps at the ends by default (notifying,
-- since it's otherwise not obvious you cycled back rather than simply moved).
-- `keep_focus` is threaded to `_open` so in-view stepping stays in the diff window.
-- returns false when no file opened, at a no-wrap list end
---@param from integer
---@param direction "next"|"prev"
---@param keep_focus boolean|nil
---@param wrap? boolean
---@return boolean moved
function Panel:_step_from(from, direction, keep_focus, wrap)
    -- the row that slid into the departed file's place is the next one
    if direction == "next" and from == self:_vacated_row() then
        from = from - 1
    end
    local left, open_row = self:open_entry(), self.selected_row
    for _, step in ipairs(self:_steps_from(from, direction, wrap)) do
        -- a failed open can refresh the list, so the row is looked up by path
        local row = self:_row_of_key(step.key)
        local entry = row and self.meta[row].entry
        if entry and self:_open(entry, keep_focus) then
            if self.on_step then
                -- a step from another row can land on the open file, which leaves nothing
                local stayed = entry == left and from ~= open_row
                self.on_step(direction, not stayed and left or nil, entry)
            end
            if step.wrapped then
                vim.notify(
                    direction == "next" and "differ: wrapped to the first file"
                        or "differ: wrapped to the last file",
                    vim.log.levels.INFO
                )
            end
            return true
        end
    end
    -- a refresh that emptied the list ended the session and reported it
    return not self:is_alive()
end

-- the first/last file row. a pure rename lands like any other: it diffs to nothing but
-- still stages, unstages and discards as a file
---@param edge "first"|"last"
---@return integer|nil
function Panel:_edge_file_row(edge)
    local from = edge == "first" and 0 or #self.meta + 1
    -- bound, not tail-returned: _file_row also reports whether it wrapped
    local row = self:_file_row(from, edge == "first" and "next" or "prev", false)
    return row
end

-- whether a row has something left to stage: anything but a Staged row, and every row
-- of a source without staging, whose entries carry no review state
---@param e differ.FileEntry
---@return boolean
local function has_unstaged(e)
    return e.review ~= "staged"
end

-- move the cursor to the first unstaged file row, skipping the Staged section so
-- :Differ lands on the first thing left to review, falling back to the first
-- first file when everything is staged. mirrors the per-file _first_review_line, which
-- already prefers an unstaged hunk. for sources without staging (rev-pair, pr) entries
-- carry no staged flag, so this degenerates to the first file
function Panel:focus_first_unstaged()
    local i = self:_file_row(0, "next", false)
    while i do
        local e = self.meta[i].entry
        if e and has_unstaged(e) then
            pcall(vim.api.nvim_win_set_cursor, self.winid, { i, 0 })
            return
        end
        i = self:_file_row(i, "next", false)
    end
    self:focus_first_changed()
end

-- whether a row has hunks left to stage (`staged` false) or unstage (true). a Partial
-- row holds both; a conflict holds neither, since the merge tool resolves it
---@param e differ.FileEntry
---@param staged boolean
---@return boolean
local function has_review_work(e, staged)
    if e.review == "conflict" then
        return false
    end
    if staged then
        return e.review == "staged" or e.review == "partial"
    end
    return has_unstaged(e)
end

-- every file row's key, in list order
---@return string[]
function Panel:_file_keys()
    local out = {}
    for _, m in ipairs(self.meta) do
        if m.kind == "file" then
            out[#out + 1] = entry_key(m.entry)
        end
    end
    return out
end

-- the keys the walk tries from the open file, in `direction`: the rest of the list as
-- it stood when the file opened, then round from the other end, then any file listed
-- since. staging moves a finished file up into Staged, and stepping from where it
-- landed would restart the walk at the top. the second value is where the wrap starts
---@param direction "next"|"prev"
---@return string[] keys, integer wrap_at
function Panel:_walk_keys(direction)
    local order = self.walk_order or self:_file_keys()
    local at = 0
    for i, key in ipairs(order) do
        if key == self.selected_key then
            at = i
        end
    end
    local out, seen = {}, {}
    local function add(key)
        if not seen[key] then
            seen[key] = true
            out[#out + 1] = key
        end
    end
    local n, step = #order, direction == "prev" and -1 or 1
    for k = 1, n do
        add(order[((at - 1 + step * k) % n) + 1])
    end
    -- where the walk comes round the end of the remembered order. the open row isn't in
    -- it when `at` is 0, and then there is no place in it to have come round from, so
    -- the wrap sits past every key and nothing the walk reaches claims one
    local wrap_at
    if at > 0 then
        wrap_at = (direction == "prev" and at - 1 or n - at) + 1
    end
    for _, key in ipairs(self:_file_keys()) do
        add(key)
    end
    return out, wrap_at or #out + 1
end

-- whether the walk still has something for its key on `e`: its status says so, and
-- the walk hasn't already stepped off it with nothing left
---@param e differ.FileEntry
---@param staged boolean
---@return boolean
function Panel:_walk_wants(e, staged)
    if not has_review_work(e, staged) then
        return false
    end
    return not (self.review and self.review.accepted(e, staged))
end

-- the open file has nothing left for the walk's key: remember it as passed
---@param staged boolean
function Panel:accept_review(staged)
    local row = self:_row_of_key(self.selected_key)
    local e = row and self.meta[row].entry
    if e and self.review and has_review_work(e, staged) then
        self.review.accept(e, staged)
    end
end

-- the listed rows the s walk has passed with work it couldn't take and a local view
-- with something to show for it, in list order. a row whose local view would open empty
-- is left out: the list is read as where to go next, and a row left with only a move
-- has nothing for dw to answer with
---@return differ.FileEntry[]
function Panel:review_leftover()
    local out = {}
    if not self.review then
        return out
    end
    local shows = self.review.local_paths()
    for _, m in ipairs(self.meta) do
        if
            m.kind == "file"
            and has_review_work(m.entry, false)
            and not self:_walk_wants(m.entry, false)
            and self.review.has_local(m.entry)
            and shows[m.entry.path]
        then
            out[#out + 1] = m.entry
        end
    end
    return out
end

-- whether the open row's local view has something left to show: the s walk stops there
-- rather than stepping past it, unless ]f has already left the row
---@return boolean
function Panel:has_local_work()
    local row = self:_row_of_key(self.selected_key)
    local e = row and self.meta[row].entry
    if not (e and self.review and self.review.has_local(e)) then
        return false
    end
    if self.review.accepted(e, false) then
        return false
    end
    return self.review.local_paths()[e.path] == true
end

-- the review flow's file step: the next file in `direction` with something left to do,
-- in the order _walk_keys gives. the open file is skipped, since re-opening it would
-- re-source its frozen diff and drop the staging marks
---@param direction "next"|"prev"
---@param staged boolean  -- the pair hunted: false for a file with hunks left to stage
---@param keep_focus boolean|nil
---@param refused boolean|nil  -- a hunk just refused: no wrap notice
---@return boolean moved
function Panel:step_review(direction, staged, keep_focus, refused)
    local keys, wrap_at = self:_walk_keys(direction)
    for i, key in ipairs(keys) do
        local row = self:_row_of_key(key)
        local e = row and self.meta[row].entry
        if e and key ~= self.selected_key and self:_walk_wants(e, staged) then
            if self:_open(e, keep_focus) then
                -- the review flow's own wrap notice: `goto_file`'s would claim the first
                -- file, and this landed on the first one with anything left to do
                if i >= wrap_at and not refused then
                    vim.notify(
                        direction == "next" and "differ: wrapped to the first file left to stage"
                            or "differ: wrapped to the last file left to unstage",
                        vim.log.levels.INFO
                    )
                end
                return true
            end
            -- the entry was stale, and opening it refreshed the list: the keys still
            -- name files, so the walk goes on through them, skipping any that left
        end
    end
    return false
end

-- gg / G: move the cursor to the first/last file row without opening it. plain list
-- navigation; <CR>/o opens the row under the cursor
---@param edge "first"|"last"
function Panel:cursor_to_edge(edge)
    if not self:is_open() then
        return
    end
    local row = self:_edge_file_row(edge)
    if not row then
        return
    end
    vim.api.nvim_win_set_cursor(self.winid, { row, 0 })
end

-- the meta rows of the section headers, in order. titled blocks (Staged/Unstaged/
-- Untracked) render a header; an untitled single-section panel (rev-pair/history)
-- has none, so section nav is inert there
---@return integer[]
function Panel:_header_rows()
    local rows = {}
    for i, m in ipairs(self.meta) do
        if m.kind == "header" then
            rows[#rows + 1] = i
        end
    end
    return rows
end

-- the first file row inside the section beginning at `header_row`, or nil when the
-- section has no visible file rows (all folded away)
---@param header_row integer
---@return integer|nil
function Panel:_section_first_file(header_row)
    for i = header_row + 1, #self.meta do
        local m = self.meta[i]
        if m.kind == "header" then
            return nil -- the section holds no file rows
        end
        if m.kind == "file" then
            return i
        end
    end
    return nil
end

-- ]] / [[: jump to the next/prev section and open its first file. with a
-- section fully folded away its header still gets the cursor, so the motion never
-- stalls. inert in single-section panels. `keep_focus` is threaded to `_open`
---@param direction "next"|"prev"
---@param keep_focus boolean|nil
function Panel:goto_section(direction, keep_focus)
    local headers = self:_header_rows()
    if #headers < 2 then
        return
    end
    local from = self:is_open() and vim.api.nvim_win_get_cursor(self.winid)[1]
        or self.selected_row
        or 1
    -- the index of the section the cursor sits in: the last header at or above it
    local ci = 0
    for k, h in ipairs(headers) do
        if h <= from then
            ci = k
        else
            break
        end
    end
    -- explicit branch, not `cond and a or b`: at the last section headers[ci+1] is nil,
    -- which the and/or form would silently fold into the prev-section branch
    local target
    if direction == "next" then
        target = headers[ci + 1]
    else
        target = headers[ci - 1]
    end
    if not target then
        return
    end
    local file = self:_section_first_file(target)
    if file then
        self:_open(self.meta[file].entry, keep_focus)
    elseif self:is_open() then
        vim.api.nvim_win_set_cursor(self.winid, { target, 0 })
    end
end

-- the entry under the cursor, or the open file's while the sidebar is hidden. nil if
-- that isn't a file row
---@return differ.FileEntry|nil
function Panel:cursor_entry()
    local row = self:_cursor_row() or self.selected_row
    local m = row and self.meta[row]
    return m and m.kind == "file" and m.entry or nil
end

-- jump the selection straight to `path`'s row and open it (arbitrary jump, vs
-- goto_file's single step). drives `]u`/`[u` unviewed nav. returns whether it landed
---@param path string -- repo-relative
---@param keep_focus boolean|nil
---@return boolean
function Panel:goto_path(path, keep_focus)
    for i, m in ipairs(self.meta) do
        if m.kind == "file" and m.entry.path == path then
            self:_open(m.entry, keep_focus)
            return true
        end
    end
    return false
end

-- point the selection at `entry`'s row without re-opening it, for when the session has
-- already re-sourced the view itself (following a file to its surviving pair) and the
-- panel just has to agree on what's selected
---@param entry differ.FileEntry
function Panel:mark_selected(entry)
    local key = entry_key(entry)
    local row = self:_row_of_key(key)
    if not row then
        return
    end
    self.selected_row, self.selected_key = row, key
    self:_paint_open()
    if self:is_open() then
        pcall(vim.api.nvim_win_set_cursor, self.winid, { row, 0 })
    end
end

-- repaint after a session mutates an entry in place (e.g. a viewed flip), holding the
-- cursor line. lighter than refresh (no model reload) and works without staging actions
function Panel:repaint()
    if not self:is_open() then
        return
    end
    local anchor = self:_cursor_anchor()
    self:render()
    self:_restore_anchor(anchor)
end

-- scroll the *diff view* a quarter page (the origin window, where the file renders),
-- not the panel list, mirroring diffview's file-panel scroll (default f / b)
---@param direction "down"|"up"
function Panel:scroll(direction)
    local win = self.origin_win
    if not (win and vim.api.nvim_win_is_valid(win)) then
        return
    end
    local n = math.max(1, math.floor(vim.api.nvim_win_get_height(win) / 4))
    vim.api.nvim_win_call(win, function()
        vim.cmd("normal! " .. n .. (direction == "down" and CTRL_D or CTRL_U))
    end)
end

-- g?: a floating keymap cheatsheet, dismissed with <Esc> / g?
function Panel:show_help()
    local km = self.keymaps
    local help = require("differ.ui.help")
    local fmt, row = help.fmt, help.row
    local rows = {
        { fmt(km.select), "open file / toggle fold" },
        { fmt(km.close_node), "close node / parent" },
        row(km.close_all, km.open_all, "%s all nodes", "close", "open"),
        row(km.next_file, km.prev_file, "%s file", "next", "previous"),
        row(km.first_file, km.last_file, "%s file", "first", "last"),
        row(km.next_section, km.prev_section, "%s section", "next", "previous"),
        row(km.next_hunk, km.prev_hunk, "%s hunk", "next", "previous"),
        row(km.scroll_down, km.scroll_up, "scroll diff %s", "down", "up"),
        { fmt(km.toggle_listing), "toggle listing (tree / name)" },
        { fmt(km.toggle_panel), "toggle the file panel" },
        { fmt(km.goto_file), "go to the real file" },
    }
    if self.actions then
        vim.list_extend(rows, {
            row(km.stage, km.unstage, "%s file", "stage", "unstage"),
            row(km.stage_all, km.unstage_all, "%s all", "stage", "unstage"),
            { fmt(km.discard), "discard file (confirm)" },
            { fmt(km.edit_file), "edit the real file (in review)" },
            { fmt(km.refresh), "refresh" },
        })
    end
    -- the session's own maps (the pr viewed nav and review verbs), which bind here
    -- through the extra_keymaps seam and would otherwise never show up
    for _, m in ipairs(self.extra_keymaps or {}) do
        rows[#rows + 1] = { fmt(m.spec), m.desc }
    end
    rows[#rows + 1] = { fmt(km.close), "close the session" }
    rows[#rows + 1] = { fmt(km.help), "this help" }
    help.show(help.lines(rows), { title = " Differ: panel " })
end

-- window appearance + buffer-local keymaps
function Panel:_setup_window()
    local win = assert(self.winid)
    -- window-local only, or a buffer opened in a split off the panel gets its chrome
    no_columns(win)
    set_wo(win, "wrap", false)
    set_wo(win, "cursorline", true)
    set_wo(win, "cursorlineopt", "line")
    if self.progress then
        set_wo(win, "winbar", WINBAR_EXPR)
    end
    if self.position == "left" or self.position == "right" then
        set_wo(win, "winfixwidth", true)
    else
        set_wo(win, "winfixheight", true)
    end

    -- re-render on resize so the name truncation re-fits the new width (clear=true
    -- so re-opening / repositioning doesn't stack duplicate autocmds)
    self.win_augroup =
        vim.api.nvim_create_augroup("differ.panel.win." .. self.bufnr, { clear = true })
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
        group = self.win_augroup,
        desc = "differ: re-fit the panel name truncation on resize",
        callback = function()
            if not self:is_open() then
                return
            end
            local lnum = vim.api.nvim_win_get_cursor(self.winid)[1]
            self:render()
            self:_restore_cursor(lnum)
        end,
    })

    -- a picker / :edit that swaps another buffer into the panel window ends the session
    -- (the panel is the session anchor's sidebar, not a place to open files)
    require("differ.git").guard(self.winid, self.bufnr, { group = self.win_augroup })

    local km = self.keymaps
    local function map(spec, fn, desc)
        bind(self.bufnr, spec, fn, "differ panel: " .. desc)
    end
    -- de / df: file-targeted diff verbs (go-to-file, edit-in-review). open the row
    -- under the cursor first so they act on it, not the last-shown diff, then defer to
    -- the shared entry points, which act on the driven view and self-guard by source
    local function diff_file_verb(run)
        local lnum = vim.api.nvim_win_get_cursor(self.winid)[1]
        local m = self.meta[lnum]
        if not (m and m.kind == "file") then
            return vim.notify("differ: put the cursor on a file", vim.log.levels.WARN)
        end
        if lnum ~= self.selected_row then
            self:select()
        end
        run()
    end
    map(km.close, function()
        require("differ.command").close()
    end, "close the session")
    map(km.toggle_panel, function()
        require("differ.command").panel()
    end, "toggle the file panel")
    map(km.select, function()
        self:select()
    end, "open / toggle fold")
    map(km.next_file, function()
        self:goto_file("next")
    end, "next file")
    map(km.prev_file, function()
        self:goto_file("prev")
    end, "previous file")
    map(km.first_file, function()
        self:cursor_to_edge("first")
    end, "first file")
    map(km.last_file, function()
        self:cursor_to_edge("last")
    end, "last file")
    map(km.next_section, function()
        self:goto_section("next")
    end, "next section")
    map(km.prev_section, function()
        self:goto_section("prev")
    end, "previous section")
    -- next/prev hunk drive the diff view's hunk nav from the panel (bound buffer-
    -- locally in the diff window too), so hunk stepping works from either side
    map(km.next_hunk, function()
        require("differ").goto_hunk("next")
    end, "next hunk")
    map(km.prev_hunk, function()
        require("differ").goto_hunk("prev")
    end, "previous hunk")
    map(km.goto_file, function()
        diff_file_verb(function()
            require("differ").jump_to_file()
        end)
    end, "go to the real file")
    map(km.help, function()
        self:show_help()
    end, "help")
    map(km.toggle_listing, function()
        self:toggle_listing()
    end, "toggle listing (tree / name)")
    map(km.close_node, function()
        self:close_node()
    end, "close node / parent")
    map(km.close_all, function()
        self:set_all_folds(true)
    end, "close all nodes")
    map(km.open_all, function()
        self:set_all_folds(false)
    end, "open all nodes")
    map(km.scroll_down, function()
        self:scroll("down")
    end, "scroll down a quarter page")
    map(km.scroll_up, function()
        self:scroll("up")
    end, "scroll up a quarter page")
    if self.actions then
        map(km.stage, function()
            self:stage_op("stage")
        end, "stage file")
        map(km.unstage, function()
            self:stage_op("unstage")
        end, "unstage file")
        map(km.stage_all, function()
            self:stage_op("stage_all")
        end, "stage all")
        map(km.unstage_all, function()
            self:stage_op("unstage_all")
        end, "unstage all")
        map(km.discard, function()
            self:discard()
        end, "discard file")
        map(km.refresh, function()
            self:reload()
        end, "refresh")
        map(km.edit_file, function()
            diff_file_verb(function()
                require("differ").edit_file()
            end)
        end, "edit the real file")
    end
    -- session-supplied maps the generic panel doesn't own (e.g. the pr viewed nav)
    for _, m in ipairs(self.extra_keymaps or {}) do
        map(m.spec, m.fn, m.desc)
    end
end

-- create the split in the configured position, bind the buffer, set window opts
function Panel:_open_window()
    if self.position == "top" then
        vim.cmd(("topleft %dsplit"):format(self.height))
    elseif self.position == "left" then
        vim.cmd(("topleft %dvsplit"):format(self.width))
    elseif self.position == "right" then
        vim.cmd(("botright %dvsplit"):format(self.width))
    else -- bottom (default)
        vim.cmd(("botright %dsplit"):format(self.height))
    end
    self.winid = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(self.winid, self.bufnr)
    self:_setup_window()
end

-- close the panel window but keep the buffer + state (for re-positioning)
function Panel:_close_window()
    if self:is_open() then
        pcall(vim.api.nvim_win_close, self.winid, true)
    end
    self.winid = nil
end

-- open the panel in its position and focus it
---@return differ.Panel
function Panel:open()
    highlights.ensure()
    self.origin_win = vim.api.nvim_get_current_win()
    self:_open_window()
    self:render()
    vim.api.nvim_win_set_cursor(self.winid, { self:_first_file_line(), 0 })
    self:_watch_external_changes()
    current = self
    return self
end

-- refresh when git state may have changed outside differ, without a manual R.
-- FocusGained: back from another app / tmux pane. ShellCmdPost: an in-nvim `:!git`.
-- TermClose / TermLeave: a terminal UI like lazygit run in a float, which never
-- drops nvim's own OS focus so FocusGained doesn't fire. the refresh is scheduled so
-- it runs once the terminal window has finished tearing down. only worktree-status
-- panels reload; rev-pair lists don't track the worktree. FocusGained needs
-- `focus-events on` under tmux
function Panel:_watch_external_changes()
    if not self.actions then
        return
    end
    self.augroup = vim.api.nvim_create_augroup("differ.panel." .. self.bufnr, { clear = true })
    vim.api.nvim_create_autocmd({ "FocusGained", "ShellCmdPost", "TermClose", "TermLeave" }, {
        group = self.augroup,
        desc = "differ: refresh the panel when git state changed externally",
        callback = function()
            vim.schedule(function()
                if not self:is_alive() then
                    return
                end
                self:reload()
            end)
        end,
    })
end

---@return boolean
function Panel:is_open()
    return self.winid ~= nil and vim.api.nvim_win_is_valid(self.winid)
end

-- the session still exists, whether or not the sidebar is shown: :close wipes the
-- buffer, hide() only drops the window. what refreshes gate on, so a queued one can't
-- land on a closed panel while a hidden one still reloads
---@return boolean
function Panel:is_alive()
    return vim.api.nvim_buf_is_valid(self.bufnr)
end

-- the meta row holding `key`: staging can move a file's row to another section, and
-- the cursor should follow the file rather than sit on whatever row slid into its
-- place. nil when the path left the list entirely
---@param key string|nil
---@return integer|nil
function Panel:_row_of_key(key)
    if not key then
        return nil
    end
    for i, m in ipairs(self.meta) do
        if m.kind == "file" and entry_key(m.entry) == key then
            return i
        end
    end
    return nil
end

-- the cursor's restorable position: the file entry under it (by identity, so it
-- survives the rows shifting) plus the raw line, used when the cursor isn't on a
-- file row or its entry is gone
---@return { lnum: integer, key: string|nil }
function Panel:_cursor_anchor()
    local lnum = self:is_open() and vim.api.nvim_win_get_cursor(self.winid)[1] or 1
    local m = self.meta[lnum]
    return { lnum = lnum, key = m and m.kind == "file" and entry_key(m.entry) or nil }
end

-- put the cursor back where the anchor was taken: on its file wherever the rebuild
-- moved it, else its old line. restoring by line alone silently renames the selection
-- when rows leave the list above it
---@param anchor { lnum: integer, key: string|nil }
function Panel:_restore_anchor(anchor)
    self:_restore_cursor(self:_row_of_key(anchor.key) or anchor.lnum)
end

-- restore the cursor line after a re-render/reposition (clamped to the content)
---@param lnum integer
function Panel:_restore_cursor(lnum)
    if self:is_open() then
        pcall(
            vim.api.nvim_win_set_cursor,
            self.winid,
            { math.min(lnum, math.max(#self.lines, 1)), 0 }
        )
    end
end

-- runtime API (per-view control, not setup config) ----------------

-- switch the listing mode live (tree / name)
---@param listing "tree"|"name"
function Panel:set_listing(listing)
    self.listing = listing
    if self:is_open() then
        local anchor = self:_cursor_anchor()
        self:render()
        self:_restore_anchor(anchor)
    end
end

-- toggle the listing mode: tree <-> name
function Panel:toggle_listing()
    self:set_listing(self.listing == "tree" and "name" or "tree")
end

-- move the panel to a new position live, preserving the buffer, fold state, and
-- the main (origin) window
---@param position "bottom"|"top"|"left"|"right"
function Panel:set_position(position)
    self.position = position
    if not self:is_open() then
        return
    end
    local lnum = vim.api.nvim_win_get_cursor(self.winid)[1]
    local origin = self.origin_win
    self:_close_window()
    if origin and vim.api.nvim_win_is_valid(origin) then
        vim.api.nvim_set_current_win(origin)
    end
    self:_open_window()
    self.origin_win = origin
    self:render()
    self:_restore_cursor(lnum)
end

-- hide the sidebar window but keep the buffer, folds, selection, and the diff view
-- it drives alive (the session tab survives), so show() can bring it back
function Panel:hide()
    self:_close_window()
end

-- restore a hidden sidebar: reopen its window from the kept buffer + state, landing
-- the cursor on the selected file. focusing origin_win first also switches back to
-- the session tab; mirrors set_position's reopen so origin_win survives
function Panel:show()
    if self:is_open() or not vim.api.nvim_buf_is_valid(self.bufnr) then
        return self
    end
    local origin = self.origin_win
    if origin and vim.api.nvim_win_is_valid(origin) then
        vim.api.nvim_set_current_win(origin)
    end
    self:_open_window()
    self.origin_win = origin
    self:render()
    self:_restore_cursor(self.selected_row or self:_first_file_line())
    return self
end

-- hide / show the sidebar in place; the session (tab + diff view) survives either
-- way. :Differ close ends the session
function Panel:toggle()
    if self:is_open() then
        self:hide()
    else
        self:show()
    end
end

-- close the panel window and wipe its buffer. `on_close` (if set) tears down the
-- diff view the panel drives, so closing the panel ends the whole differ session.
-- idempotent: a caller holding a reference to a session that ended itself (on_empty)
-- must not re-run the teardown
function Panel:close()
    if not self:is_alive() then
        return
    end
    self:_close_window()
    if self.augroup then
        pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
        self.augroup = nil
    end
    if self.win_augroup then
        pcall(vim.api.nvim_del_augroup_by_id, self.win_augroup)
        self.win_augroup = nil
    end
    if vim.api.nvim_buf_is_valid(self.bufnr) then
        vim.api.nvim_buf_delete(self.bufnr, { force = true })
    end
    if current == self then
        current = nil
    end
    if self.on_close then
        self.on_close()
    end
end

-- the live panel, if one is open: the entry point for the runtime API
---@return differ.Panel|nil
function Panel.current()
    return current
end

return Panel
