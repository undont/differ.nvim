-- the commit details float: the full header, the whole message and a stat of every
-- changed file. `build` is pure; `open` needs the nvim API

local text = require("differ.util.text")

local M = {}

local WIDTH = 100 -- text columns, fewer when the editor is narrower
local MAX_HEIGHT = 0.8 -- of the editor's height, border included
local BORDER = 2 -- both sides

local HEADING = "differHistoryHeading"
local DIM = "differPanelHelp"

-- file-row status letter colours (mirrors the file panel's palette)
---@type table<string, string>
M.STATUS_HL = {
    A = "differPanelAdd",
    M = "differPanelModify",
    D = "differPanelDelete",
    R = "differPanelRename",
    C = "differPanelRename",
    T = "differPanelModify",
}

---@alias differ.history.Segment { [1]: string, [2]: string|nil } -- text, highlight group

---@class differ.history.Row
---@field [integer] differ.history.Segment
---@field hl? string -- a group under the segments' own, over the whole row

---@class differ.history.Span
---@field row integer     -- 0-based
---@field col integer     -- byte columns
---@field end_col integer
---@field hl string

---@class differ.history.BuildOpts
---@field width fun(s: string): integer -- display width
---@field max integer                   -- the widest row that doesn't wrap

-- a rename in `git show --stat`'s form: the directories both paths share stay outside
-- the braces, "src/{a => b}/init.lua"
---@param old string
---@param new string
---@return string
local function rename_label(old, new)
    local prefix = 0
    for i = 1, math.min(#old, #new) do
        if old:byte(i) ~= new:byte(i) then
            break
        end
        if old:sub(i, i) == "/" then
            prefix = i
        end
    end
    -- the suffix may share the prefix's closing slash: "a/b/c => a/c" is "a/{b => }/c"
    local limit = math.min(#old, #new) - math.max(prefix - 1, 0)
    local suffix = 0
    for i = 1, limit do
        if old:byte(-i) ~= new:byte(-i) then
            break
        end
        if old:sub(-i, -i) == "/" then
            suffix = i
        end
    end
    if prefix + suffix == 0 then
        return old .. " => " .. new
    end
    return ("%s{%s => %s}%s"):format(
        old:sub(1, prefix),
        old:sub(prefix + 1, #old - suffix),
        new:sub(prefix + 1, #new - suffix),
        old:sub(#old - suffix + 1)
    )
end

---@param entry differ.FileEntry
---@return string
local function path_label(entry)
    local label = entry.path
    if entry.previous_path then
        label = rename_label(entry.previous_path, entry.path)
    end
    return (label:gsub("\n", "\\n"))
end

---@param add integer
---@param del integer
---@return differ.history.Segment, differ.history.Segment, differ.history.Segment
local function counts(add, del)
    return { "+" .. add, "differPanelCountAdd" }, { " " }, { "-" .. del, "differPanelCountDelete" }
end

-- the stat rows: the totals, then one per file with the counts in a column. a path too
-- long for its row to fit `max` columns doesn't widen the column
---@param files differ.FileEntry[]
---@param width fun(s: string): integer
---@param max integer
---@return differ.history.Row[]
local function stat_rows(files, width, max)
    local cells, path_width = {}, 0
    local add, del = 0, 0
    for i, entry in ipairs(files) do
        local label = path_label(entry)
        local cell = { label = label, width = width(label) }
        cells[i] = cell
        local rest = #(" %s   +%d -%d"):format(entry.status, entry.additions, entry.deletions)
        if cell.width + rest <= max then
            path_width = math.max(path_width, cell.width)
        end
        add, del = add + entry.additions, del + entry.deletions
    end

    local rows = {
        { hl = HEADING, { text.plural(#files, "file") .. " changed, " }, counts(add, del) },
    }
    for i, entry in ipairs(files) do
        local cell = cells[i]
        local gap = math.max(path_width - cell.width, 0) + 2
        rows[#rows + 1] = {
            { entry.status, M.STATUS_HL[entry.status] or "differPanelModify" },
            { " " .. cell.label .. (" "):rep(gap) },
            counts(entry.additions, entry.deletions),
        }
    end
    return rows
end

---@param commit differ.git.Commit
---@param details differ.git.CommitDetails|nil
---@return differ.history.Row[]
local function header_rows(commit, details)
    local rows = {}
    if details then
        rows[1] = {
            { details.author, "differHistoryAuthor" },
            { (" <%s>"):format(details.email), DIM },
        }
        rows[2] = { { details.date, DIM } }
    else
        rows[1] = { { commit.author, "differHistoryAuthor" } }
    end
    rows[#rows + 1] = { { commit.sha, DIM } }
    if details and #details.parents > 1 then
        rows[#rows + 1] = { { "Merge: " .. table.concat(details.parents, " "), DIM } }
    end
    if commit.refs ~= "" then
        rows[#rows + 1] = { { commit.refs, "differHistoryRef" } }
    end
    return rows
end

-- the subject is the message's first paragraph, as git reads it. the body is verbatim
-- but for the blank lines around it
---@param message string
---@return differ.history.Row[] subject, differ.history.Row[] body
local function message_rows(message)
    local lines = text.to_lines(message)
    local function blank(i)
        return not lines[i]:find("%S")
    end
    local i, last = 1, #lines
    while last > 0 and blank(last) do
        last = last - 1
    end
    while i <= last and blank(i) do
        i = i + 1
    end
    local subject, body = {}, {}
    while i <= last and not blank(i) do
        subject[#subject + 1] = { hl = HEADING, { lines[i] } }
        i = i + 1
    end
    while i <= last and blank(i) do
        i = i + 1
    end
    for j = i, last do
        body[#body + 1] = lines[j] ~= "" and { { lines[j] } } or {}
    end
    return subject, body
end

-- the float's lines and highlights. without `details` it shows what the log list holds
---@param commit differ.git.Commit
---@param details differ.git.CommitDetails|nil
---@param files differ.FileEntry[]
---@param opts differ.history.BuildOpts
---@return string[] lines, differ.history.Span[] spans
function M.build(commit, details, files, opts)
    local subject, body = message_rows(details and details.message or commit.subject)
    local stat = #files > 0 and stat_rows(files, opts.width, opts.max) or {}
    local rows = {} ---@type differ.history.Row[]
    for _, block in ipairs({ subject, header_rows(commit, details), body, stat }) do
        if #rows > 0 and #block > 0 then
            rows[#rows + 1] = {}
        end
        for _, row in ipairs(block) do
            rows[#rows + 1] = row
        end
    end

    local lines, spans = {}, {}
    for i, row in ipairs(rows) do
        local line = #row > 0 and " " or ""
        local first = #spans + 1
        for _, segment in ipairs(row) do
            local col = #line
            line = line .. segment[1]
            if segment[2] then
                spans[#spans + 1] = { row = i - 1, col = col, end_col = #line, hl = segment[2] }
            end
        end
        if row.hl then
            -- of two marks on the same text, the later one's colour shows
            table.insert(spans, first, { row = i - 1, col = 1, end_col = #line, hl = row.hl })
        end
        lines[i] = line
    end
    return lines, spans
end

---@param lines string[]
---@param spans differ.history.Span[]
---@return integer
local function create_buf(lines, spans)
    local ns = vim.api.nvim_create_namespace("differ.history.details")
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    for _, s in ipairs(spans) do
        vim.api.nvim_buf_set_extmark(
            buf,
            ns,
            s.row,
            s.col,
            { end_col = s.end_col, hl_group = s.hl }
        )
    end
    vim.bo[buf].modifiable = false
    vim.bo[buf].bufhidden = "wipe"
    return buf
end

---@param win integer
local function wrap_text(win)
    local set_wo = require("differ.util.win").set_local
    set_wo(win, "wrap", true)
    set_wo(win, "linebreak", true)
    set_wo(win, "breakindent", true)
    set_wo(win, "showbreak", "NONE")
    set_wo(win, "smoothscroll", true) -- a line can be taller than the float
    set_wo(win, "foldenable", false)
end

-- the float's text width and the most text rows it may take at this editor size
---@return integer width, integer max_height
local function area()
    local rows = vim.o.lines - vim.o.cmdheight
    local outer_height = math.min(math.floor(vim.o.lines * MAX_HEIGHT), rows)
    return math.max(math.min(WIDTH, vim.o.columns - BORDER), 1), math.max(outer_height - BORDER, 1)
end

-- " cursor line/total lines ", or "" when the whole text is visible
---@param win integer
---@return string
local function position(win)
    if vim.api.nvim_win_text_height(win, {}).all <= vim.api.nvim_win_get_height(win) then
        return ""
    end
    local total = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win))
    return (" %d/%d "):format(vim.api.nvim_win_get_cursor(win)[1], total)
end

---@param win integer
local function show_position(win)
    vim.api.nvim_win_set_config(win, { footer = position(win), footer_pos = "right" })
end

-- size the float for the editor, as tall as its text up to the cap, and centre it above
-- the cmdline
---@param win integer
local function fit(win)
    local width, max_height = area()
    vim.api.nvim_win_set_width(win, width) -- the wrapped height depends on it
    local height = math.min(vim.api.nvim_win_text_height(win, {}).all, max_height)
    local rows = vim.o.lines - vim.o.cmdheight
    vim.api.nvim_win_set_config(win, {
        relative = "editor",
        width = width,
        height = height,
        row = math.max(math.floor((rows - height - BORDER) / 2), 0),
        col = math.max(math.floor((vim.o.columns - width - BORDER) / 2), 0),
    })
    show_position(win)
end

---@param win integer
---@param buf integer
local function follow(win, buf)
    local group = vim.api.nvim_create_augroup("differ.history.details." .. win, { clear = true })
    local function update()
        show_position(win)
    end
    vim.api.nvim_create_autocmd("CursorMoved", { group = group, buffer = buf, callback = update })
    -- the mouse wheel over an unfocused float moves its cursor without CursorMoved
    vim.api.nvim_create_autocmd("WinScrolled", {
        group = group,
        pattern = tostring(win),
        callback = update,
    })
    vim.api.nvim_create_autocmd("VimResized", {
        group = group,
        callback = function()
            fit(win)
        end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
        group = group,
        pattern = tostring(win),
        callback = function()
            vim.api.nvim_del_augroup_by_id(group)
        end,
    })
end

---@param commit differ.git.Commit
---@param details differ.git.CommitDetails|nil
---@param files differ.FileEntry[]
function M.open(commit, details, files)
    local win_util = require("differ.util.win")
    local width = area()
    local lines, spans = M.build(commit, details, files, {
        width = vim.fn.strdisplaywidth,
        max = width - 1,
    })

    local origin = vim.api.nvim_get_current_win()
    local buf = create_buf(lines, spans)
    local win = win_util.open_centred(buf, width, 1, {
        title = (" commit %s "):format(commit.short),
    })
    win_util.hand_off(win, buf, origin)
    wrap_text(win)
    fit(win)
    follow(win, buf)

    for _, lhs in ipairs({ "q", "<Esc>" }) do
        vim.keymap.set("n", lhs, function()
            pcall(vim.api.nvim_win_close, win, true)
        end, { buffer = buf, nowait = true })
    end
end

return M
