-- staging for one panel session's rows: the diff view's s/u/S/U/X, the commit preview's
-- frozen keys and the local view's. every op works out the content the index should
-- hold and writes it whole. the session passes in its root and its callbacks

local rev = require("differ.git.rev")
local exec = require("differ.git.exec")
local help = require("differ.ui.help")
local index_ops = require("differ.git.index")
local set_staged = index_ops.set_staged
local head_raw_line = require("differ.git.content").head_raw_line
local diff_view = require("differ.git.staging.diff_view")
local diff_view_staging, hides_staged = diff_view.diff_view_staging, diff_view.hides_staged
local untracked_lines = diff_view.untracked_lines
local file_lines = require("differ.git.staging.write").file_lines
local whole_file = require("differ.git.staging.whole_file")
local whole_file_revert, row_state = whole_file.whole_file_revert, whole_file.row_state
local unheld_entry, stage_drops = whole_file.unheld_entry, whole_file.stage_drops
local stage_prompt = whole_file.stage_prompt
local kind_of, no_lines, symlink_add =
    whole_file.kind_of, whole_file.no_lines, whole_file.symlink_add
local frozen = require("differ.git.staging.frozen")
local for_index, for_preview, for_local = frozen.for_index, frozen.for_preview, frozen.for_local

local M = {}

-- the whole-file rows X acts on: a file that came, went, or changed kind altogether.
-- `T` is a path swapped for a symlink or the other way round, which has no hunk to take
---@type table<string, boolean>
local REVERTABLE_WHOLE = { ["?"] = true, A = true, D = true, T = true }

M.DROP_PROMPTS = whole_file.DROP_PROMPTS

---@class differ.git.StagingCtx
---@field root string
---@field keys differ.KeymapSet                -- the diff's, which its notices name
---@field stageable boolean                    -- a worktree source: rev-pair rows don't stage
---@field refresh fun()                        -- reload the panel's list
---@field retarget fun(outside: boolean)       -- re-source the view onto the row's state now
---@field retarget_later fun(refresh?: boolean) -- retarget once the op returns; `refresh` reloads the list first
---@field preview_off fun()                    -- leave the commit preview
---@field current_view fun(): differ.View|nil

-- whether the row stages by hunk once its diff has any. git records no rename, only
-- the old path gone from the index and the new one present, so a hunk stages an
-- ordinary blob and the move rides along untouched. the move is whole-file and
-- belongs to the panel row's keys
---@param entry differ.FileEntry
---@return boolean
local function by_line(entry)
    local content = entry.status == "M" or entry.status == "R" or entry.status == "C"
    local added = entry.status == "A" and entry.x == "A" and not symlink_add(entry)
    return (content or added) and entry.x ~= "D" and entry.y ~= "T"
end

-- staging for a row's HEAD<->worktree diff: by hunk through diff_view_staging, else the file as one unit
---@param ctx differ.git.StagingCtx
---@param entry differ.FileEntry
---@param diff differ.DiffModel  -- the entry's built model; its hunk count and binary flag are read
---@return differ.view.Staging|nil
local function for_head_work(ctx, entry, diff)
    if not ctx.stageable then
        return nil
    end
    -- an untracked repo has no file content to stage or revert
    if entry.nested then
        local no_stage = index_ops.stage_refusal(entry)
        local no_revert = index_ops.discard_refusal(ctx.keys, entry)
        return {
            initial = "unstaged",
            whole_file = true,
            refresh = ctx.refresh,
            no_stage = no_stage,
            no_stage_lines = no_stage,
            no_revert = no_revert,
            no_revert_lines = no_revert,
        }
    end
    if by_line(entry) and #diff.hunks > 0 then
        local staging = diff_view_staging(ctx, entry, diff)
        if entry.x == "A" then
            staging.drops_entry = true
            -- throwing away an add is deleting the file, not reverting a hunk of it
            staging.revert, staging.revert_label, staging.no_revert =
                whole_file_revert(ctx, entry, "A", false)
        end
        return staging
    end
    -- whole-file from here: nothing to stage by line (a mode change, a submodule, a
    -- binary file, a bare rename, a file swapped for a symlink), or a file added,
    -- untracked or deleted as one unit
    ---@type differ.view.Staging
    local staging = {
        initial = row_state(entry),
        whole_file = true,
        apply = function(_, _, reverse)
            if not set_staged(ctx.root, entry, not reverse) then
                return false
            end
            -- the op moves the row's letters, which X and the next s or u act on
            ctx.retarget_later()
            return true
        end,
        unheld = function()
            return unheld_entry(ctx, entry)
        end,
        refresh = ctx.refresh,
        confirm_stage = function()
            return stage_prompt(ctx, entry)
        end,
    }
    local kind = kind_of(ctx, entry, diff, (entry.x or "") .. (entry.y or ""), "head", "worktree")
    -- X puts a mode change or a binary file back as HEAD has it. a move stays with the
    -- panel row's keys, and a submodule has no X
    if entry.status == "M" then
        local line, err = head_raw_line(ctx.root, entry)
        local head_mode, work_mode = nil, nil
        if line then
            head_mode, work_mode = rev.parse_raw_modes(line)
        end
        local why = index_ops.discard_refusal(ctx.keys, entry, head_mode, work_mode)
        if err then
            local lead = ("couldn't tell whether %s is a submodule"):format(entry.path)
            why = exec.with_stderr(lead, err)
        end
        if why then
            staging.no_revert = why
        else
            staging.revert, staging.revert_label = whole_file_revert(ctx, entry, "M", false)
        end
    end
    if entry.status == "M" or entry.status == "R" or entry.status == "C" then
        if entry.status == "R" or entry.status == "C" then
            staging.no_revert = "the move reverts from the panel row, where discard is disabled"
            local discard = help.key(help.keys("panel"), "discard")
            if discard then
                staging.no_revert = ("%s on the panel row undoes the move"):format(discard)
            end
        end
        no_lines(ctx, staging, kind)
        return staging
    end
    -- an add's discard drops the staged entry before removing the file; a
    -- typechange's puts HEAD's own kind of file back over the one on disk
    if REVERTABLE_WHOLE[entry.status] then
        staging.revert, staging.revert_label, staging.no_revert =
            whole_file_revert(ctx, entry, entry.status, false)
        no_lines(ctx, staging, kind)
        local regular = not diff.binary and kind ~= "a symlink"
        if entry.status == "?" and regular and #diff.hunks > 0 then
            -- an untracked file goes back to nothing, so its selected lines just leave it
            file_lines(ctx, entry, staging, function()
                return ""
            end, function()
                ctx.refresh()
                ctx.retarget(false)
            end)
            untracked_lines(ctx, entry, staging)
        end
        return staging
    end
    return nil
end

-- whether unstaging the whole row loses staged content nothing else holds: what U
-- in the row's diff view confirms on
---@param ctx differ.git.StagingCtx
---@param entry differ.FileEntry
---@param work_model fun(): differ.DiffModel  -- HEAD<->worktree, built only when read
---@return boolean
local function unstage_drops(ctx, entry, work_model)
    if entry.x == " " or entry.x == "?" then
        return false
    end
    local shown = by_line(entry) and work_model()
    if shown and #shown.hunks > 0 then
        return hides_staged(ctx, entry, shown)
    end
    return unheld_entry(ctx, entry)
end

-- a row with a staged change and more on top of it: the one kind with a local view.
-- of the rows whose file is then deleted, only an add has one: the others stage the
-- deletion from their whole change, and an add's whole change is HEAD<->index
---@param entry differ.FileEntry
---@return boolean
local function partly_staged(entry)
    if entry.x == nil or entry.y == nil then
        return false
    end
    if entry.status == "U" or entry.x == "?" then
        return false
    end
    if entry.y == "D" and entry.x ~= "A" then
        return false
    end
    return entry.x ~= " " and entry.y ~= " "
end

---@param ctx differ.git.StagingCtx
---@return table
function M.new(ctx)
    return {
        for_head_work = function(entry, diff)
            return for_head_work(ctx, entry, diff)
        end,
        for_local = function(entry, model, reopen)
            return for_local(ctx, entry, model, reopen)
        end,
        for_preview = function(entry, model)
            return for_preview(ctx, entry, model)
        end,
        for_index = function(entry, model, preview)
            return for_index(ctx, entry, model, preview)
        end,
        partly_staged = partly_staged,
        stage_drops = function(entry)
            return stage_drops(ctx, entry)
        end,
        unstage_drops = function(entry, work_model)
            return unstage_drops(ctx, entry, work_model)
        end,
    }
end

return M
