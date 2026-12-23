-- the tab standing in for a pull request a vim session saved. it fetches when the tab is
-- on screen, and the PR takes its place; a failure leaves a one-line message instead

local client = require("differ.pr.client")
local tab_util = require("differ.util.tab")

local M = {}

---@class differ.pr.ReopenOpts
---@field owner string
---@field repo string
---@field number integer
---@field land "overview"|"files"
---@field select string|nil  -- the file to land on when entering the files
---@field root string|nil  -- the local clone

---@class differ.pr.Placeholder
---@field buf integer
---@field opts differ.pr.ReopenOpts
---@field return_tab integer|nil
---@field state "waiting"|"fetching"|"failed"

-- one at a time, as with the live PR session
---@type differ.pr.Placeholder|nil
local current = nil

local GROUP = "differ.pr.placeholder"

---@param buf integer
---@param text string
local function set_text(buf, text)
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
    vim.bo[buf].modifiable = false
end

---@param opts differ.pr.ReopenOpts
---@return string
local function label(opts)
    return ("%s/%s#%d"):format(opts.owner, opts.repo, opts.number)
end

---@param held differ.pr.Placeholder
---@param reason string
local function show_failure(held, reason)
    if vim.api.nvim_buf_is_valid(held.buf) then
        local line = vim.split(reason, "\n")[1]
        set_text(held.buf, ("couldn't reopen %s: %s"):format(label(held.opts), line))
    end
end

-- whether `win` is its tab's only window, floats aside
---@param win integer
---@return boolean
local function is_alone(win)
    for _, other in ipairs(vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(win))) do
        if other ~= win and vim.api.nvim_win_get_config(other).relative == "" then
            return false
        end
    end
    return true
end

-- close the placeholder's windows, keeping a tab that holds anything else
---@param wins integer[]
local function close_windows(wins)
    for _, win in ipairs(wins) do
        if is_alone(win) then
            tab_util.close_session(vim.api.nvim_win_get_tabpage(win))
        else
            vim.api.nvim_win_close(win, true)
        end
    end
end

-- stop tracking the placeholder, returning the windows showing it
---@return integer[]
local function release()
    local wins = current and vim.fn.win_findbuf(current.buf) or {}
    current = nil
    vim.api.nvim_create_augroup(GROUP, { clear = true })
    return wins
end

-- the placeholder's window in the current tab
---@param held differ.pr.Placeholder
---@return integer|nil
local function window_here(held)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_buf(win) == held.buf then
            return win
        end
    end
    return nil
end

-- the saved clone, while it still is one
---@param opts differ.pr.ReopenOpts
---@return string|nil
local function clone_root(opts)
    local root = opts.root
    if root and require("differ.git").root(root) == root then
        if require("differ.pr.repo").has_remote(root, opts) then
            return root
        end
    end
    return nil
end

-- open the fetched PR in place of the placeholder, whose window is `win`
---@param held differ.pr.Placeholder
---@param win integer
---@param detail table  -- get_pr result
local function replace(held, win, detail)
    local opts = held.opts
    local land = opts.land
    -- the files' panel would displace a live local diff's
    if require("differ.panel").current() then
        land = "overview"
    end
    local wins = release()
    vim.api.nvim_set_current_win(win)
    if land == "files" then
        set_text(held.buf, "")
    end
    require("differ.pr").open_fetched(
        { owner = opts.owner, repo = opts.repo, number = opts.number },
        detail,
        {
            land = land,
            restore = {
                select = opts.select,
                return_tab = held.return_tab,
                on_error = function(reason)
                    show_failure(held, reason)
                end,
            },
        },
        clone_root(opts)
    )
    close_windows(wins)
end

-- fetch the PR when its placeholder is in the current tab
local function fetch_if_shown()
    local held = current
    if not (held and held.state == "waiting" and window_here(held)) then
        return
    end
    held.state = "fetching"
    client.get_pr(held.opts, function(err, detail)
        if current ~= held then
            return -- dropped while the fetch was in flight
        end
        local reason ---@type string|nil
        if err then
            reason = require("differ.pr").error_text(err)
        elseif #require("differ.pr").map_files(detail.files) == 0 then
            reason = "no changed files in this pull request"
        end
        if reason then
            held.state = "failed"
            return show_failure(held, reason)
        end
        local win = window_here(held)
        if not win then
            held.state = "waiting" -- the tab was left; entering it fetches again
            return
        end
        replace(held, win, detail)
    end)
end

-- make the current window, holding scratch buffer `buf`, stand in for the PR. nothing is
-- fetched before M.watch
---@param buf integer
---@param opts differ.pr.ReopenOpts
---@param return_tab integer|nil
function M.start(buf, opts, return_tab)
    M.drop()
    current = { buf = buf, opts = opts, return_tab = return_tab, state = "waiting" }
    set_text(buf, label(opts) .. " isn't loaded yet")
end

-- fetch now if the placeholder is on screen, else when its tab is entered
function M.watch()
    if not current then
        return
    end
    vim.api.nvim_create_autocmd("TabEnter", {
        group = vim.api.nvim_create_augroup(GROUP, { clear = true }),
        desc = "differ: load a restored pull request when its tab is entered",
        callback = fetch_if_shown,
    })
    fetch_if_shown()
end

-- forget the PR and close its placeholder
function M.drop()
    close_windows(release())
end

-- the placeholder as the session in `tab`, nil once the tab holds anything else
---@param tab integer
---@return differ.git.TabSession|nil
function M.session_in_tab(tab)
    local held = current
    if not held then
        return nil
    end
    for _, win in ipairs(vim.fn.win_findbuf(held.buf)) do
        if vim.api.nvim_win_get_tabpage(win) == tab and is_alone(win) then
            return {
                return_tab = held.return_tab,
                close = M.drop,
                reopen = function()
                    return { open = "pr", opts = held.opts }
                end,
            }
        end
    end
    return nil
end

return M
