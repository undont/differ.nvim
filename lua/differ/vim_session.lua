-- vim sessions (`:mksession`): reopens differ's tabs when one is loaded. saving appends
-- a line describing them to the session file; loading runs it

local M = {}

-- how to bring a tab back: an OPENERS key, or "pr", and the options it takes
---@class differ.vim_session.Reopen
---@field open string
---@field opts table

---@class differ.vim_session.Tab
---@field tab integer|nil  -- tab number, nil for the one the session file loads into
---@field return_tab integer|nil  -- the tab number the session returns to
---@field reopen differ.vim_session.Reopen|nil  -- nil for a tab that only closes

---@type table<string, fun(opts: table): differ.Panel|differ.History|nil>
local OPENERS = {
    panel = function(opts)
        return require("differ.git").panel(opts)
    end,
    base_panel = function(opts)
        return require("differ.git").base_panel(opts)
    end,
    history = function(opts)
        return require("differ.git").history(opts)
    end,
    range_history = function(opts)
        return require("differ.git").range_history(opts)
    end,
    base_history = function(opts)
        return require("differ.git").base_history(opts)
    end,
}

-- the session in `tab`, or the placeholder of a PR that isn't loaded
---@param tab integer
---@return differ.git.TabSession|nil
local function session_in_tab(tab)
    return require("differ.pr.placeholder").session_in_tab(tab)
        or require("differ.git").session_in_tab(tab)
end

---@param session differ.git.TabSession
---@return differ.vim_session.Reopen|nil
local function reopen_of(session)
    if not session.reopen then
        return nil
    end
    return session.reopen()
end

-- the tabs hosting a differ session, as the session file will number them
---@return differ.vim_session.Tab[]
local function describe_tabs()
    if not vim.o.sessionoptions:find("tabpages", 1, true) then
        local session = session_in_tab(vim.api.nvim_get_current_tabpage())
        if not session then
            return {}
        end
        return { { reopen = reopen_of(session) } }
    end
    local tabs = {}
    for number, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local session = session_in_tab(tab)
        if session then
            local entry = { tab = number, reopen = reopen_of(session) } ---@type differ.vim_session.Tab
            if session.return_tab and vim.api.nvim_tabpage_is_valid(session.return_tab) then
                entry.return_tab = vim.api.nvim_tabpage_get_number(session.return_tab)
            end
            tabs[#tabs + 1] = entry
        end
    end
    return tabs
end

-- identifies the session file as last written, nil without one
---@return string|nil
local function file_stamp()
    local path = vim.v.this_session
    local st = path ~= "" and vim.uv.fs_stat(path)
    if not st then
        return nil
    end
    return ("%s:%d.%d:%d"):format(path, st.mtime.sec, st.mtime.nsec, st.size)
end

local last_stamp ---@type string|nil

local function save()
    -- nvim 0.12 also fires SessionWritePost for :mkview, which leaves the session file alone
    if file_stamp() == last_stamp then
        return
    end
    local tabs = describe_tabs()
    if #tabs > 0 then
        local line = 'lua local ok, s = pcall(require, "differ.vim_session") if ok then s.restore('
            .. vim.inspect(tabs, { newline = "", indent = "" })
            .. ") end"
        vim.fn.writefile({ line }, vim.v.this_session, "a")
    end
    last_stamp = file_stamp()
end

-- end every live session before a session file loads. loading reuses the current tab, so
-- a session still closing down afterwards would take a loaded tab with it
local function close_live()
    -- fires once per loaded buffer; closing tabs is unsafe from nvim's autocmd window
    if vim.fn.win_gettype() == "autocmd" then
        return
    end
    local current = vim.api.nvim_get_current_tabpage()
    local stay = current
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        local session = session_in_tab(tab)
        if session then
            if tab == current then
                vim.cmd("tabnew")
                stay = vim.api.nvim_get_current_tabpage()
            end
            session.close()
        end
    end
    require("differ.pr.placeholder").drop()
    if vim.api.nvim_tabpage_is_valid(stay) then
        vim.api.nvim_set_current_tabpage(stay)
    end
end

-- save and close differ's tabs with the vim session; called as each differ session opens
function M.watch()
    last_stamp = file_stamp()
    local group = vim.api.nvim_create_augroup("differ.vim_session", { clear = true })
    vim.api.nvim_create_autocmd("SessionWritePost", {
        group = group,
        desc = "differ: record the open differ tabs in the session file",
        callback = save,
    })
    vim.api.nvim_create_autocmd("SessionLoadPre", {
        group = group,
        desc = "differ: end the live sessions before another vim session loads",
        callback = close_live,
    })
end

-- reduce a loaded placeholder tab to one empty window, dropping the empty buffers the
-- session file named after differ's own
---@param tab integer
---@return integer buf
local function clear_placeholder(tab)
    vim.api.nvim_set_current_tabpage(tab)
    local bufs = vim.fn.tabpagebuflist()
    vim.cmd("silent! only!")
    local blank = vim.api.nvim_create_buf(false, true)
    vim.bo[blank].bufhidden = "wipe"
    vim.api.nvim_win_set_buf(0, blank)
    for _, buf in ipairs(bufs) do
        if
            vim.api.nvim_buf_is_valid(buf)
            and vim.startswith(vim.api.nvim_buf_get_name(buf), "differ://")
        then
            vim.api.nvim_buf_delete(buf, { force = true })
        end
    end
    return blank
end

-- open what `reopen` describes from the current tab, returning its new tab
---@param reopen differ.vim_session.Reopen
---@param return_tab integer|nil
---@return integer|nil
local function open_beside(reopen, return_tab)
    local root = reopen.opts.root
    if root and require("differ.git").root(root) ~= root then
        vim.notify(("differ: %s is not a git repository"):format(root), vim.log.levels.WARN)
        return nil
    end
    local owner = OPENERS[reopen.open](reopen.opts)
    if not (owner and vim.api.nvim_tabpage_is_valid(owner.session_tab)) then
        return nil
    end
    owner.return_tab = return_tab
    return owner.session_tab
end

---@param entry differ.vim_session.Tab
---@return boolean
local function is_panel(entry)
    local reopen = entry.reopen
    return reopen ~= nil and (reopen.open == "panel" or reopen.open == "base_panel")
end

-- put each described tab back in place of its placeholder. runs from the session file,
-- once the layout is loaded
---@param tabs differ.vim_session.Tab[]
function M.restore(tabs)
    local focus = vim.api.nvim_get_current_tabpage()
    local handles = vim.api.nvim_list_tabpages()
    -- a history opener closes a live panel, so panels go last
    table.sort(tabs, function(a, b)
        return not is_panel(a) and is_panel(b)
    end)
    for _, entry in ipairs(tabs) do
        local placeholder = focus
        if entry.tab then
            placeholder = handles[entry.tab]
        end
        local buf = clear_placeholder(placeholder)
        local reopen, return_tab = entry.reopen, handles[entry.return_tab]
        if reopen and reopen.open == "pr" then
            require("differ.pr.placeholder").start(buf, reopen.opts, return_tab)
        else
            local opened = reopen and open_beside(reopen, return_tab)
            require("differ.util.tab").close_session(placeholder)
            if focus == placeholder then
                focus = opened or vim.api.nvim_get_current_tabpage()
            end
        end
    end
    if vim.api.nvim_tabpage_is_valid(focus) then
        vim.api.nvim_set_current_tabpage(focus)
    end
    M.watch()
    require("differ.pr.placeholder").watch()
end

return M
