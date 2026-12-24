-- the commit details float: the full header, the whole message and a stat of every
-- changed file. `build` is pure; `open` needs the nvim API

local text = require("differ.util.text")

local M = {}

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

-- the stat rows: one per file with the counts in a column, then the totals. a path too
-- long for its row to fit `max` columns doesn't widen the column
---@param files differ.FileEntry[]
---@param width fun(s: string): integer
---@param max integer
---@return differ.history.Segment[][]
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

    local rows = {}
    for i, entry in ipairs(files) do
        local cell = cells[i]
        local gap = math.max(path_width - cell.width, 0) + 2
        rows[i] = {
            { entry.status, M.STATUS_HL[entry.status] or "differPanelModify" },
            { " " .. cell.label .. (" "):rep(gap) },
            counts(entry.additions, entry.deletions),
        }
    end
    rows[#rows + 1] = { { text.plural(#files, "file") .. " changed, " }, counts(add, del) }
    return rows
end

---@param commit differ.git.Commit
---@param details differ.git.CommitDetails|nil
---@return differ.history.Segment[][]
local function header_rows(commit, details)
    local rows = { { { commit.sha, "differPanelDir" } } }
    if commit.refs ~= "" then
        rows[#rows + 1] = { { commit.refs, "differHistoryRef" } }
    end
    if not details then
        rows[#rows + 1] = { { commit.author, "differHistoryAuthor" } }
        return rows
    end
    if #details.parents > 1 then
        rows[#rows + 1] =
            { { "Merge: " }, { table.concat(details.parents, " "), "differPanelDir" } }
    end
    local author = ("%s <%s>"):format(details.author, details.email)
    rows[#rows + 1] = { { author, "differHistoryAuthor" } }
    rows[#rows + 1] = { { details.date, "differPanelHelp" } }
    return rows
end

-- the float's lines and highlights. without `details` it shows what the log list holds
---@param commit differ.git.Commit
---@param details differ.git.CommitDetails|nil
---@param files differ.FileEntry[]
---@param opts differ.history.BuildOpts
---@return string[] lines, differ.history.Span[] spans
function M.build(commit, details, files, opts)
    local rows = header_rows(commit, details)
    local message = text.to_lines(details and details.message or commit.subject)
    if #message > 0 then
        rows[#rows + 1] = {}
    end
    for _, line in ipairs(message) do
        rows[#rows + 1] = line ~= "" and { { line } } or {}
    end
    if #files > 0 then
        rows[#rows + 1] = {}
        for _, row in ipairs(stat_rows(files, opts.width, opts.max)) do
            rows[#rows + 1] = row
        end
    end

    local lines, spans = {}, {}
    for i, row in ipairs(rows) do
        local line = #row > 0 and " " or ""
        for _, segment in ipairs(row) do
            local col = #line
            line = line .. segment[1]
            if segment[2] then
                spans[#spans + 1] = { row = i - 1, col = col, end_col = #line, hl = segment[2] }
            end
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

-- the most text columns and rows a bordered float has room for above the cmdline
---@return integer width, integer height
local function available()
    local border = 2
    return math.max(vim.o.columns - border, 1), math.max(vim.o.lines - vim.o.cmdheight - border, 1)
end

-- " last visible row/total rows ", counting wrapped rows, or "" when they all fit
---@param win integer
---@return string
local function position(win)
    local total = vim.api.nvim_win_text_height(win, {}).all
    local height = vim.api.nvim_win_get_height(win)
    if total <= height then
        return ""
    end
    local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
    local above = math.floor(view.skipcol / vim.api.nvim_win_get_width(win))
    if view.topline > 1 then
        above = above + vim.api.nvim_win_text_height(win, { end_row = view.topline - 2 }).all
    end
    return (" %d/%d "):format(math.min(above + height, total), total)
end

---@param win integer
local function show_position(win)
    vim.api.nvim_win_set_config(win, { footer = position(win), footer_pos = "right" })
end

-- size the float to its text, capped to the editor, and centre it
---@param win integer
---@param text_width integer
local function fit(win, text_width)
    local max_width, max_height = available()
    local width = math.min(text_width, max_width)
    vim.api.nvim_win_set_width(win, width) -- the wrapped height depends on it
    local height = math.min(vim.api.nvim_win_text_height(win, {}).all, max_height)
    vim.api.nvim_win_set_config(win, {
        relative = "editor",
        width = width,
        height = height,
        row = math.floor((max_height - height) / 2),
        col = math.floor((max_width - width) / 2),
    })
    show_position(win)
end

---@param win integer
---@param text_width integer
local function follow(win, text_width)
    local group = vim.api.nvim_create_augroup("differ.history.details." .. win, { clear = true })
    vim.api.nvim_create_autocmd("WinScrolled", {
        group = group,
        pattern = tostring(win),
        callback = function()
            show_position(win)
        end,
    })
    vim.api.nvim_create_autocmd("VimResized", {
        group = group,
        callback = function()
            fit(win, text_width)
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
    local display_width = vim.fn.strdisplaywidth
    local lines, spans = M.build(commit, details, files, {
        width = display_width,
        max = available() - 1,
    })

    local title = (" commit %s "):format(commit.short)
    local text_width = display_width(title)
    for _, line in ipairs(lines) do
        text_width = math.max(text_width, display_width(line) + 1)
    end

    local origin = vim.api.nvim_get_current_win()
    local buf = create_buf(lines, spans)
    local win = win_util.open_centred(buf, text_width, 1, { title = title })
    win_util.hand_off(win, buf, origin)
    wrap_text(win)
    fit(win, text_width)
    follow(win, text_width)

    for _, lhs in ipairs({ "q", "<Esc>" }) do
        vim.keymap.set("n", lhs, function()
            pcall(vim.api.nvim_win_close, win, true)
        end, { buffer = buf, nowait = true })
    end
end

return M
