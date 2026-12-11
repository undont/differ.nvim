-- the merge-tool session: lay the 3-way render into windows — ours / theirs on
-- top (plus base under the diff4 layout), the result spine full-width below — drive
-- conflict navigation (]x/[x), and resolve per conflict (take ours/theirs/both/base/none),
-- splicing the chosen slab into the result and stripping the markers. the result column is
-- the real worktree file: a write only saves it. ]f/[f, continue, skip and gC save the result
-- and stage it once marker-free; ]f/[f then step to the next/prev conflicted file. the session
-- stays open until :Differ close.
--
-- each input column is a read-only scratch buffer of a whole stage file, so windows use
-- native `number` + native syntax; conflict regions are extmark-only in the differ.merge
-- namespace (no buffer/text touch on the inputs).
--
-- the UX-polish slice makes the result readable without hiding anything: it's the file the
-- user hand-edits, so the raw conflict markers stay as real text. each conflict region is
-- coloured per side (marker lines included), the conflict under the cursor is emphasised, a
-- winbar counts the conflicts, the input panes recentre on the active conflict, unchanged
-- regions are foldable, and a take-this briefly flashes the lines it produced

local set_local = require("differ.util.win").set_local
local keymap = require("differ.util.keymap")
local tab_util = require("differ.util.tab")
local plural = require("differ.util.text").plural
local merge_files = require("differ.merge.files")
local merge_deleted = require("differ.merge.deleted")
local whole = require("differ.merge.whole")
local conflict = require("differ.git.conflict")
local find_run = require("differ.util.lines").find_run
local bind = keymap.bind

local M = {}

local merge_ns = vim.api.nvim_create_namespace("differ.merge")
local flash_ns = vim.api.nvim_create_namespace("differ.merge.flash")
-- the tracked conflicts: one extmark per conflict, spanning its block. it rides edits,
-- `invalidate` retires it when its whole block is deleted, and undo restores both text and
-- mark together. its own namespace, since paint_result clears merge_ns on every repaint
local anchor_ns = vim.api.nvim_create_namespace("differ.merge.anchor")
local notice_ns = vim.api.nvim_create_namespace("differ.merge.notice")

local FOLDTEXT_EXPR = 'v:lua.require("differ.ui.foldtext").render()'

---@type table<string, { normal: string, active: string }> -- result section side -> hl pair
local SECTION_HL = {
    ours = { normal = "differMergeOurs", active = "differMergeOursActive" },
    base = { normal = "differMergeBase", active = "differMergeBaseActive" },
    theirs = { normal = "differMergeTheirs", active = "differMergeTheirsActive" },
}

---@type table<string, { body: string, sign: string }> -- input side -> body hl + sign hl
local INPUT_HL = {
    ours = { body = "differMergeOursStrong", sign = "differMergeSignOurs" },
    base = { body = "differMergeBaseStrong", sign = "differMergeSignBase" },
    theirs = { body = "differMergeTheirsStrong", sign = "differMergeSignTheirs" },
}

---@class differ.MergeInput
---@field side "ours"|"base"|"theirs"
---@field win integer
---@field regions differ.merge.ColumnRegion[]  -- the side's located slabs, original indices

---@class differ.merge.Slabs
---@field ours string[]
---@field theirs string[]
---@field base string[]|nil

-- a conflict the session tracks: an anchor whose range still holds a marker line
---@class differ.merge.Tracked
---@field index integer        -- the anchor's conflict index
---@field result_start integer -- the anchor's range
---@field result_end integer
---@field stop integer         -- where ]x lands: the region's `<<<<<<<`, else the first marker
---@field region differ.merge.Region|nil -- the live parse, nil while its markers are broken
---@field shared boolean       -- the region overlaps more than one anchor

---@class differ.MergeSession
---@field root string
---@field path string
---@field regions differ.merge.Region[]   -- the complete regions the live result buffer parses to
---@field orphans integer[]               -- marker lines no region uses, content excluded (conflict.markers)
---@field content_markers table<string, true> -- marker-shaped text that is content outside every conflict
---@field conflicts differ.merge.Tracked[] -- the unresolved conflicts, in result order
---@field strays integer[]                -- first lines of marker groups outside every conflict
---@field slabs table<integer, differ.merge.Slabs> -- conflict index -> the slabs it last parsed with
---@field marker_size integer             -- the path's conflict-marker-size
---@field anchors table<integer, integer> -- anchor extmark id -> original conflict index
---@field base_slabs table<integer, string[]> -- original conflict index -> recovered base slab
---@field total integer                   -- highest conflict index, original plus restored
---@field restored table<integer, true>   -- indices of regions a hand edit restored after the build
---@field active_index integer|nil        -- index of the conflict under the cursor
---@field labels table<string, string>    -- side -> winbar pane label (OURS (HEAD), ...)
---@field no_ancestor boolean             -- add/add: the base pane says so rather than sitting empty
---@field deleted "ours"|"theirs"|"both"|nil -- the side with no version (MergeModel.deleted)
---@field whole differ.merge.WholeKind|nil -- taken whole: the result is a scratch notice, not the file
---@field gone boolean|nil -- a text file missing from the worktree (MergeModel.gone)
---@field layout "default"|"diff4"  -- the chosen layout, reused when stepping to another file
---@field files string[]                -- the conflicted files at session start, in git's order (]f/[f)
---@field file_index integer            -- this file's position in files
---@field left integer                  -- conflicted files left, this one included (for the winbar)
---@field resolved boolean              -- this file's conflict was cleared this session
---@field written boolean               -- the session wrote this file's result
---@field pending boolean|nil           -- written since the last stage
---@field removed boolean|nil           -- a modify/delete file deleted this session
---@field head string|nil               -- HEAD at session start; a move means the operation went on
---@field operation string|nil          -- the in-progress operation at session start
---@field watcher differ.git.Watcher|nil -- the git dir watch for changes made outside the session
---@field result_win integer
---@field result_buf integer              -- the real worktree file (editable), or a whole-file scratch notice
---@field bufs integer[]                  -- the scratch buffers (deleted on close)
---@field inputs differ.MergeInput[]       -- the input panes (for pane sync on navigation)
---@field win_side table<integer, string> -- window id -> side (for the winbar)
---@field return_tab integer
---@field session_tab integer
---@field keymaps table                   -- resolved merge keymaps (for the g? cheatsheet)
---@field saved_autoformat any            -- the result buffer's prior disable_autoformat, restored on close
---@field saved_markdown_render boolean|nil -- the result buffer's prior render-markdown state, restored on close
---@field saved_diagnostics boolean       -- the result buffer's prior diagnostic enable state, restored on close
---@field autoformat_warned boolean|nil   -- set once a save is seen to have reformatted the markers
---@field diag_aug integer|nil            -- the DiagnosticChanged hook that hushes the result
---@field aug integer|nil                 -- the session augroup on the result buffer
---@field held_keys differ.keymap.Held[] -- the maps bound on the result buffer, with what they replaced

---@type differ.MergeSession|nil
local session = nil

-- the result-buffer conflict chords (<leader>co/ct/cb/ca/cx) are multi-key, so nvim waits
-- timeoutlen for the completing key. a short global timeoutlen (which-key setups often run
-- 200ms) drops them unless typed fast, so widen the window to a generous floor while the
-- cursor sits in the result buffer and restore the user's value on leave/close. timeoutlen
-- is global-only (no buffer scope), hence a save/restore rather than set_local; the nil
-- guard keeps it re-entrant and never lowers an already-larger setting
local saved_timeoutlen = nil

local function bump_timeout()
    if saved_timeoutlen == nil then
        saved_timeoutlen = vim.o.timeoutlen
        vim.o.timeoutlen = math.max(saved_timeoutlen, 1000)
    end
end

local function restore_timeout()
    if saved_timeoutlen ~= nil then
        vim.o.timeoutlen = saved_timeoutlen
        saved_timeoutlen = nil
    end
end

-- the recovered base comes from raw stage blobs, so on a CRLF repo every line ends `\r`.
-- the result buffer is the worktree file as nvim loaded it, and nvim strips the CR into
-- fileformat=dos, so splicing a slab carrying its own would have :w write a second one.
-- ours/theirs need no such thing: they are re-parsed from the buffer at resolve time
---@param slab string[]|nil
---@return string[]|nil
local function strip_cr(slab)
    if not slab then
        return slab
    end
    local out = {}
    for i, line in ipairs(slab) do
        out[i] = (line:gsub("\r$", ""))
    end
    return out
end

---@param msg string
---@param level integer|nil
local function notify(msg, level)
    vim.notify("differ: " .. msg, level or vim.log.levels.INFO)
end

-- the active session, or nil. exposed so :Differ close can route to it
---@return differ.MergeSession|nil
function M.current()
    return session
end

-- the session to act on, or nil once its result window has gone. every verb reads the
-- cursor from that window, so a session that outlived it can't do anything but raise
-- E5108 from inside a keymap: tear it down instead. the WinClosed/TabClosed hooks
-- normally get there first; this is the net for a teardown they can't see
---@return differ.MergeSession|nil
local function live_session()
    if not session then
        return nil
    end
    if not vim.api.nvim_win_is_valid(session.result_win) then
        M.close()
        return nil
    end
    return session
end

-- the result is the real file, so the user's LSP/linter parses it and reports errors over
-- the conflict markers (invalid source). disabling display alone leaves the diagnostics
-- stored for hover floats and the loc/qf list, so also clear them outright and keep them
-- cleared as the producers re-publish (DiagnosticChanged), until the session closes.
-- returns the augroup id so close can drop the hook
---@param buf integer
---@return integer|nil augroup
local function suppress_diagnostics(buf)
    if not vim.diagnostic then
        return nil
    end
    local clearing = false
    local function clear()
        -- guard re-entry (reset itself fires DiagnosticChanged) and skip when already empty
        if clearing or #vim.diagnostic.get(buf) == 0 then
            return
        end
        clearing = true
        vim.diagnostic.reset(nil, buf) -- all namespaces for this buffer
        clearing = false
    end
    clear()
    local aug = vim.api.nvim_create_augroup("differ.merge.diag." .. buf, { clear = true })
    vim.api.nvim_create_autocmd("DiagnosticChanged", {
        group = aug,
        buffer = buf,
        callback = clear,
    })
    return aug
end

-- toggle render-markdown.nvim for one buffer; its buf_enable/buf_disable act on the current
-- buffer, so run them in the buffer's context. guarded so a missing plugin is a no-op
---@param buf integer
---@param on boolean
local function set_markdown_render(buf, on)
    local ok, rm = pcall(require, "render-markdown")
    if ok then
        pcall(vim.api.nvim_buf_call, buf, function()
            local fn = on and rm.buf_enable or rm.buf_disable
            fn()
        end)
    end
end

-- the result is a real `.md` file when the conflict is in markdown, and an in-buffer
-- renderer (render-markdown.nvim) treats it as prose: it conceals the `>>>>>>>`/`<<<<<<<`
-- runs as nested block-quotes and overlays a quote glyph, hiding the very markers the user
-- resolves here. read the buffer's current render state (so close can restore it), then
-- disable rendering for the session. guarded: a no-op when the plugin isn't loaded (e.g. a
-- non-markdown result) or absent
---@param buf integer
---@return boolean|nil prior  -- the buffer's render-markdown enabled state before disabling
local function quiet_markdown_render(buf)
    -- only markdown results are at risk; gating here also avoids a lazy `require` loading the
    -- plugin for an unrelated result filetype
    if vim.bo[buf].filetype ~= "markdown" then
        return nil
    end
    local prior
    local ok_state, state = pcall(require, "render-markdown.state")
    if ok_state then
        local ok_cfg, cfg = pcall(state.get, buf)
        if ok_cfg and cfg then
            prior = cfg.enabled
        end
    end
    set_markdown_render(buf, false)
    return prior
end

-- a scratch buffer for one column: the side's content, named + filetyped so native
-- syntax highlights it (these are whole, valid source files, unlike the diff buffers),
-- locked read-only for this slice
---@param side string
---@param path string
---@param lines string[]
---@return integer bufnr
local function make_buffer(side, path, lines)
    local buf = vim.api.nvim_create_buf(false, true)
    local name = ("differ://merge/%s/%s"):format(side, path)
    if not pcall(vim.api.nvim_buf_set_name, buf, name) then
        pcall(vim.api.nvim_buf_set_name, buf, name .. "#" .. buf)
    end
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].filetype = vim.filetype.match({ filename = path }) or ""
    return buf
end

-- paint a full-line background over an inclusive 1-based range (extmark-only, invariant 2).
-- clamps to the buffer: a hand-edit can leave a cached region pointing past the new EOF for
-- the moment between the edit and the re-parse, and an out-of-range extmark would throw
---@param buf integer
---@param first integer
---@param last integer
---@param hl string
local function paint_lines(buf, first, last, hl)
    local count = vim.api.nvim_buf_line_count(buf)
    for row = math.max(first - 1, 0), math.min(last - 1, count - 1) do
        vim.api.nvim_buf_set_extmark(buf, merge_ns, row, 0, {
            end_row = row + 1,
            end_col = 0,
            hl_group = hl,
            hl_eol = true,
            priority = 100,
        })
    end
end

-- paint an input pane's located slabs: a strong side tint plus a ▌ gutter sign, so the
-- conflicting lines pop out of the otherwise full, unhighlighted stage file
---@param buf integer
---@param side "ours"|"base"|"theirs"
---@param regions differ.merge.ColumnRegion[]
local function paint_input(buf, side, regions)
    local hl = INPUT_HL[side]
    for _, r in ipairs(regions) do
        for row = r.first - 1, r.last - 1 do
            vim.api.nvim_buf_set_extmark(buf, merge_ns, row, 0, {
                end_row = row + 1,
                end_col = 0,
                hl_group = hl.body,
                hl_eol = true,
                priority = 100,
            })
            -- a ranged mark also draws its sign on its end row, so the sign gets a point mark
            vim.api.nvim_buf_set_extmark(buf, merge_ns, row, 0, {
                priority = 100,
                sign_text = "▌",
                sign_hl_group = hl.sign,
            })
        end
    end
end

-- paint each conflict region in the result, coloured per side with the marker lines drawn
-- in their section's colour (the markers stay visible: this is the file the user edits).
-- ours runs <<<<<<< .. the base/sep marker, base runs ||||||| .. the sep, theirs runs
-- ======= .. >>>>>>> (so the closing marker reads as theirs). the block under the cursor
-- paints at full strength, and an orphan marker line gets its own tint. driven by the live
-- parse on the session, so a hand-edit or a splice both recompute from one source
---@param active integer|nil  -- the live index of the conflict under the cursor
local function paint_result(active)
    local s = assert(session)
    vim.api.nvim_buf_clear_namespace(s.result_buf, merge_ns, 0, -1)
    for _, c in ipairs(s.conflicts) do
        local r = c.region
        if r then
            local on = c.index == active
            local function fill(side, first, last)
                local pair = SECTION_HL[side]
                paint_lines(s.result_buf, first, last, on and pair.active or pair.normal)
            end
            fill("ours", r.result_start, (r.mark_base or r.mark_sep) - 1)
            if r.mark_base then
                fill("base", r.mark_base, r.mark_sep - 1)
            end
            fill("theirs", r.mark_sep, r.result_end)
        end
    end
    for _, lnum in ipairs(s.orphans) do
        paint_lines(s.result_buf, lnum, lnum, "differMergeConflict")
    end
end

---@param lnum integer
---@return string
local function incomplete(lnum)
    return ("incomplete conflict at line %d"):format(lnum)
end

-- briefly highlight the lines a take-this produced, cleared after ~250ms on its own
-- namespace so the flash never lingers under the section colours
---@param buf integer
---@param first integer  -- 1-based
---@param count integer
local function flash(buf, first, count)
    if count <= 0 then
        return
    end
    for row = first - 1, first - 1 + count - 1 do
        vim.api.nvim_buf_set_extmark(buf, flash_ns, row, 0, {
            end_row = row + 1,
            end_col = 0,
            hl_group = "differMergeFlash",
            hl_eol = true,
            priority = 250,
        })
    end
    vim.defer_fn(function()
        if vim.api.nvim_buf_is_valid(buf) then
            vim.api.nvim_buf_clear_namespace(buf, flash_ns, 0, -1)
        end
    end, 250)
end

-- one anchor per conflict, spanning its block to the end of its last line. a splice that
-- replaces the whole block retires it, undo brings both back, and a hand edit that keeps
-- any of the block keeps it
---@param s differ.MergeSession
---@param first integer
---@param last integer
---@param id integer|nil  -- an existing anchor to move
---@return integer
local function set_anchor(s, first, last, id)
    local tail = vim.api.nvim_buf_get_lines(s.result_buf, last - 1, last, false)[1] or ""
    return vim.api.nvim_buf_set_extmark(s.result_buf, anchor_ns, first - 1, 0, {
        id = id,
        end_row = last - 1,
        end_col = #tail,
        invalidate = true,
    })
end

---@param s differ.MergeSession
---@param first integer
---@param last integer
---@param index integer
local function place_anchor(s, first, last, index)
    s.anchors[set_anchor(s, first, last)] = index
    s.slabs[index] = s.slabs[index] or { ours = {}, theirs = {} }
end

---@class differ.merge.Span
---@field id integer
---@field index integer
---@field first integer
---@field last integer

-- the valid anchors in result order
---@param s differ.MergeSession
---@return differ.merge.Span[]
local function spans(s)
    local out = {}
    for _, m in
        ipairs(vim.api.nvim_buf_get_extmarks(s.result_buf, anchor_ns, 0, -1, { details = true }))
    do
        if not m[4].invalid then
            out[#out + 1] =
                { id = m[1], index = s.anchors[m[1]], first = m[2] + 1, last = m[4].end_row + 1 }
        end
    end
    table.sort(out, function(a, b)
        return a.first < b.first or (a.first == b.first and a.id < b.id)
    end)
    return out
end

---@param a { first: integer, last: integer }
---@param r differ.merge.Region
---@return boolean
local function overlaps(a, r)
    return a.first <= r.result_end and a.last >= r.result_start
end

-- attach each complete region to the first free anchor it overlaps, snapping the anchor to
-- its span. a region overlapping none is restored: a new anchor and the next index
---@param s differ.MergeSession
---@return differ.merge.Span[] live, table<integer, differ.merge.Region> owner, table<integer, boolean> shared
local function attach_regions(s)
    local live = spans(s)
    local owner, shared, restored = {}, {}, false
    for _, r in ipairs(s.regions) do
        local hits, free = 0, nil
        for _, a in ipairs(live) do
            if overlaps(a, r) then
                hits = hits + 1
                free = free or (not owner[a.id] and a or nil)
            end
        end
        if free then
            if free.first ~= r.result_start or free.last ~= r.result_end then
                set_anchor(s, r.result_start, r.result_end, free.id)
                free.first, free.last = r.result_start, r.result_end
            end
            owner[free.id], shared[free.id] = r, hits > 1
        elseif hits == 0 then
            s.total = s.total + 1
            s.restored[s.total] = true
            place_anchor(s, r.result_start, r.result_end, s.total)
            restored = true
        end
    end
    if restored then
        return attach_regions(s)
    end
    return live, owner, shared
end

-- every marker line: the orphans plus the complete regions' own
---@param s differ.MergeSession
---@return table<integer, true>
local function marker_set(s)
    local set = {}
    for _, lnum in ipairs(s.orphans) do
        set[lnum] = true
    end
    for _, r in ipairs(s.regions) do
        for _, lnum in ipairs({ r.result_start, r.mark_base, r.mark_sep, r.result_end }) do
            set[lnum] = true
        end
    end
    return set
end

-- the first line of each incomplete marker group outside every tracked conflict
---@param s differ.MergeSession
---@param lines string[]
---@return integer[]
local function find_strays(s, lines)
    local out = {}
    for _, g in ipairs(conflict.incomplete(lines, s.marker_size, s.orphans)) do
        local c = nil
        for _, t in ipairs(s.conflicts) do
            if g.first >= t.result_start and g.first <= t.result_end then
                c = t
            end
        end
        if not c then
            out[#out + 1] = g.first
        end
    end
    return out
end

-- re-derive the tracked conflicts from the live buffer: each anchor whose range still holds
-- a marker line is unresolved. the slabs a conflict last parsed with are kept for when its
-- markers break
---@param s differ.MergeSession
---@return string[]  -- the buffer's lines
local function track(s)
    local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
    s.regions = conflict.parse(lines, s.marker_size)
    local live, owner, shared = attach_regions(s)
    local ranges = {}
    for i, a in ipairs(live) do
        ranges[i] = { result_start = a.first, result_end = a.last }
    end
    local orphans = conflict.orphans(lines, s.marker_size)
    s.orphans = conflict.markers(lines, orphans, ranges, s.content_markers)
    local is_marker = marker_set(s)
    s.conflicts = {}
    for _, a in ipairs(live) do
        local r = owner[a.id]
        if r then
            s.slabs[a.index] = { ours = r.ours, theirs = r.theirs, base = r.base }
        end
        local stop = nil
        for lnum = a.first, a.last do
            if is_marker[lnum] then
                stop = stop or lnum
            end
        end
        if stop then
            s.conflicts[#s.conflicts + 1] = {
                index = a.index,
                result_start = a.first,
                result_end = a.last,
                stop = r and r.result_start or stop,
                region = r,
                shared = shared[a.id] or false,
            }
        end
    end
    s.strays = find_strays(s, lines)
    return lines
end

-- the conflict whose range holds result line `lnum`, else nil
---@param s differ.MergeSession
---@param lnum integer
---@return differ.merge.Tracked|nil
local function conflict_on(s, lnum)
    for _, c in ipairs(s.conflicts) do
        if lnum >= c.result_start and lnum <= c.result_end then
            return c
        end
    end
    return nil
end

-- the index of the conflict under the result cursor, else nil
---@return integer|nil
local function active_index()
    local s = assert(session)
    if not vim.api.nvim_win_is_valid(s.result_win) then
        return nil
    end
    local c = conflict_on(s, vim.api.nvim_win_get_cursor(s.result_win)[1])
    return c and c.index
end

---@param lines string[]
---@param span differ.merge.ColumnRegion
---@param slab string[]
---@return boolean
local function holds(lines, span, slab)
    if span.last - span.first + 1 ~= #slab then
        return false
    end
    for k, line in ipairs(slab) do
        if lines[span.first + k - 1] ~= line then
            return false
        end
    end
    return true
end

-- move an input pane's slabs onto the live regions' text, in order: a slab that no longer
-- holds its region's text moves to where that text is found, else stays put
---@param s differ.MergeSession
---@param inp differ.MergeInput
---@param indexed { region: differ.merge.Region, index: integer }[]
---@return boolean changed
local function relocate(s, inp, indexed)
    local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(inp.win), 0, -1, false)
    local at = {}
    for i, span in ipairs(inp.regions) do
        at[span.index] = i
    end
    local changed, from = false, 1
    for _, e in ipairs(indexed) do
        local slab = e.region[inp.side]
        if inp.side == "base" then
            slab = e.region.base or s.base_slabs[e.index]
        end
        local span = at[e.index] and inp.regions[at[e.index]]
        if slab and #slab > 0 and not (span and holds(lines, span, slab)) then
            local first = find_run(lines, slab, from)
            if first then
                span = { index = e.index, first = first, last = first + #slab - 1 }
                inp.regions[at[e.index] or #inp.regions + 1] = span
                changed = true
            end
        end
        if span then
            from = math.max(from, span.last + 1)
        end
    end
    return changed
end

-- keep the input panes' slabs on the intact conflicts' text. a hand edit can restore a
-- region the build never parsed, so the build-time slabs no longer cover every one; a
-- broken conflict keeps the slabs it had
---@param s differ.MergeSession
local function track_inputs(s)
    local indexed = {}
    for _, c in ipairs(s.conflicts) do
        if c.region then
            indexed[#indexed + 1] = { region = c.region, index = c.index }
        end
    end
    for _, inp in ipairs(s.inputs) do
        if vim.api.nvim_win_is_valid(inp.win) and relocate(s, inp, indexed) then
            local buf = vim.api.nvim_win_get_buf(inp.win)
            vim.api.nvim_buf_clear_namespace(buf, merge_ns, 0, -1)
            paint_input(buf, inp.side, inp.regions)
        end
    end
end

-- re-derive the tracked conflicts from the result buffer and repaint the result and panes
local function repaint_result()
    local s = assert(session)
    track(s)
    track_inputs(s)
    s.active_index = active_index()
    paint_result(s.active_index)
end

-- run fn with scrollbind off on every merge window, then restore it. the panes are
-- scroll-bound so manual scrolling tracks across columns, but a programmatic cursor move +
-- zz would otherwise feed back through the bind (an input pane's zz dragging the result
-- cursor off the conflict, stalling ]x), so centring happens with the bind lifted
---@param fn fun()
local function without_scrollbind(fn)
    local s = assert(session)
    local saved = {}
    local function each(f)
        for _, inp in ipairs(s.inputs) do
            if vim.api.nvim_win_is_valid(inp.win) then
                f(inp.win)
            end
        end
        if vim.api.nvim_win_is_valid(s.result_win) then
            f(s.result_win)
        end
    end
    each(function(w)
        saved[w] = vim.wo[w].scrollbind
        set_local(w, "scrollbind", false)
    end)
    local ok, err = pcall(fn)
    each(function(w)
        if saved[w] ~= nil then
            set_local(w, "scrollbind", saved[w])
        end
    end)
    if not ok then
        error(err)
    end
end

-- centre each input window on the active conflict's slab (matched by original index), so
-- all panes show one conflict together. a slab that wasn't located simply doesn't scroll
---@param index integer|nil  -- original conflict index (nil when none is active)
local function sync_inputs(index)
    if not (session and index) then
        return
    end
    without_scrollbind(function()
        for _, inp in ipairs(session.inputs) do
            if vim.api.nvim_win_is_valid(inp.win) then
                for _, r in ipairs(inp.regions) do
                    if r.index == index then
                        vim.api.nvim_win_set_cursor(inp.win, { r.first, 0 })
                        vim.api.nvim_win_call(inp.win, function()
                            vim.cmd("normal! zz")
                        end)
                        break
                    end
                end
            end
        end
    end)
end

-- when the active conflict changes, repaint the emphasis and recentre the input panes on
-- it, so moving the result cursor (by scroll or motion, not just ]x/[x) keeps ours/theirs
-- aligned. no-ops while the cursor stays in one block, so the painter doesn't run per key
local function on_cursor_moved()
    if not session then
        return
    end
    local active = active_index()
    if active == session.active_index then
        return
    end
    session.active_index = active
    paint_result(active)
    sync_inputs(active)
end

-- jump the result cursor to the next/prev conflict, complete, broken or a stray marker
-- group (wrapping at the ends), repaint the emphasis, and scroll the input panes to it
---@param dir "next"|"prev"
local function goto_conflict(dir)
    if not live_session() then
        return
    end
    local stops = vim.list_extend({}, session.strays)
    for _, c in ipairs(session.conflicts) do
        stops[#stops + 1] = c.stop
    end
    if #stops == 0 then
        return notify("no conflicts remain")
    end
    table.sort(stops)
    local cur = vim.api.nvim_win_get_cursor(session.result_win)[1]
    local target
    for _, lnum in ipairs(stops) do
        if dir == "next" and lnum > cur then
            target = target or lnum
        elseif dir == "prev" and lnum < cur then
            target = lnum -- keep the last one below the cursor
        end
    end
    if not target then -- wrap
        target = dir == "next" and stops[1] or stops[#stops]
    end
    -- a stray group is named in the winbar when nothing else is left
    local named = #session.conflicts == 0 and target == session.orphans[1]
    if vim.tbl_contains(session.strays, target) and not named then
        notify(incomplete(target))
    end
    vim.api.nvim_win_set_cursor(session.result_win, { target, 0 })
    vim.api.nvim_win_call(session.result_win, function()
        vim.cmd("normal! zz")
    end)
    on_cursor_moved()
end

-- every marker line in the file, orphans included, in order. mark_base is nil under the
-- default conflictStyle, set under diff3/zdiff3
---@return integer[]
local function marker_lines()
    local lines = vim.list_extend({}, session.orphans)
    for _, r in ipairs(session.regions) do
        lines[#lines + 1] = r.result_start
        if r.mark_base then
            lines[#lines + 1] = r.mark_base
        end
        lines[#lines + 1] = r.mark_sep
        lines[#lines + 1] = r.result_end
    end
    table.sort(lines)
    return lines
end

-- step the result cursor marker to marker, wrapping at the ends like goto_conflict
---@param dir "next"|"prev"
local function goto_marker(dir)
    if not live_session() then
        return
    end
    local cur = vim.api.nvim_win_get_cursor(session.result_win)[1]
    local lines = marker_lines()
    if #lines == 0 then
        return notify("no conflicts remain")
    end
    local target
    for _, lnum in ipairs(lines) do
        if dir == "next" and lnum > cur then
            target = target or lnum
        elseif dir == "prev" and lnum < cur then
            target = lnum
        end
    end
    if not target then -- wrap
        target = dir == "next" and lines[1] or lines[#lines]
    end
    vim.api.nvim_win_set_cursor(session.result_win, { target, 0 })
    vim.api.nvim_win_call(session.result_win, function()
        vim.cmd("normal! zz")
    end)
    on_cursor_moved()
end

-- the conflict at the cursor, else the first one at or below it (so a take-this from just
-- above a block still resolves it)
---@param s differ.MergeSession
---@param lnum integer
---@return differ.merge.Tracked|nil
local function conflict_at(s, lnum)
    local c = conflict_on(s, lnum)
    if c then
        return c
    end
    for _, t in ipairs(s.conflicts) do
        if t.result_start >= lnum then
            return t
        end
    end
    return nil
end

-- the conflict's slabs: the live ones while its markers are intact, else the last it
-- parsed with. take-base falls back to the slab recovered at build time
---@param s differ.MergeSession
---@param c differ.merge.Tracked
---@return differ.merge.Slabs
local function slabs_of(s, c)
    local known = c.region or s.slabs[c.index]
    return { ours = known.ours, theirs = known.theirs, base = known.base or s.base_slabs[c.index] }
end

-- whether every line between a broken conflict's surviving markers appears in one of its
-- slabs, so a take replaces nothing the user typed
---@param s differ.MergeSession
---@param c differ.merge.Tracked
---@param lines string[]
---@return boolean
local function only_own(s, c, lines)
    local marker = {}
    for _, lnum in ipairs(s.orphans) do
        marker[lnum] = true
    end
    local slabs = slabs_of(s, c)
    local known = {}
    for _, slab in ipairs({ slabs.ours, slabs.base or {}, slabs.theirs }) do
        for _, line in ipairs(slab) do
            known[line] = true
        end
    end
    for lnum = c.result_start, c.result_end do
        if not marker[lnum] and not known[lines[lnum]] then
            return false
        end
    end
    return true
end

local TAKE_WORDS = {
    ours = "ours",
    theirs = "theirs",
    both = "ours then theirs",
    base = "base",
    none = "nothing",
}

-- resolve the conflict under the cursor by splicing the chosen slab over its whole range,
-- then re-derive + repaint, flash the produced lines, and advance to the next remaining
-- conflict. a broken conflict takes the slabs it last parsed with, confirming first when
-- its range holds text from neither
---@param choice "ours"|"theirs"|"both"|"base"|"none"
local function resolve_choice(choice)
    local s = live_session()
    if not s then
        return
    end
    if s.deleted then
        return require("differ.merge.deleted").resolve(s, choice)
    end
    if s.gone then
        return require("differ.merge.gone").resolve(s, choice)
    end
    if s.whole then
        return require("differ.merge.whole").resolve(s, choice)
    end
    local lines = track(s)
    if #s.conflicts == 0 and s.orphans[1] then
        return notify(incomplete(s.orphans[1]), vim.log.levels.WARN)
    end
    if #s.conflicts == 0 then
        return notify("no conflicts remain")
    end
    local cur = vim.api.nvim_win_get_cursor(s.result_win)[1]
    local c = conflict_at(s, cur)
    -- a stray marker group between the cursor and the conflict below it is the one meant
    for _, lnum in ipairs(s.strays) do
        if lnum >= cur and (not c or lnum < c.result_start) then
            return notify(incomplete(lnum), vim.log.levels.WARN)
        end
    end
    if not c then
        return notify("no conflict under the cursor", vim.log.levels.WARN)
    end
    local slabs = slabs_of(s, c)
    if choice == "base" and not slabs.base and (s.restored[c.index] or c.shared) then
        return notify(
            "this conflict's markers were edited; run :Differ mergetool again to use its base",
            vim.log.levels.WARN
        )
    end
    local slab = require("differ.merge.resolve").slab(slabs, choice)
    if not slab then
        return notify("no base version in this conflict", vim.log.levels.WARN)
    end
    if not c.region and not only_own(s, c, lines) then
        local tick = vim.api.nvim_buf_get_changedtick(s.result_buf)
        local prompt = ("Replace your edits in the conflict at line %d with %s?"):format(
            c.stop,
            TAKE_WORDS[choice]
        )
        local yes = vim.fn.confirm(prompt, "&Yes\n&No", 2) == 1
        -- confirm runs scheduled callbacks while it blocks: the session or buffer can move
        local unmoved = session == s and vim.api.nvim_buf_get_changedtick(s.result_buf) == tick
        if not (yes and unmoved) then
            return
        end
    end
    local anchor = c.result_start
    vim.bo[s.result_buf].modifiable = true
    -- replace just the conflict's own lines, not the whole buffer: a whole-buffer set
    -- deletes every line and takes the anchors with it, and the surviving conflicts' marks
    -- are exactly what take-base needs afterwards
    vim.api.nvim_buf_set_lines(s.result_buf, c.result_start - 1, c.result_end, false, slab)
    repaint_result()
    flash(s.result_buf, anchor, #slab)
    -- land on the next remaining conflict at or after where this one was
    for _, t in ipairs(s.conflicts) do
        if t.stop >= anchor then
            vim.api.nvim_win_set_cursor(s.result_win, { t.stop, 0 })
            on_cursor_moved()
            return
        end
    end
end

-- the active conflict's position among the remaining ones, nil off a conflict
---@return integer|nil
local function active_pos()
    local s = assert(session)
    for i, c in ipairs(s.conflicts) do
        if c.index == s.active_index then
            return i
        end
    end
    return nil
end

-- the base pane says why it's empty rather than looking broken: add/add has no ancestor at
-- all, and an individual conflict carries no slab when the mapping was too ambiguous to
-- trust. the file-level cause wins, else every conflict would blame itself for it
---@return string
local function base_label()
    local s = assert(session)
    local label = s.labels.base or "BASE"
    if s.no_ancestor then
        return label .. " · no common ancestor"
    end
    local pos = active_pos()
    local c = pos and s.conflicts[pos]
    if c and not s.base_slabs[c.index] then
        return label .. " · none for this conflict"
    end
    return label
end

-- a winbar segment in `hl`, then back to the winbar's own colours
---@param text string
---@param hl string
---@return string
local function tint(text, hl)
    return ("%%#%s#%s%%*"):format(hl, text)
end

-- what a marker-free write does to this file: mid-operation it stages, with none the
-- resolution stays in the worktree
---@param s differ.MergeSession
---@return string
local function resolved_as(s)
    return s.operation and "staged" or "resolved"
end

-- what settles a marker-free result, as a hint
---@param s differ.MergeSession
---@return string
local function settle_hint(s)
    local verb = s.operation and "stage" or "mark resolved"
    local key = require("differ.ui.help").fmt(s.keymaps.next_file)
    if not key then
        return ":Differ continue to " .. verb
    end
    return ("%s to %s"):format(key, verb)
end

-- why this file isn't done: mid-operation it isn't staged; with none, a settle resolves it, so
-- it is unsaved, or saved but not resolved (a formatter, a declined marker, a failed add)
---@param s differ.MergeSession
---@return string
local function unresolved(s)
    local text = "not staged"
    if not s.operation then
        text = vim.bo[s.result_buf].modified and "not saved" or "not resolved"
    end
    return tint(text, "differMergeUnstaged")
end

-- the result winbar: file progress, this file's conflicts or index state, then the files left
---@param s differ.MergeSession
---@return string
local function result_winbar(s)
    local file = ("RESULT · file %d/%d"):format(s.file_index, #s.files)
    local left = ""
    if s.left > 0 and #s.files > 1 then
        left = (" · %s left"):format(plural(s.left, "file"))
    end
    local remaining = #s.conflicts
    if s.deleted and not s.resolved then
        local state = tint(merge_deleted.state(s.deleted, s.no_ancestor), "differMergeUnstaged")
        return ("%s · %s%s"):format(file, state, left)
    end
    if s.gone and not s.resolved then
        return ("%s · not in the working tree · %s%s"):format(file, unresolved(s), left)
    end
    if s.whole and not s.resolved then
        return ("%s · %s · %s%s"):format(file, s.whole, unresolved(s), left)
    end
    if remaining == 0 and s.resolved then
        local done = tint(s.removed and "deleted" or resolved_as(s), "differMergeStaged")
        if s.left > 0 then
            return ("%s · %s%s"):format(file, done, left)
        end
        if not s.operation then
            return ("%s · %s · all conflicts resolved"):format(file, done)
        end
        local hint = require("differ.merge.continue").hint(s.keymaps)
        return ("%s · %s · all conflicts resolved · %s"):format(file, done, hint)
    end
    if remaining == 0 and s.orphans[1] then
        return ("%s · %s · %s%s"):format(file, incomplete(s.orphans[1]), unresolved(s), left)
    end
    if remaining == 0 then
        local state = M.unstaged() and "resolved before opening" or "all resolved"
        local hint = tint(settle_hint(s), "differMergeUnstaged")
        return ("%s · %s · %s%s"):format(file, state, hint, left)
    end
    local pos = active_pos()
    if not pos then
        return ("%s · %s%s"):format(file, plural(remaining, "conflict"), left)
    end
    return ("%s · conflict %d/%d%s"):format(file, pos, remaining, left)
end

-- winbar text for the merge windows: the result shows the conflict counter, an input
-- shows its side label. a `%!` expression reading the window it renders for
---@return string
function M.winbar()
    if not session then
        return ""
    end
    local win = vim.g.statusline_winid
    if win == session.result_win then
        return result_winbar(session)
    end
    local side = session.win_side[win]
    if side == "base" then
        return base_label()
    end
    return side and (session.labels[side] or side:upper()) or ""
end

-- common window dressing: real line numbers, no wrap chrome, cursorline, folds enabled but
-- left open (latent, like every other view); a `%!` winbar labels the pane. scroll-bound so
-- manual scrolling tracks loosely across columns (the files diverge, the result is the
-- spine); programmatic centring lifts the bind first (see without_scrollbind)
---@param win integer
local function dress(win)
    set_local(win, "number", true)
    set_local(win, "relativenumber", false)
    set_local(win, "wrap", false)
    set_local(win, "foldcolumn", "0")
    set_local(win, "foldenable", true)
    set_local(win, "signcolumn", "no")
    set_local(win, "cursorline", true)
    set_local(win, "scrollbind", true)
    set_local(win, "winbar", '%!v:lua.require("differ.merge").winbar()')
end

-- an empty pane that stands for a deleted or whole-file stage: one dim virtual line, no line
-- numbers. a second call replaces the line
---@param win integer
---@param buf integer
---@param text string
local function show_notice(win, buf, text)
    vim.api.nvim_buf_clear_namespace(buf, notice_ns, 0, -1)
    set_local(win, "number", false)
    set_local(win, "cursorline", false)
    set_local(win, "signcolumn", "no")
    vim.api.nvim_buf_set_extmark(buf, notice_ns, 0, 0, {
        virt_text = { { text, "differFiller" } },
        virt_text_pos = "overlay",
    })
end

-- (re)create the native folds for a window from its fold ranges, left open by default
-- (the structure stays so zM/zc collapse the unchanged regions on demand)
---@param win integer
---@param folds differ.FoldRange[]|nil
local function apply_folds(win, folds)
    if not vim.api.nvim_win_is_valid(win) then
        return
    end
    set_local(win, "foldmethod", "manual")
    set_local(win, "foldtext", FOLDTEXT_EXPR)
    set_local(win, "foldenable", true)
    vim.api.nvim_win_call(win, function()
        vim.cmd("silent! normal! zE") -- drop existing folds before rebuilding
        for _, f in ipairs(folds or {}) do
            if f.last > f.first then
                vim.cmd(("silent! %d,%dfold"):format(f.first, f.last))
            end
        end
        vim.cmd("silent! normal! zR") -- open by default; the structure stays for zc/za
    end)
end

-- every window option dress() and apply_folds set, back to its global value. nvim stores
-- a buffer's last window-local options and reapplies them when the buffer is next shown
---@param win integer
local function undress(win)
    vim.api.nvim_win_call(win, function()
        vim.cmd("silent! normal! zE")
        vim.cmd(
            "setlocal number< relativenumber< wrap< foldcolumn< foldenable< foldmethod<"
                .. " foldtext< signcolumn< cursorline< scrollbind< winbar<"
        )
    end)
end

-- the result buffer is the user's real file and outlives the session, so it has to be
-- handed back clean: no session paint, no session keymaps, no session hooks, no
-- session window options
---@param s differ.MergeSession
local function release_result(s)
    if
        vim.api.nvim_win_is_valid(s.result_win)
        and vim.api.nvim_win_get_buf(s.result_win) == s.result_buf
    then
        undress(s.result_win)
    end
    if vim.api.nvim_buf_is_valid(s.result_buf) then
        vim.b[s.result_buf].disable_autoformat = s.saved_autoformat -- give autoformat back
        if s.saved_markdown_render then
            set_markdown_render(s.result_buf, true) -- re-render markdown if it was on
        end
        vim.diagnostic.enable(s.saved_diagnostics, { bufnr = s.result_buf })
        for _, ns in ipairs({ merge_ns, flash_ns, anchor_ns }) do
            vim.api.nvim_buf_clear_namespace(s.result_buf, ns, 0, -1)
        end
        keymap.release(s.result_buf, s.held_keys)
        if s.aug then
            vim.api.nvim_clear_autocmds({ group = s.aug, buffer = s.result_buf })
        end
    end
    -- drop the diagnostics hook; the producers re-lint the now-resolved file on their own
    if s.diag_aug then
        pcall(vim.api.nvim_del_augroup_by_id, s.diag_aug)
        s.diag_aug = nil
    end
end

-- end the session when a picker or :edit swaps `buf` out of `win`, carrying the file out.
-- the result's unsaved edits stay behind in a hidden buffer, so say so
---@param s differ.MergeSession
---@param win integer
---@param buf integer
local function guard(s, win, buf)
    require("differ.git").guard(win, buf, {
        group = assert(s.aug),
        on_away = function(foreign)
            if session ~= s then
                return
            end
            local result = s.result_buf -- a scratch one is wiped once swapped out
            local unsaved = vim.api.nvim_buf_is_valid(result)
                and vim.bo[result].buftype == ""
                and vim.bo[result].modified
            require("differ.git").navigate_away(foreign, nil, s.session_tab)
            if unsaved then
                notify(("%s has unsaved merge edits"):format(s.path), vim.log.levels.WARN)
            end
        end,
    })
end

-- read back what git wrote to the result's file while the session held it. a buffer with
-- unsaved edits gets nvim's changed-on-disk prompt
---@param s differ.MergeSession
local function reload_result(s)
    if vim.api.nvim_buf_is_valid(s.result_buf) then
        vim.cmd.checktime(s.result_buf)
    end
end

-- end the session: drop the tab + buffers and return to the invoking tab
function M.close()
    if not session then
        return
    end
    local s = session
    session = nil
    restore_timeout() -- net in case the tab teardown didn't fire BufLeave on the result buf
    release_result(s)
    reload_result(s)
    if s.aug then
        pcall(vim.api.nvim_del_augroup_by_id, s.aug)
    end
    if s.watcher then
        s.watcher:stop()
    end
    for _, buf in ipairs(s.bufs) do
        if vim.api.nvim_buf_is_valid(buf) then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
    end
    tab_util.close_session(s.session_tab)
    if vim.api.nvim_tabpage_is_valid(s.return_tab) then
        vim.api.nvim_set_current_tabpage(s.return_tab)
    end
end

-- g?: a floating keymap cheatsheet, mirroring the diff view's. rows read the session's
-- resolved keymaps so a configured lhs shows correctly; an input pane lists only its keys
local function show_help()
    if not session then
        return
    end
    local km = session.keymaps
    local settled = session.operation and "stages" or "marks resolved"
    local help = require("differ.ui.help")
    local fmt, row = help.fmt, help.row
    local rows = { row(km.next_conflict, km.prev_conflict, "%s conflict", "next", "previous") }
    local deleted = session.deleted
    local in_result = vim.api.nvim_get_current_buf() == session.result_buf and not session.removed
    if in_result and deleted == "both" then
        vim.list_extend(rows, {
            { fmt(km.choose_ours), "delete the file" },
            { fmt(km.choose_theirs), "delete the file" },
        })
    elseif in_result and deleted then
        vim.list_extend(rows, {
            { fmt(km.choose_ours), deleted == "ours" and "delete the file" or "keep the file" },
            { fmt(km.choose_theirs), deleted == "theirs" and "delete the file" or "keep the file" },
        })
    elseif in_result and session.gone then
        vim.list_extend(rows, {
            { fmt(km.choose_ours), "take ours" },
            { fmt(km.choose_theirs), "take theirs" },
            { fmt(km.choose_base), "take base" },
            { fmt(km.choose_all), "write it with conflict markers" },
            { fmt(km.choose_none), "delete the file" },
        })
    elseif in_result and session.whole then
        vim.list_extend(rows, {
            { fmt(km.choose_ours), "take ours" },
            { fmt(km.choose_theirs), "take theirs" },
        })
    elseif in_result then
        vim.list_extend(rows, {
            row(km.next_marker, km.prev_marker, "%s marker line", "next", "previous"),
            { fmt(km.choose_ours), "take ours" },
            { fmt(km.choose_theirs), "take theirs" },
            { fmt(km.choose_base), "take base" },
            { fmt(km.choose_all), "take both (ours then theirs)" },
            { fmt(km.choose_none), "drop the conflict" },
        })
    end
    vim.list_extend(rows, {
        row(
            km.next_file,
            km.prev_file,
            "%s file (" .. settled .. " when no conflicts remain)",
            "next",
            "previous"
        ),
        { fmt(km.commit), "continue once resolved, else skip or abort" },
        { ":Differ close", "close the merge tool" },
        { fmt(km.help), "this help" },
    })
    -- dismiss on the configured help key too, not just the hardcoded q/<Esc>
    local dismiss = { "q", "<Esc>" }
    vim.list_extend(dismiss, type(km.help) == "table" and km.help or { km.help })
    help.show(help.lines(rows), { title = " Differ: merge ", dismiss = dismiss })
end

-- the input pane labels, named by the first conflict's markers. a file with a side missing
-- or taken whole has none: HEAD is ours under every operation, and theirs is named from
-- git's state
---@param model differ.MergeModel
---@return table<string, string>
local function side_labels(model)
    local first = model.regions[1]
    local labels = { ours = "OURS (HEAD)", base = "BASE", theirs = "THEIRS", result = "RESULT" }
    if first then
        labels.ours = ("OURS (%s)"):format(first.label_ours or "HEAD")
        labels.theirs = ("THEIRS (%s)"):format(first.label_theirs or "MERGE_HEAD")
    else
        local theirs = require("differ.git").operation_theirs(model.root)
        if theirs then
            labels.theirs = ("THEIRS (%s)"):format(theirs)
        end
    end
    if model.deleted == "both" then
        labels.ours = labels.ours .. " · deleted"
        labels.theirs = labels.theirs .. " · deleted"
    elseif model.deleted and model.no_ancestor then
        local added = "ours"
        if model.deleted == "ours" then
            added = "theirs"
        end
        labels[added] = labels[added] .. " · added"
    elseif model.deleted then
        labels[model.deleted] = labels[model.deleted] .. " · deleted"
    end
    return labels
end

-- git add the marker-free result. only the file's first stage reports progress; with no
-- operation the first one unstages it again and later edits stay in the worktree
local function stage_result()
    local s = assert(session)
    if s.resolved and not s.operation then
        s.pending = false
        return
    end
    -- a failed add has already notified; the file stays conflicted so a later settle retries
    if not require("differ.git").stage(s.root, s.path) then
        return
    end
    s.pending = false
    if not s.resolved then
        merge_files.mark_resolved(s)
    end
end

-- a bare ======= or ||||||| can be content (a setext underline). when every marker left is
-- one, ask; on yes the conflicts holding them retire and their text reads as content
---@param s differ.MergeSession
---@return boolean staged_as_content
local function confirm_content(s)
    local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
    for _, lnum in ipairs(s.orphans) do
        local ch = lines[lnum]:sub(1, 1)
        if ch ~= "=" and ch ~= "|" then
            return false
        end
    end
    local verb = s.operation and "Stage" or "Keep"
    local prompt = ("Line %d looks like a conflict marker. %s it as content?"):format(
        s.orphans[1],
        verb
    )
    if #s.orphans > 1 then
        prompt = ("Lines %s look like conflict markers. %s them as content?"):format(
            table.concat(s.orphans, ", "),
            verb
        )
    end
    local tick = vim.api.nvim_buf_get_changedtick(s.result_buf)
    local yes = vim.fn.confirm(prompt, "&Yes\n&No", 2) == 1
    -- confirm runs scheduled callbacks while it blocks: the session or buffer can move
    local unmoved = session == s and vim.api.nvim_buf_get_changedtick(s.result_buf) == tick
    if not (yes and unmoved) then
        return false
    end
    for _, lnum in ipairs(s.orphans) do
        s.content_markers[lines[lnum]] = true
        local c = conflict_on(s, lnum)
        for _, a in ipairs(c and spans(s) or {}) do
            if a.index == c.index then
                vim.api.nvim_buf_del_extmark(s.result_buf, anchor_ns, a.id)
            end
        end
    end
    repaint_result()
    return true
end

-- stage the saved result once no markers remain, asking first about marker-shaped lines
---@param s differ.MergeSession
local function resolve_written(s)
    if #s.regions > 0 then
        return
    end
    -- a reformatted marker loses its region, so guard on the raw buffer, not the count
    if conflict.reformatted(vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)) then
        return
    end
    local orphan = s.orphans[1]
    if orphan and not confirm_content(s) then
        if session == s then
            notify(incomplete(orphan) .. "; not " .. resolved_as(s), vim.log.levels.WARN)
        end
        return
    end
    stage_result()
end

-- BufWritePost on the result: repaint so a hand-edit's regions stay current. a write never
-- stages; settling does
local function on_write()
    local s = session
    if not s then
        return
    end
    s.written = true
    s.pending = true
    repaint_result()
    if s.autoformat_warned then
        return
    end
    -- a format-on-save that didn't honour disable_autoformat reflows the markers
    if conflict.reformatted(vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)) then
        s.autoformat_warned = true
        notify(
            ("a formatter changed the conflict markers on save; not %s. "):format(resolved_as(s))
                .. "your format_on_save ignores vim.b.disable_autoformat",
            vim.log.levels.WARN
        )
    end
end

-- the open result's path when it has no markers and neither the session nor the user has
-- written or changed it (rerere, checkout --ours, a hand edit before opening)
---@return string|nil
function M.unstaged()
    local s = session
    if not s or s.resolved or s.written or s.deleted or s.whole or #s.regions > 0 then
        return nil
    end
    if vim.bo[s.result_buf].modified then
        return nil
    end
    return s.path
end

-- stage the open result, for a take that writes it
function M.resolve_written()
    if session then
        resolve_written(session)
    end
end

-- the open result's path when it is saved marker-free but not staged, as a close leaves it
---@return string|nil
function M.unsettled()
    local s = session
    if not s or s.deleted or s.whole or #s.regions > 0 or s.orphans[1] then
        return nil
    end
    if vim.bo[s.result_buf].modified then
        return nil
    end
    if conflict.reformatted(vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)) then
        return nil
    end
    if s.pending and (s.operation or not s.resolved) then
        return s.path
    end
    return M.unstaged()
end

-- save the result and stage it once marker-free. false holds the session on this file:
-- the save failed, or the result stays unstaged
---@return boolean
local function settle_result()
    local s = assert(session)
    -- on_write warns about a reformatting formatter once; a later refusal has to say why
    local warned = s.autoformat_warned
    local unwritten = M.unstaged()
    -- an untouched modify/delete or whole file waits for a take; stepping past isn't one
    if (s.deleted or s.whole) and not s.resolved and not vim.bo[s.result_buf].modified then
        return true
    end
    if vim.bo[s.result_buf].modified then
        local ok, err = pcall(vim.api.nvim_buf_call, s.result_buf, function()
            vim.cmd("silent update")
        end)
        if not ok then
            notify(tostring(err), vim.log.levels.ERROR)
            return false
        end
    end
    if s.pending or unwritten then
        resolve_written(s)
    end
    if #s.regions > 0 or s.resolved then
        return true
    end
    if not s.written and not unwritten then
        return true
    end
    local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
    if warned and conflict.reformatted(lines) then
        notify(
            ("%s isn't %s: a formatter changed its conflict markers"):format(s.path, resolved_as(s)),
            vim.log.levels.WARN
        )
    end
    return false
end

-- the keys an input pane carries; also bound on the scratch buffer a delete leaves behind
---@param buf integer
local function bind_pane(buf)
    local km = assert(session).keymaps
    bind(buf, km.next_conflict, function()
        goto_conflict("next")
    end, "differ: next conflict")
    bind(buf, km.prev_conflict, function()
        goto_conflict("prev")
    end, "differ: previous conflict")
    bind(buf, km.next_file, function()
        merge_files.step("next")
    end, "differ: next conflicted file")
    bind(buf, km.prev_file, function()
        merge_files.step("prev")
    end, "differ: previous conflicted file")
    bind(buf, km.commit, function()
        require("differ.merge.continue").pick_resolved()
    end, "differ: continue, skip or abort the operation")
    bind(buf, km.help, show_help, "differ: keymap help")
end

-- the result notice for a text file missing from the worktree, naming what each key does
---@param model differ.MergeModel
---@return string
local function gone_notice(model)
    local lead = "not in the working tree: "
    if model.deleted == "theirs" then
        return lead .. "take ours to keep it or theirs to delete it"
    end
    if model.deleted == "ours" then
        return lead .. "take theirs to keep it or ours to delete it"
    end
    return lead .. "take a side, both for conflict markers, none to delete"
end

-- lay out the render in a fresh session tab and wire navigation
---@param root string
---@param relpath string
---@param model differ.MergeModel
---@param layout "default"|"diff4"
---@param files string[]
local function lay_out(root, relpath, model, layout, files)
    local git = require("differ.git")
    local conflicted, conflicts_err = git.conflicted(root)
    if not conflicted then
        return git.report_conflicts_err(conflicts_err)
    end
    if session then -- re-open over a live session
        M.close()
    end
    -- the four slabs are told apart by colour alone, so the groups have to exist even
    -- when the user never called setup()
    require("differ.ui.highlights").ensure()
    local result = require("differ.render.merge").render(model, { layout = layout })

    local return_tab, session_tab = tab_util.open_session()

    -- result spans the bottom; inputs share the top row left-to-right
    local top = vim.api.nvim_get_current_win()
    vim.cmd("botright split")
    local result_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(top)

    local abs = root .. "/" .. relpath
    local bufs, result_buf = {}, nil -- bufs: the scratch buffers (deleted on close)
    local result_col -- the result render column (for its fold ranges)
    local inputs = {} -- { side, win, regions, folds }
    local input_wins = {}
    for i, col in ipairs(result.columns) do
        if i == result.result_index and model.whole then
            -- never the real file: a write from nvim can change a binary's bytes, and :edit
            -- follows a symlink to its target
            result_buf = make_buffer("result", relpath, {})
            -- acwrite, so a :w reaches the session's BufWriteCmd rather than failing on the buftype
            vim.bo[result_buf].buftype = "acwrite"
            vim.bo[result_buf].modified = false -- or stepping off would save it
            bufs[#bufs + 1] = result_buf
            vim.api.nvim_win_set_buf(result_win, result_buf)
            result_col = col
        elseif i == result.result_index then
            -- the result is the REAL worktree file: editable, native syntax/undo/LSP, and
            -- :w writes it for real; settling stages it once it's marker-free
            vim.api.nvim_win_call(result_win, function()
                vim.cmd.edit(vim.fn.fnameescape(abs))
            end)
            result_buf = vim.api.nvim_win_get_buf(result_win)
            result_col = col
        else
            local buf = make_buffer(col.side, relpath, col.lines)
            bufs[#bufs + 1] = buf
            local win
            if #input_wins == 0 then
                win = top
            else
                vim.api.nvim_set_current_win(input_wins[#input_wins])
                vim.cmd("rightbelow vsplit")
                win = vim.api.nvim_get_current_win()
            end
            input_wins[#input_wins + 1] = win
            vim.api.nvim_win_set_buf(win, buf)
            inputs[#inputs + 1] =
                { side = col.side, win = win, regions = col.regions, folds = col.folds }
        end
    end

    -- the render layer always yields a result column; assert so the buf type narrows
    -- (and a broken render fails loudly here rather than nil-derefing later)
    assert(result_buf, "merge: render produced no result column")

    local win_side = { [result_win] = "result" }
    for _, win in ipairs(input_wins) do
        dress(win)
        set_local(win, "signcolumn", "yes:1") -- room for the ▌ slab sign
    end
    for _, inp in ipairs(inputs) do
        local buf = vim.api.nvim_win_get_buf(inp.win)
        local absent = merge_deleted.absent(model.deleted, model.no_ancestor, inp.side)
        if absent then
            show_notice(inp.win, buf, absent)
        elseif model.whole and not model.gone and model.whole.sides[inp.side] then
            show_notice(inp.win, buf, whole.describe(model.whole.sides[inp.side]))
        end
    end
    dress(result_win)
    if model.gone then
        show_notice(result_win, result_buf, gone_notice(model))
    elseif model.deleted == "both" then
        show_notice(result_win, result_buf, "deleted by both: take ours or theirs to delete it")
    elseif model.whole then
        show_notice(result_win, result_buf, whole.noun(model.whole.kind) .. ": take ours or theirs")
    end

    -- nav + take-this resolution live on the result buffer (the working surface), from
    -- the configurable merge keymaps
    local km = require("differ").get_config().keymaps.merge --[[@as differ.KeymapSet]]

    local held = {} -- the maps bound below, so close hands back exactly these
    local file_index
    for i, f in ipairs(files) do
        if f == relpath then
            file_index = i
        end
    end
    session = {
        root = root,
        path = relpath,
        regions = model.regions,
        orphans = model.orphans,
        content_markers = model.content_markers,
        conflicts = {},
        strays = {},
        slabs = {},
        marker_size = model.marker_size,
        anchors = {},
        base_slabs = {},
        total = #model.conflicts,
        restored = {},
        active_index = nil,
        labels = side_labels(model),
        no_ancestor = model.no_ancestor or false,
        deleted = model.deleted,
        whole = model.whole and model.whole.kind,
        gone = model.gone,
        layout = layout,
        files = files,
        file_index = assert(file_index, "merge: " .. relpath .. " is not in the file list"),
        left = #conflicted,
        resolved = false,
        written = false,
        head = git.head_sha(root),
        operation = git.operation(root),
        result_win = result_win,
        result_buf = result_buf,
        bufs = bufs,
        inputs = inputs,
        win_side = win_side,
        return_tab = return_tab,
        session_tab = session_tab,
        keymaps = km, -- for the g? cheatsheet
        held_keys = held,
        diag_aug = suppress_diagnostics(result_buf), -- the markers aren't valid source
        saved_markdown_render = quiet_markdown_render(result_buf), -- don't conceal the markers
        saved_diagnostics = vim.diagnostic.is_enabled({ bufnr = result_buf }),
    }
    for _, c in ipairs(model.conflicts) do
        place_anchor(session, c.result_start, c.result_end, c.index)
        session.slabs[c.index] =
            { ours = strip_cr(c.ours) or {}, theirs = strip_cr(c.theirs) or {} }
    end
    -- recovered base slabs by original conflict index: the default conflictStyle leaves no
    -- base in the live result parse, so take-base looks the slab up here (nil where the
    -- re-merge couldn't recover one, which take-base reports as no base version)
    for _, c in ipairs(model.conflicts) do
        session.base_slabs[c.index] = strip_cr(c.base)
    end

    -- paint the panes + lay down the (latent) folds
    for _, inp in ipairs(inputs) do
        win_side[inp.win] = inp.side
        paint_input(vim.api.nvim_win_get_buf(inp.win), inp.side, inp.regions)
        apply_folds(inp.win, inp.folds)
    end
    apply_folds(result_win, result_col and result_col.folds)
    repaint_result()

    -- the result is the real file, so a format-on-save would run on :w and choke on (or
    -- mangle) the conflict markers. set conform's buffer-local opt-out for the session,
    -- restored on close; honoured by any format_on_save gate that checks the flag
    session.saved_autoformat = vim.b[result_buf].disable_autoformat
    vim.b[result_buf].disable_autoformat = true
    -- the reset alone leaves a renderer registered after the hook with a stale cache: the
    -- nested empty DiagnosticChanged reaches it before the outer one
    vim.diagnostic.enable(false, { bufnr = result_buf })
    local function rb(action, fn, desc)
        vim.list_extend(held, keymap.hold(result_buf, km[action], fn, desc))
    end
    rb("next_conflict", function()
        goto_conflict("next")
    end, "differ: next conflict")
    rb("prev_conflict", function()
        goto_conflict("prev")
    end, "differ: previous conflict")
    rb("next_marker", function()
        goto_marker("next")
    end, "differ: next conflict marker")
    rb("prev_marker", function()
        goto_marker("prev")
    end, "differ: previous conflict marker")
    rb("choose_ours", function()
        resolve_choice("ours")
    end, "differ: take ours")
    rb("choose_theirs", function()
        resolve_choice("theirs")
    end, "differ: take theirs")
    rb("choose_base", function()
        resolve_choice("base")
    end, "differ: take base")
    rb("choose_all", function()
        resolve_choice("both")
    end, "differ: take both")
    rb("choose_none", function()
        resolve_choice("none")
    end, "differ: drop the conflict")
    rb("next_file", function()
        merge_files.step("next")
    end, "differ: next conflicted file")
    rb("prev_file", function()
        merge_files.step("prev")
    end, "differ: previous conflicted file")
    rb("commit", function()
        require("differ.merge.continue").pick_resolved()
    end, "differ: continue, skip or abort the operation")
    rb("help", show_help, "differ: keymap help")
    -- the input panes are scratch buffers deleted on close, so these need no unbind
    for _, buf in ipairs(bufs) do
        bind_pane(buf)
    end
    -- no close key here: the result buffer is the real file and stays editable, so q is
    -- left to native macro recording. `:Differ close` ends the session

    local aug = vim.api.nvim_create_augroup("differ.merge." .. result_buf, { clear = true })
    session.aug = aug
    guard(session, result_win, result_buf)
    for _, inp in ipairs(inputs) do
        guard(session, inp.win, vim.api.nvim_win_get_buf(inp.win))
    end
    -- a stage, lazygit or a --continue run outside the session changes the index or HEAD
    local git_dir = git.git_dir(root)
    if git_dir then
        local this = session
        session.watcher = require("differ.git.watch").new({
            git_dir = git_dir,
            on_change = function()
                merge_files.on_git_change(this)
            end,
        })
    end
    vim.api.nvim_create_autocmd("BufWritePost", {
        buffer = result_buf,
        group = aug,
        callback = on_write,
    })
    if model.whole then
        local msg = ("%s is a %s: nothing to write"):format(relpath, whole.noun(model.whole.kind))
        if model.deleted == "both" then
            msg = relpath .. " was deleted by both: nothing to write"
        elseif model.gone then
            msg = relpath .. " isn't in the working tree: nothing to write"
        end
        vim.api.nvim_create_autocmd("BufWriteCmd", {
            buffer = result_buf,
            group = aug,
            callback = function()
                notify(msg)
            end,
        })
    end
    -- keep the active-conflict emphasis tracking the cursor
    vim.api.nvim_create_autocmd("CursorMoved", {
        buffer = result_buf,
        group = aug,
        callback = on_cursor_moved,
    })
    -- widen the mapping timeout while focused in the result buffer so the multi-key
    -- conflict chords land at any pace, not just under a short global timeoutlen
    vim.api.nvim_create_autocmd("BufEnter", {
        buffer = result_buf,
        group = aug,
        callback = function()
            if session then -- never touch the global option outside a live session
                bump_timeout()
            end
        end,
    })
    vim.api.nvim_create_autocmd("BufLeave", {
        buffer = result_buf,
        group = aug,
        callback = restore_timeout,
    })
    -- the session dies with its window: :tabclose on the merge tab, or a :q on the result
    -- window, would otherwise leave a live session aimed at a dead window. deferred because
    -- the tab is still collapsing when the event fires, and close moves tabs itself; tied to
    -- this exact session so a close (or a new session) before the tick cancels it
    local function teardown()
        local this = session
        if not this then
            return
        end
        vim.schedule(function()
            if session == this then
                M.close()
            end
        end)
    end
    vim.api.nvim_create_autocmd("WinClosed", {
        pattern = tostring(result_win),
        group = aug,
        callback = teardown,
    })
    -- TabClosed reports shifting tab numbers, not handles, so the callback checks the
    -- session tab's validity rather than trying to match the one that closed
    vim.api.nvim_create_autocmd("TabClosed", {
        group = aug,
        callback = function()
            if not vim.api.nvim_tabpage_is_valid(session_tab) then
                teardown()
            end
        end,
    })
    -- a hand-edit shifts the marker lines: re-parse + repaint so the regions, colour, and
    -- nav stay aligned to the live buffer (not just on splice/:w). InsertLeave covers a run
    -- of insert-mode edits that TextChanged doesn't fire per-keystroke for
    vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave" }, {
        buffer = result_buf,
        group = aug,
        callback = function()
            if session then
                repaint_result()
            end
        end,
    })

    -- land in the result on the first conflict, else the first orphan marker;
    -- on_cursor_moved centres the inputs on it
    vim.api.nvim_set_current_win(result_win)
    local land = session.conflicts[1] and session.conflicts[1].stop or session.strays[1]
    if land then
        vim.api.nvim_win_set_cursor(result_win, { land, 0 })
    end
    vim.cmd("normal! zz")
    on_cursor_moved()
    if M.unstaged() then
        notify(
            ("%s has no conflicts left (rerere or a change outside differ): check it, then %s"):format(
                relpath,
                settle_hint(session)
            )
        )
    end
end

-- before :Differ continue runs git: save and stage the open result. false when the save
-- failed or a marker-free result stays unstaged
---@return boolean
function M.settle()
    if not session then
        return true
    end
    return settle_result()
end

-- once differ's own continue, skip or abort ends: open the first conflict it stopped on,
-- else close the session when the operation is over or HEAD moved past its file (the
-- worktree panel takes its place mid-operation), else keep it, e.g. after a commit hook
-- refused the resolution
---@param root string
function M.after_operation(root)
    local git = require("differ.git")
    local s = session
    local operation = git.operation(root)
    local moved = false
    if s then
        local head = git.head_sha(root)
        moved = head ~= s.head
        s.head, s.operation = head, operation
        reload_result(s)
    end
    if not operation then
        return M.close()
    end
    local conflicted, err = git.conflicted(root)
    if not conflicted then
        return git.report_conflicts_err(err)
    end
    if #conflicted == 0 then
        if moved then
            M.close()
            git.panel({ root = root, open_first = true, supersede = true })
        end
        return
    end
    for _, relpath in ipairs(conflicted) do
        local model = merge_files.build_or_warn(root, relpath)
        if model then
            local layout = s and s.layout or require("differ").get_config().merge.layout
            return lay_out(root, relpath, model, layout or "default", conflicted)
        end
    end
    M.close()
end

-- resolve root + the target relpath, then build + open. with no path the current file is
-- used when it's conflicted, else the sole conflicted file, else a picker over them. an
-- explicit opts.layout wins over the configured merge.layout
---@param opts { path?: string, layout?: "default"|"diff4" }|nil
function M.open(opts)
    opts = opts or {}
    local git = require("differ.git")

    local root = git.target_root_or_warn()
    if not root then
        return
    end

    local conflicted, err = git.conflicted(root)
    if not conflicted then
        return git.report_conflicts_err(err)
    end
    if #conflicted == 0 then
        return notify("no conflicted files to resolve")
    end

    local merge_cfg = require("differ").get_config().merge or {}
    local layout = opts.layout or merge_cfg.layout or "default"

    local function go(relpath)
        local model = merge_files.build_or_warn(root, relpath)
        if model then
            lay_out(root, relpath, model, layout, conflicted)
        end
    end

    if opts.path and opts.path ~= "" then
        -- :p ends a directory in a slash, and a submodule is checked out as one
        local full = vim.fn.fnamemodify(opts.path, ":p"):gsub("/$", "")
        -- the directory only: git lists a conflicted symlink by its own path, not its target
        local abs = vim.fn.resolve(vim.fn.fnamemodify(full, ":h"))
            .. "/"
            .. vim.fn.fnamemodify(full, ":t")
        local rel = (abs:sub(1, #root + 1) == root .. "/") and abs:sub(#root + 2) or opts.path
        if not vim.tbl_contains(conflicted, rel) then
            return notify(("%s is not conflicted"):format(opts.path), vim.log.levels.WARN)
        end
        return go(rel)
    end

    -- no explicit path: prefer the current file when it's one of the conflicted
    local rel
    local file = vim.api.nvim_buf_get_name(0)
    if file ~= "" then
        local resolved = vim.fn.resolve(file)
        if resolved:sub(1, #root + 1) == root .. "/" then
            rel = resolved:sub(#root + 2)
        end
    end
    if rel and vim.tbl_contains(conflicted, rel) then
        return go(rel)
    end
    if #conflicted == 1 then
        return go(conflicted[1])
    end
    vim.ui.select(conflicted, { prompt = "Resolve conflict in:" }, function(choice)
        if choice then
            go(choice)
        end
    end)
end

-- for merge/files.lua and merge/deleted.lua
M._live_session, M._lay_out, M._bind_pane = live_session, lay_out, bind_pane
M._make_buffer, M._release_result = make_buffer, release_result
M._dress, M._show_notice, M._guard = dress, show_notice, guard

return M
