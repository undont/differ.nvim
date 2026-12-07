-- floating keymap cheatsheet shared by the panel, history, diff and merge surfaces.
-- `lines` renders {lhs, description} rows from the resolved keymaps; `show` opens a
-- centred minimal float, dismissed with q / <Esc> / g? (or the caller's own keys)

local M = {}

-- a keymaps spec as a help lhs: a string, a list joined with " / ", or nil when the
-- action is disabled (false), which drops the row
---@param spec string|string[]|false|nil
---@return string|nil
function M.fmt(spec)
    if not spec then
        return nil
    end
    return type(spec) == "table" and table.concat(spec, " / ") or tostring(spec)
end

-- the lhs `keys` binds to `action` for a notice, the default when the set has no
-- entry, or nil when the action is disabled
---@param keys differ.KeymapSet
---@param action string
---@return string|nil
function M.key(keys, action)
    local spec = keys[action]
    if spec == nil then
        spec = require("differ.config").defaults.keymaps[action]
    end
    return M.fmt(spec)
end

-- a surface's resolved keymaps, for call sites with no view or panel in reach.
-- before setup the config is the flat defaults, which have no surface subtables
---@param surface "diff"|"panel"|"history"|"merge"
---@return differ.KeymapSet
function M.keys(surface)
    local keys = require("differ").get_config().keymaps[surface]
        or require("differ.config").defaults.keymaps
    return keys --[[@as differ.KeymapSet]]
end

-- two related actions sharing a row: `label`'s %s is "a_word / b_word" when both are
-- enabled, or the enabled side's word alone ("]c   next hunk")
---@param a string|string[]|false|nil
---@param b string|string[]|false|nil
---@param label string
---@param a_word string
---@param b_word string
---@return { [1]: string|nil, [2]: string }
function M.row(a, b, label, a_word, b_word)
    local first, second = M.fmt(a), M.fmt(b)
    if first and second then
        return { first .. " / " .. second, label:format(a_word .. " / " .. b_word) }
    end
    if first then
        return { first, label:format(a_word) }
    end
    if second then
        return { second, label:format(b_word) }
    end
    return { nil, label:format(a_word .. " / " .. b_word) }
end

-- align {lhs, description} rows into help lines. a nil lhs means the action is
-- disabled, so the row is skipped and doesn't pad the column either
---@param rows { [1]: string|nil, [2]: string }[]
---@return string[]
function M.lines(rows)
    local keyw = 0
    for _, r in ipairs(rows) do
        if r[1] then
            keyw = math.max(keyw, #r[1])
        end
    end
    local out = {}
    for _, r in ipairs(rows) do
        if r[1] then
            out[#out + 1] = (" %-" .. keyw .. "s   %s"):format(r[1], r[2])
        end
    end
    return out
end

---@param lines string[]
---@param opts? { title?: string, dismiss?: string[] }
function M.show(lines, opts)
    opts = opts or {}
    local width = 0
    for _, l in ipairs(lines) do
        width = math.max(width, #l)
    end
    -- one blank row of breathing space above and below the keymap rows
    local padded = { "" }
    vim.list_extend(padded, lines)
    padded[#padded + 1] = ""
    lines = padded
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].bufhidden = "wipe"
    local win_util = require("differ.util.win")
    local origin = vim.api.nvim_get_current_win()
    local win = win_util.open_centred(buf, width + 1, #lines, {
        title = opts.title or " Differ ",
    })
    win_util.hand_off(win, buf, origin)
    local function close()
        if vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_close, win, true)
        end
    end
    for _, lhs in ipairs(opts.dismiss or { "q", "<Esc>", "g?" }) do
        vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true })
    end
end

return M
