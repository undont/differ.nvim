-- the diff view's staging for a row shown as HEAD<->worktree: s, u, S, U and X on its hunks
-- and lines

local rev = require("differ.git.rev")
local exec = require("differ.git.exec")
local help = require("differ.ui.help")
local patch = require("differ.git.patch")
local notify = exec.notify
local content_ops = require("differ.git.content")
local raw_line = content_ops.raw_line
local three_models, three_diffs = content_ops.three_models, content_ops.three_diffs
local index_ops = require("differ.git.index")
local write = require("differ.git.staging.write")
local edits, MOVES_OTHERS = write.edits, write.MOVES_OTHERS
local put_index, unreadable = write.put_index, write.unreadable
local revert_worktree = write.revert_worktree
local selected = require("differ.git.staging.selection")
local whole_file = require("differ.git.staging.whole_file")
local mode_hidden, live_mode_hidden = whole_file.mode_hidden, whole_file.live_mode_hidden

-- the mode of the side S (the worktree) or U (HEAD) takes, or nil when the index is
-- already there. a failed read is nil with git's stderr. a `diff --raw` line reads
-- `:<src mode> <dst mode> ...`
---@param ctx differ.git.StagingCtx
---@param entry differ.FileEntry
---@param staged boolean
---@return string|nil mode, string|nil err
local function side_mode(ctx, entry, staged)
    local line, err = raw_line(ctx.root, staged and {} or { "--cached" }, entry)
    if err then
        return nil, err
    end
    if not line then
        return nil
    end
    local index_mode, work_mode = rev.parse_raw_modes(line)
    local want = staged and work_mode or index_mode
    local held = staged and index_mode or work_mode
    if not want or want == held or want:match("^0+$") then
        return nil
    end
    return want
end

-- whether U drops staged content neither HEAD nor the worktree holds, read from git
-- now: a confirm never trusts the listing a drawn row came from. a side it can't read
-- counts as dropped
---@param ctx differ.git.StagingCtx
---@param entry differ.FileEntry
---@param shown? differ.DiffModel -- the row's HEAD<->worktree model, read in this action
---@return boolean
local function hides_staged(ctx, entry, shown)
    if live_mode_hidden(ctx, entry) then
        return true
    end
    local head_work, head_index, index_work = three_models(ctx.root, entry, shown)
    if not (head_work and head_index and index_work) then
        return true
    end
    local _, hidden = require("differ.model.stage").marks_of(head_work, head_index, index_work)
    return hidden == true
end

-- why `hunk` can't move on its own, either way naming the view where its change
-- is a hunk of its own and can be taken whole. `reaches` names another HEAD<->worktree
-- hunk a pair hunk would carry the op into; without one the two pairs line this
-- hunk's change up under a different one, leaving nothing here to write
---@param keys differ.KeymapSet
---@param take boolean
---@param reaches integer|nil
---@return string
local function refusal(keys, take, reaches)
    local whole = help.key(keys, "commit_preview")
    if take then
        whole = help.key(keys, "toggle_local")
    end
    if not reaches then
        if take then
            return ("this hunk can't be staged on its own here; stage it from %s"):format(whole)
        end
        return ("this hunk can't be unstaged on its own here; unstage it from %s"):format(whole)
    end
    local msg = "this hunk can't be unstaged without hunk %d; unstage it from %s"
    if take then
        msg = "this hunk can't be staged without hunk %d; stage it from %s"
    end
    return msg:format(reaches, whole)
end

local UNSHOWN = { "blocked by a staged change this view can't show", "%s shows it", "toggle_local" }

-- why a selection can't move, staged (`take`), unstaged or reverted: the refusal,
-- then a hint naming the action's key
---@type table<differ.model.SelectRefusal|"unheld"|"unread", table<"stage"|"unstage"|"revert", string[]>>
local SELECT_REFUSALS = {
    unread = {
        stage = {
            "this file's changes are too big to stage by line here",
            "stage them from %s",
            "toggle_local",
        },
        unstage = {
            "this file's changes are too big to unstage by line here",
            "unstage them from %s",
            "commit_preview",
        },
        revert = { "this file's changes are too big to revert by line here" },
    },
    unheld = {
        unstage = {
            "unstaging these lines would drop staged content the file doesn't have",
            "%s unstages the whole hunk",
            "unstage",
        },
    },
    between = {
        stage = {
            "these lines can't be staged on their own here",
            "stage them from %s",
            "toggle_local",
        },
        unstage = {
            "these lines can't be unstaged on their own here",
            "unstage them from %s",
            "commit_preview",
        },
        revert = { "these lines can't be reverted on their own here" },
    },
    large = {
        stage = {
            "this file's changes are too big to stage by line here",
            "%s stages a hunk whole",
            "stage",
        },
        unstage = {
            "this file's changes are too big to unstage by line here",
            "%s unstages a hunk whole",
            "unstage",
        },
        revert = {
            "this file's changes are too big to revert by line here",
            "%s reverts a hunk whole",
            "discard",
        },
    },
    hidden = {
        stage = {
            "this hunk holds staged content it can't show",
            "%s stages the whole hunk",
            "stage",
        },
        unstage = {
            "this hunk holds staged content it can't show",
            "%s unstages the whole hunk",
            "unstage",
        },
        revert = {
            "this hunk holds staged content it can't show",
            "%s reverts the whole hunk",
            "discard",
        },
    },
    ending = {
        stage = {
            "staging these lines would leave a line with no newline above others; select its newline change too",
        },
        unstage = {
            "unstaging these lines would leave a line with no newline above others; select its newline change too",
        },
        revert = { write.REVERT_ENDING.ending },
    },
    ending_after = {
        stage = {
            "staging these lines would leave a line with no newline above others; select the lines after it too",
        },
        unstage = {
            "unstaging these lines would leave a line with no newline above others; select the lines after it too",
        },
        revert = { write.REVERT_ENDING.ending_after },
    },
    split_ending = {
        stage = { write.REVERT_ENDING.split_ending },
        unstage = { write.REVERT_ENDING.split_ending },
        revert = { write.REVERT_ENDING.split_ending },
    },
    unshown = {
        stage = UNSHOWN,
        unstage = UNSHOWN,
        revert = UNSHOWN,
    },
}

-- a hunk op's refusal in a file too big to read back
---@type table<"stage"|"unstage"|"revert", string[]>
local UNREAD_HUNK = {
    stage = {
        "this file's changes are too big to stage a hunk here",
        "stage it from %s",
        "toggle_local",
    },
    unstage = {
        "this file's changes are too big to unstage a hunk here",
        "unstage it from %s",
        "commit_preview",
    },
    revert = { "this file's changes are too big to revert a hunk here" },
}

-- a refusal and its hint, the hint dropped when its action is disabled
---@param keys differ.KeymapSet
---@param why_hint string[]  -- why, then hint and action where it has one
---@return string
local function hinted(keys, why_hint)
    local why, hint, action = unpack(why_hint)
    local key = action and help.key(keys, action)
    if not key then
        return why
    end
    return ("%s; %s"):format(why, hint:format(key))
end

---@param keys differ.KeymapSet
---@param refused differ.model.SelectRefusal|"unheld"|"unread"
---@param op "stage"|"unstage"|"revert"
---@return string
local function select_refusal(keys, refused, op)
    return hinted(keys, SELECT_REFUSALS[refused][op])
end

-- X's refusal for a selection. an index that can't be cut holds a change the
-- HEAD<->worktree can't show, or only repeats lines the cut can't place
---@param keys differ.KeymapSet
---@param refused differ.model.SelectRefusal|"unread"
---@param head_work differ.DiffModel   -- HEAD<->worktree
---@param head_index differ.DiffModel  -- HEAD<->index
---@param index_work differ.DiffModel  -- index<->worktree
---@return string
local function revert_refusal(keys, refused, head_work, head_index, index_work)
    local marks = require("differ.model.marks")
    if refused ~= "between" then
        return select_refusal(keys, refused, "revert")
    end
    if not marks.complete(head_work.hunks, head_index.hunks, index_work.hunks) then
        local msg = "blocked by a staged change only %s shows (the ! hunk)"
        return msg:format(help.key(keys, "toggle_local"))
    end
    return select_refusal(keys, refused, "revert")
end

-- whether the diff still shows the file as it is. one drawn before the file or
-- HEAD moved would place an op by stale line numbers, so it refuses and re-reads
---@param ctx differ.git.StagingCtx
---@param model differ.DiffModel      -- the view's
---@param head_work differ.DiffModel  -- read fresh
---@return boolean
local function drawn_current(ctx, model, head_work)
    if model.old_text == head_work.old_text and model.new_text == head_work.new_text then
        return true
    end
    notify("the file changed since the diff was drawn: re-reading", vim.log.levels.WARN)
    ctx.retarget_later(true)
    return false
end

-- the index and file X on `selection` writes, read back before anything is. nil
-- and why where it refuses; nil alone where it touches no hunk
---@param ctx differ.git.StagingCtx
---@param entry differ.FileEntry
---@param head_work differ.DiffModel
---@param head_index differ.DiffModel
---@param index_work differ.DiffModel
---@param selection differ.model.Selection
---@return string|nil index_text, differ.DiffModel|nil reverted, string|nil why
local function revert_texts(ctx, entry, head_work, head_index, index_work, selection)
    local index_text, reverted, refused =
        selected.revert(ctx.root, entry.path, head_work, head_index, index_work, selection)
    if refused == "moves_others" then
        return nil, nil, MOVES_OTHERS
    end
    if refused then
        ---@cast refused differ.model.SelectRefusal|"unread"
        return nil, nil, revert_refusal(ctx.keys, refused, head_work, head_index, index_work)
    end
    return index_text, reverted
end

-- one HEAD<->worktree row's staging and what its ops read from it
---@class differ.git.HeadWorkSource
---@field ctx differ.git.StagingCtx
---@field entry differ.FileEntry
---@field staging differ.view.Staging
---@field mode_change boolean  -- the index holds a mode change, which no hunk shows
---@field index differ.git.Blob|nil  -- the index blob last read or written; its sha keys it

-- the view keeps staging.marks, so a re-mark writes through it. marks come from
-- the index's own lines at each hunk, and from the two pairs only when the index
-- changes a line between hunks
---@param source differ.git.HeadWorkSource
---@param head_work differ.DiffModel|nil  -- nil keeps the marks there are
---@param head_index differ.DiffModel|nil
---@param index_work differ.DiffModel|nil
---@param index differ.git.Blob|nil       -- the blob `head_index` was read from, when read here
local function remark(source, head_work, head_index, index_work, index)
    local stage = require("differ.model.stage")
    local staging = source.staging
    if not (head_work and head_index and index_work) then
        return
    end
    if index then
        source.index = index
    end
    local m, hidden, hidden_in = stage.marks_of(head_work, head_index, index_work)
    staging.marks.old, staging.marks.new = m.old, m.new
    staging.hidden, staging.hidden_in = nil, nil
    if source.mode_change then
        staging.hidden = true
    end
    if hidden then
        staging.hidden, staging.hidden_in = true, hidden_in
    end
end

-- the mode git gives `path` on its first add: 100755 for a file its owner can run,
-- unless core.filemode is off. nil for anything but a regular file
---@param root string
---@param path string
---@return string|nil
local function added_mode(root, path)
    local st = vim.uv.fs_lstat(root .. "/" .. path)
    if not (st and st.type == "file") then
        return nil
    end
    if bit.band(st.mode, 64) == 0 then -- S_IXUSR
        return "100644"
    end
    local filemode = exec.git({ "config", "--get", "--type=bool", "core.filemode" }, root)
    if filemode and vim.trim(filemode) == "false" then
        return "100644"
    end
    return "100755"
end

-- op_models for a file not yet in the index: an empty index, and the mode its first
-- write takes
---@param source differ.git.HeadWorkSource
---@return differ.DiffModel|nil head_work
---@return differ.DiffModel|nil head_index
---@return differ.DiffModel|nil index_work
---@return string|nil mode
---@return string|nil err
local function untracked_models(source)
    local ctx, entry = source.ctx, source.entry
    local mode = added_mode(ctx.root, entry.path)
    local work, err = content_ops.read(content_ops.WORKTREE, ctx.root, entry.path)
    if err then
        return nil, nil, nil, nil, err
    end
    if not (mode and work) then
        return nil
    end
    local head_work, head_index, index_work = three_diffs(ctx.root, entry.path, "", "", work)
    return head_work, head_index, index_work, mode
end

-- an op's three diffs, nil when the index has no entry to read or a side can't be read
-- (`err` naming a HEAD or worktree side that failed). one listing gives
-- the index blob's id and the mode a write takes; the blob's bytes are read only when
-- the id isn't the one last read or written
---@param source differ.git.HeadWorkSource
---@return differ.DiffModel|nil head_work
---@return differ.DiffModel|nil head_index
---@return differ.DiffModel|nil index_work
---@return string|nil mode  -- the mode entry.path holds
---@return string|nil err
local function op_models(source)
    local ctx, entry = source.ctx, source.entry
    local sha, mode = index_ops.index_entry(ctx.root, index_ops.index_path(entry), entry.path)
    if not sha and entry.x == "?" then
        return untracked_models(source)
    end
    if not sha then
        return nil
    end
    local index = source.index
    if not (index and index.sha == sha) then
        index = content_ops.blob(ctx.root, sha)
    end
    if not index then
        return nil
    end
    source.index = index
    local head_work, head_index, index_work, _, err = three_models(ctx.root, entry, nil, index)
    return head_work, head_index, index_work, mode, err
end

-- put_index, keeping the blob written as the one the next op's listing is checked against
---@param source differ.git.HeadWorkSource
---@param text string
---@param mode string|nil
---@return boolean
local function put(source, text, mode)
    local ok, sha = put_index(source.ctx, source.entry, text, mode)
    if not ok then
        return false
    end
    if sha then
        source.index = { sha = sha, text = text }
    else
        source.index = nil
    end
    return true
end

---@param source differ.git.HeadWorkSource
---@param model differ.DiffModel
---@param hunk differ.Hunk|nil
---@param reverse boolean
---@return boolean, boolean|nil
local function apply(source, model, hunk, reverse)
    local stage = require("differ.model.stage")
    local ctx, entry = source.ctx, source.entry
    if not hunk then
        return false
    end
    local head_work, head_index, index_work, mode, err = op_models(source)
    if not (head_work and head_index and index_work) then
        return unreadable(entry, err)
    end
    if not drawn_current(ctx, model, head_work) then
        return false
    end
    local take = not reverse
    local text, reaches = stage.next_index(head_work, head_index, index_work, hunk, take)
    local after, refused
    if text then
        local selection = stage.hunk_selection(hunk)
        after, refused = selected.checked(
            ctx.root,
            entry.path,
            head_work,
            head_index,
            index_work,
            selection,
            take,
            text
        )
    end
    local op = "unstage"
    if take then
        op = "stage"
    end
    if refused == "unread" then
        notify(hinted(ctx.keys, UNREAD_HUNK[op]), vim.log.levels.WARN)
        return false, true
    end
    if refused == "unshown" then
        notify(select_refusal(ctx.keys, "unshown", op), vim.log.levels.WARN)
        return false, true
    end
    if not (text and after) then
        -- neither refusal is a failure: the key moves on, and the message says
        -- where this hunk's change can be taken whole
        notify(refusal(ctx.keys, take, reaches), vim.log.levels.WARN)
        return false, true
    end
    if not put(source, text, mode) then
        return false
    end
    remark(source, unpack(after))
    return true
end

-- s and u on a visual selection: those lines alone move. lines already where the
-- op would put them leave the index as it is
---@param source differ.git.HeadWorkSource
---@param model differ.DiffModel
---@param selection differ.model.Selection
---@param reverse boolean
---@return boolean, boolean?
local function apply_lines(source, model, selection, reverse)
    local ctx, entry = source.ctx, source.entry
    local head_work, head_index, index_work, mode, err = op_models(source)
    if not (head_work and head_index and index_work) then
        return unreadable(entry, err)
    end
    if not drawn_current(ctx, model, head_work) then
        return false
    end
    local take = not reverse
    local text, after, refused =
        selected.stage(ctx.root, entry.path, head_work, head_index, index_work, selection, take)
    if refused == "moves_others" then
        notify(MOVES_OTHERS, vim.log.levels.WARN)
        return false, true
    end
    if refused then
        ---@cast refused differ.model.SelectRefusal|"unread"
        local op = "unstage"
        if take then
            op = "stage"
        end
        notify(select_refusal(ctx.keys, refused, op), vim.log.levels.WARN)
        return false, true
    end
    if not (text and after) then
        local state = "unstaged"
        if take then
            state = "staged"
        end
        notify("these lines are already " .. state, vim.log.levels.INFO)
        return false
    end
    -- an emptied add leaves the index, and its mode with it
    if text == "" and entry.x == "A" and live_mode_hidden(ctx, entry) then
        notify(select_refusal(ctx.keys, "unheld", "unstage"), vim.log.levels.WARN)
        return false, true
    end
    if not put(source, text, mode) then
        return false
    end
    if entry.x == "?" then
        -- the row is an add now, with A's staging
        ctx.retarget_later()
        return true
    end
    remark(source, unpack(after))
    return true
end

-- the index and file X on hunk `idx` writes, read back before anything is: the drawn
-- reading's index, as for u. nil and why where it refuses
---@param ctx differ.git.StagingCtx
---@param entry differ.FileEntry
---@param model differ.DiffModel
---@param idx integer
---@param head_work differ.DiffModel
---@param head_index differ.DiffModel
---@param index_work differ.DiffModel
---@return string|nil index_text, string|nil work_text, string|nil why
local function revert_hunk_texts(ctx, entry, model, idx, head_work, head_index, index_work)
    local stage = require("differ.model.stage")
    local hunk = model.hunks[idx]
    local text, reaches = stage.next_index(head_work, head_index, index_work, hunk, false)
    if reaches then
        return nil, nil, ("this hunk can't be reverted without hunk %d"):format(reaches)
    end
    -- a hunk the index holds nothing of on its own leaves the index where it is,
    -- and the worktree still has the whole change to give back
    local index_text = text or head_index.new_text
    local work_text = require("differ.model.diff").revert_hunk(model, idx).new_text
    local m, hidden, _, unread = stage.marks_of(head_work, head_index, index_work)
    local selection = stage.hunk_selection(hunk)
    local want = stage.reverted(head_work, m, selection)
    local before = {
        head_work = head_work,
        head_index = head_index,
        hidden = hidden,
        edits = edits,
        take = false,
    }
    local after = { three_diffs(ctx.root, entry.path, head_work.old_text, index_text, work_text) }
    if unread then
        return nil, nil, hinted(ctx.keys, UNREAD_HUNK.revert)
    end
    local ok, unshown = stage.reads_as(want, before, selection, unpack(after))
    if unshown then
        return nil, nil, select_refusal(ctx.keys, unshown, "revert")
    end
    if not ok then
        return nil, nil, "this hunk can't be reverted on its own here"
    end
    return index_text, work_text
end

-- X's refusals on a hunk, said before the prompt, which says as much itself: a
-- drawing the file has moved on from, and any revert_hunk_texts gives
---@param source differ.git.HeadWorkSource
---@param model differ.DiffModel
---@param idx integer
---@return boolean
local function refuses_revert(source, model, idx)
    local ctx, entry = source.ctx, source.entry
    local head_work, head_index, index_work, _, err = op_models(source)
    if not (head_work and head_index and index_work) then
        unreadable(entry, err)
        return true
    end
    if not drawn_current(ctx, model, head_work) then
        return true
    end
    local _, _, why = revert_hunk_texts(ctx, entry, model, idx, head_work, head_index, index_work)
    if why then
        notify(why, vim.log.levels.WARN)
        return true
    end
    return false
end

-- X throws the hunk away on both sides at once: the index gives up whatever of
-- it it holds and the worktree gives up the rest
---@param source differ.git.HeadWorkSource
---@param model differ.DiffModel
---@param idx integer
---@return boolean
local function revert(source, model, idx)
    local ctx, entry = source.ctx, source.entry
    local head_work, head_index, index_work, mode, err = op_models(source)
    if not (head_work and head_index and index_work) then
        return unreadable(entry, err)
    end
    if not drawn_current(ctx, model, head_work) then
        return false
    end
    local index_text, work_text, why =
        revert_hunk_texts(ctx, entry, model, idx, head_work, head_index, index_work)
    if why then
        notify(why, vim.log.levels.WARN)
        return false
    end
    if not (index_text and work_text) then
        return false
    end
    local p = patch.hunk(model.path, model.hunks[idx], model.old_text, model.new_text, 0, "new")
    local ok = revert_worktree(ctx, entry, p, function()
        return index_text == head_index.new_text or put(source, index_text, mode)
    end)
    if not ok then
        remark(source, three_models(ctx.root, entry))
        return false
    end
    remark(source, three_diffs(ctx.root, entry.path, head_work.old_text, index_text, work_text))
    return true
end

-- the selection's revert_lines refusals, said before X's prompt
---@param source differ.git.HeadWorkSource
---@param model differ.DiffModel
---@param selection differ.model.Selection
---@return boolean
local function refuses_revert_lines(source, model, selection)
    local ctx, entry = source.ctx, source.entry
    local head_work, head_index, index_work, _, err = op_models(source)
    if not (head_work and head_index and index_work) then
        unreadable(entry, err)
        return true
    end
    if not drawn_current(ctx, model, head_work) then
        return true
    end
    local _, _, why = revert_texts(ctx, entry, head_work, head_index, index_work, selection)
    if why then
        notify(why, vim.log.levels.WARN)
        return true
    end
    return false
end

-- X on a visual selection: those lines go back to HEAD in the index and the file
-- at once. an index already without them stays as it is
---@param source differ.git.HeadWorkSource
---@param model differ.DiffModel
---@param selection differ.model.Selection
---@return boolean, boolean?, differ.DiffModel?
local function revert_lines(source, model, selection)
    local ctx, entry = source.ctx, source.entry
    local head_work, head_index, index_work, mode, err = op_models(source)
    if not (head_work and head_index and index_work) then
        return unreadable(entry, err)
    end
    if not drawn_current(ctx, model, head_work) then
        return false
    end
    local index_text, reverted, why =
        revert_texts(ctx, entry, head_work, head_index, index_work, selection)
    if why then
        notify(why, vim.log.levels.WARN)
        return false, true
    end
    if not (index_text and reverted) then
        return false
    end
    -- last to first, so each hunk's lines are still where the file has them
    local patches = {}
    for i = #reverted.hunks, 1, -1 do
        local h = reverted.hunks[i]
        patches[#patches + 1] =
            patch.hunk(model.path, h, reverted.old_text, reverted.new_text, 0, "new")
    end
    local ok = revert_worktree(ctx, entry, table.concat(patches), function()
        return index_text == head_index.new_text or put(source, index_text, mode)
    end)
    if not ok then
        remark(source, three_models(ctx.root, entry))
        return false
    end
    remark(
        source,
        three_diffs(ctx.root, entry.path, head_work.old_text, index_text, reverted.old_text)
    )
    return true, nil, reverted
end

-- S and U: the index takes the worktree's or HEAD's side of the file whole,
-- staged content no hunk shows and the mode included. the move a rename made
-- stays staged either way; the panel row's keys own that
---@param source differ.git.HeadWorkSource
---@param model differ.DiffModel
---@param staged boolean
---@return boolean, boolean?
local function set_all(source, model, staged)
    local ctx, entry = source.ctx, source.entry
    local head_work, head_index, _, held, read_err = op_models(source)
    if not (head_work and head_index) then
        return unreadable(entry, read_err), true
    end
    if not drawn_current(ctx, model, head_work) then
        return false, true
    end
    local text = staged and head_work.new_text or head_work.old_text
    local mode, err = side_mode(ctx, entry, staged)
    if err then
        local lead = ("couldn't read %s's mode"):format(entry.path)
        notify(exec.with_stderr(lead, err), vim.log.levels.ERROR)
        return false, true
    end
    if text == head_index.new_text and not mode then
        return false
    end
    if not put(source, text, mode or held) then
        return false, true
    end
    remark(source, three_diffs(ctx.root, entry.path, head_work.old_text, text, head_work.new_text))
    return true
end

-- the `!` hunks hold staged content neither side shows, and U takes all of it. a
-- hunk u that refuses drops nothing: its refusal needs no prompt first. a `!` hunk's u
-- drops some of it only where the reading after costs less
---@param source differ.git.HeadWorkSource
---@param model differ.DiffModel
---@param idx integer|nil
---@return boolean
local function unheld(source, model, idx)
    local stage = require("differ.model.stage")
    local ctx, entry = source.ctx, source.entry
    if not idx then
        return hides_staged(ctx, entry)
    end
    -- an add is one hunk against an empty HEAD: u takes the entry out of the index,
    -- with a mode the file may not have
    if entry.x == "A" and live_mode_hidden(ctx, entry) then
        return true
    end
    local head_work, head_index, index_work = op_models(source)
    if not (head_work and head_index and index_work) then
        return true
    end
    local _, _, hidden_in = stage.marks_of(head_work, head_index, index_work)
    if not vim.tbl_contains(hidden_in or {}, idx) then
        return false
    end
    local hunk = model.hunks[idx]
    local text = stage.next_index(head_work, head_index, index_work, hunk, false)
    if not text then
        return false
    end
    local selection = stage.hunk_selection(hunk)
    local after = selected.checked(
        ctx.root,
        entry.path,
        head_work,
        head_index,
        index_work,
        selection,
        false,
        text
    )
    if not after then
        return false
    end
    local read, now = stage.reading(head_work, head_index.new_text), stage.reading(head_work, text)
    if not (read and now) then
        return true
    end
    return now.cost < read.cost
end

-- staging for a row shown as HEAD<->worktree. staging a hunk gives the index the
-- worktree's version of its lines, unstaging keeps every staged change except those;
-- each op reads the pairs once and re-marks from the text it wrote
---@param ctx differ.git.StagingCtx
---@param entry differ.FileEntry
---@param shown differ.DiffModel -- the row's HEAD<->worktree model, just built
---@return differ.view.Staging
local function diff_view_staging(ctx, entry, shown)
    local mode_change = false
    if entry.x ~= " " and entry.y ~= " " and mode_hidden(entry.modes) then
        mode_change = true
    end
    ---@type differ.view.Staging
    local staging = { marks = { old = {}, new = {} }, refresh = ctx.refresh }
    ---@type differ.git.HeadWorkSource
    local source = { ctx = ctx, entry = entry, staging = staging, mode_change = mode_change }

    -- the listing's blob: an op re-reads the live index before writing (op_models)
    local index ---@type differ.git.Blob|nil
    if entry.index_sha then
        index = content_ops.blob(ctx.root, entry.index_sha)
    end
    remark(source, three_models(ctx.root, entry, shown, index))
    staging.apply = function(model, hunk, reverse)
        return apply(source, model, hunk, reverse)
    end
    staging.apply_lines = function(model, selection, reverse)
        return apply_lines(source, model, selection, reverse)
    end
    staging.refuses_revert = function(model, idx)
        return refuses_revert(source, model, idx)
    end
    staging.revert = function(model, idx)
        return revert(source, model, idx)
    end
    staging.refuses_revert_lines = function(model, selection)
        return refuses_revert_lines(source, model, selection)
    end
    staging.revert_lines = function(model, selection)
        return revert_lines(source, model, selection)
    end
    staging.set_all = function(model, staged)
        return set_all(source, model, staged)
    end
    staging.unheld = function(model, idx)
        return unheld(source, model, idx)
    end
    return staging
end

-- visual s and u on an untracked file's whole-file staging, for a regular file. s's
-- first write adds the file to the index holding the selected lines alone
---@param ctx differ.git.StagingCtx
---@param entry differ.FileEntry
---@param staging differ.view.Staging
local function untracked_lines(ctx, entry, staging)
    local st = vim.uv.fs_lstat(ctx.root .. "/" .. entry.path)
    if not (st and st.type == "file") then
        return
    end
    ---@type differ.git.HeadWorkSource
    local source = { ctx = ctx, entry = entry, staging = staging, mode_change = false }
    staging.apply_lines = function(model, selection, reverse)
        return apply_lines(source, model, selection, reverse)
    end
end

return {
    diff_view_staging = diff_view_staging,
    untracked_lines = untracked_lines,
    hides_staged = hides_staged,
    select_refusal = select_refusal,
}
