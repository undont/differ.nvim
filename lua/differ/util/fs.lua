-- file presence on disk, runtime-only (uses vim.uv)

local M = {}

-- whether `abs` is a file on disk, readable or not; a directory (a gitlink's checkout)
-- is not
---@param abs string
---@return boolean
function M.on_disk(abs)
    local st = (vim.uv or vim.loop).fs_stat(abs)
    return st ~= nil and st.type ~= "directory"
end

return M
