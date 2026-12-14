-- moving content in and out of the index, and the paths one row's ops act on. the
-- whole-file keys and the diff view's hunk staging both write through here

local exec = require("differ.git.exec")
local rev = require("differ.git.rev")
local git, git_ok, notify = exec.git, exec.git_ok, exec.notify

local M = {}

-- git's mode for a submodule entry (a commit pointer)
M.GITLINK = "160000"

-- why discard refuses an entry, or nil: a staged deletion's copy on disk would be
-- overwritten, a submodule's checkout can't be moved, and an untracked repo would be
-- deleted with its history. the modes are HEAD's and the worktree's; `keys` is the set
-- of the surface the refusal shows on
---@param keys differ.KeymapSet
---@param entry differ.FileEntry
---@param old_mode? string
---@param new_mode? string
---@return string|nil
function M.discard_refusal(keys, entry, old_mode, new_mode)
    local submodule = old_mode == M.GITLINK or new_mode == M.GITLINK
    if not (entry.kept or submodule or entry.nested) then
        return nil
    end
    local help = require("differ.ui.help")
    local discard = help.key(keys, "discard")
    if not discard then
        return "discard is disabled"
    end
    if entry.kept then
        local msg = "%s would overwrite %s on disk; %s unstages the deletion instead"
        return msg:format(discard, entry.path, help.key(keys, "unstage"))
    end
    if entry.nested then
        return ("%s won't delete the git repository %s"):format(discard, entry.path)
    end
    return ("%s can't move the checkout inside the submodule %s"):format(discard, entry.path)
end

---@param path string
---@return string
local function nested_refusal(path)
    return ("%s is a git repository; git submodule add adds it as a submodule"):format(path)
end

-- why staging refuses an entry, or nil: `git add` would take an untracked repo in as
-- a bare gitlink, with no .gitmodules entry to clone it from
---@param entry differ.FileEntry
---@return string|nil
function M.stage_refusal(entry)
    if not entry.nested then
        return nil
    end
    return nested_refusal(entry.path)
end

---@param root string
---@param path string
---@return boolean ok
function M.stage(root, path)
    return git_ok({ "add", "--", path }, root, "stage")
end

---@param root string
---@param path string
---@return boolean ok
function M.unstage(root, path)
    return git_ok({ "reset", "-q", "HEAD", "--", path }, root, "unstage")
end

---@param root string
---@param path string
---@return boolean ok
function M.remove(root, path)
    return git_ok({ "rm", "-q", "--", path }, root, "delete")
end

-- resolve a conflict to one stage: check it out over the worktree file, then stage it.
-- checkout has no flag for the base stage
---@param root string
---@param path string
---@param side "ours"|"base"|"theirs"
---@return boolean ok
function M.take_side(root, path, side)
    local args = { "checkout", "--" .. side, "--", path }
    if side == "base" then
        args = { "checkout-index", "-f", "--stage=1", "--", path }
    end
    if not git_ok(args, root, "take " .. side) then
        return false
    end
    return M.stage(root, path)
end

-- write a conflicted file again with its conflict markers, from the stages; the index is
-- left unmerged
---@param root string
---@param path string
---@return boolean ok
function M.remerge(root, path)
    return git_ok(
        { "checkout", "-m", "--", path },
        root,
        "recreating the conflict markers in " .. path
    )
end

-- whether the submodule at `path` is checked out as its own repo. an uninitialised one is an
-- empty directory, where git would find the superproject instead
---@param root string
---@param path string
---@return boolean
function M.checked_out(root, path)
    return vim.uv.fs_lstat(root .. "/" .. path .. "/.git") ~= nil
end

-- whether the index resolves `path` to commit `oid` alone, else notify what it holds
---@param root string
---@param path string
---@param oid string
---@return boolean
local function staged_commit(root, path, oid)
    local listed, err = git({ "ls-files", "-s", "-z", "--", path }, root)
    if not listed then
        local lead = ("couldn't check %s is resolved to %s"):format(path, oid:sub(1, 7))
        notify(exec.with_stderr(lead, err), vim.log.levels.ERROR)
        return false
    end
    local entries = {}
    for mode, sha, stage in listed:gmatch("(%d+) (%x+) (%d)\t[^%z]*%z") do
        entries[#entries + 1] = { mode = mode, sha = sha, stage = stage }
    end
    local only = entries[1]
    if #entries == 1 and only.mode == M.GITLINK and only.sha == oid and only.stage == "0" then
        return true
    end
    local held = {}
    for _, e in ipairs(entries) do
        held[#held + 1] = ("%s %s stage %s"):format(e.mode, e.sha:sub(1, 7), e.stage)
    end
    local holds = "nothing"
    if #held > 0 then
        holds = table.concat(held, ", ")
    end
    local msg = "%s isn't resolved to %s: the index holds %s"
    notify(msg:format(path, oid:sub(1, 7), holds), vim.log.levels.ERROR)
    return false
end

-- resolve a submodule conflict to commit `oid`: check it out in the submodule and stage
-- it, or with no checkout, point the index entry at it. checkout --ours/--theirs exits 0
-- on a gitlink and changes nothing
---@param root string
---@param path string
---@param oid string
---@return boolean ok
function M.take_commit(root, path, oid)
    if not M.checked_out(root, path) then
        local spec = ("%s,%s,%s"):format(M.GITLINK, oid, path)
        if not git_ok({ "update-index", "--cacheinfo", spec }, root, "staging " .. path) then
            return false
        end
        return staged_commit(root, path, oid)
    end
    local what = "checkout in " .. path
    if not git_ok({ "checkout", "-q", oid }, root .. "/" .. path, what) then
        return false
    end
    if not M.stage(root, path) then
        return false
    end
    return staged_commit(root, path, oid)
end

-- repo-relative paths of untracked files, respecting .gitignore, in git's order. an
-- untracked repo keeps git's trailing slash
---@param root string
---@return string[] paths, string|nil err
function M.untracked(root)
    local out, err = git({ "ls-files", "--others", "--exclude-standard", "-z" }, root)
    if not out then
        return {}, err
    end
    return rev.parse_paths(out)
end

-- stage every change but an untracked repo, which stage_refusal turns away. `add -A`
-- takes one in as a gitlink, so it comes back out after; exec's --literal-pathspecs
-- rules out an exclude pathspec
---@param root string
---@return boolean ok
function M.stage_all(root)
    local untracked, err = M.untracked(root)
    if err then
        notify(exec.with_stderr("stage all failed", err), vim.log.levels.ERROR)
        return false
    end
    local nested = {} ---@type string[]
    for _, raw in ipairs(untracked) do
        local path, is_nested = rev.untracked_path(raw)
        if is_nested then
            nested[#nested + 1] = path
        end
    end
    local ok = git_ok({ "add", "-A" }, root, "stage all")
    local refused = {} ---@type string[]
    for _, path in ipairs(nested) do
        local out, rm_err =
            git({ "rm", "-q", "-f", "--cached", "--ignore-unmatch", "--", path }, root)
        if not out then
            local lead = ("%s is staged as a gitlink; unstaging it failed"):format(path)
            notify(exec.with_stderr(lead, rm_err), vim.log.levels.ERROR)
            ok = false
        else
            refused[#refused + 1] = nested_refusal(path)
        end
    end
    if #refused > 0 then
        notify(table.concat(refused, "\n"), vim.log.levels.WARN)
    end
    return ok
end

---@param root string
---@return boolean ok
function M.unstage_all(root)
    return git_ok({ "reset", "-q" }, root, "unstage all")
end

-- the stage-0 blob id at `at` and the mode `path` holds, from one listing; either is
-- nil where its path has no entry. `at` differs from `path` where a worktree rename
-- leaves the content at the old path
---@param root string
---@param at string
---@param path string
---@return string|nil sha, string|nil mode
function M.index_entry(root, at, path)
    local args = { "ls-files", "-s", "-z", "--", at }
    if path ~= at then
        args[#args + 1] = path
    end
    -- absent and failed both read as nil, and every caller refuses its write on nil
    local out = git(args, root)
    if not out then
        return nil
    end
    local sha, mode
    for m, s, stage, p in out:gmatch("(%d+) (%x+) (%d)\t([^%z]*)%z") do
        if p == at and stage == "0" then
            sha = s
        end
        if p == path and not mode then
            mode = m
        end
    end
    return sha, mode
end

-- point `path`'s index entry at `text`, giving it `mode` (nil where the caller's
-- listing found no entry): a blob write and an entry move, so there's no header to
-- compute and nothing that can half-apply. `text` must already be in index domain
-- (M.read runs the worktree side through the clean filter)
---@param root string
---@param path string
---@param text string
---@param mode string|nil
---@return boolean ok, string|nil sha  -- the blob written
function M.write_index(root, path, text, mode)
    if not mode then
        notify(("%s has no index entry to update"):format(path), vim.log.levels.ERROR)
        return false
    end
    local hashed = vim.system({ "git", "hash-object", "-w", "--stdin" }, {
        cwd = root,
        stdin = text,
    }):wait()
    if hashed.code ~= 0 or not hashed.stdout then
        notify(
            exec.with_stderr(("staging %s failed"):format(path), hashed.stderr),
            vim.log.levels.ERROR
        )
        return false
    end
    local sha = exec.chomp(hashed.stdout)
    local spec = ("%s,%s,%s"):format(mode, sha, path)
    if not git_ok({ "update-index", "--add", "--cacheinfo", spec }, root, "staging " .. path) then
        return false
    end
    return true, sha
end

-- the paths one entry's staging ops act on: a rename owns both ends of the move, a copy
-- only its new path. a staged rename the worktree then deleted is lettered D
---@param entry differ.FileEntry
---@return string[]
function M.entry_paths(entry)
    if (entry.status == "R" or entry.x == "R") and entry.previous_path then
        return { entry.path, entry.previous_path }
    end
    return { entry.path }
end

-- move every path an entry owns into or out of the index. the panel's file keys and the
-- diff view's whole-file staging share it
---@param root string
---@param entry differ.FileEntry
---@param staged boolean
---@return boolean ok
function M.set_staged(root, entry, staged)
    local ok = true
    for _, p in ipairs(M.entry_paths(entry)) do
        if not staged then
            ok = M.unstage(root, p) and ok
        elseif p == entry.previous_path then
            -- a staged move's old path is in neither the index nor the worktree, which
            -- `git add` refuses as a pathspec that matches nothing
            local drop = { "rm", "-q", "--cached", "--ignore-unmatch", "--", p }
            ok = git_ok(drop, root, "stage") and ok
        else
            ok = M.stage(root, p) and ok
        end
    end
    return ok
end

-- the path an entry's index entry sits at: a rename only the worktree has made (` R`)
-- leaves it at the old path, the new one holding an empty intent-to-add placeholder
---@param entry differ.FileEntry
---@return string
function M.index_path(entry)
    if entry.y == "R" and entry.previous_path then
        return entry.previous_path
    end
    return entry.path
end

-- bring a deleted file back: from HEAD for a staged deletion, which only HEAD still
-- has, else from the index, which holds any edits staged before the delete. a staged
-- deletion whose file is on disk would lose that copy, so it refuses
---@param keys differ.KeymapSet  -- the surface the refusal shows on
---@param root string
---@param entry differ.FileEntry
---@return boolean
function M.restore_deleted(keys, root, entry)
    local why = M.discard_refusal(keys, entry)
    if why then
        notify(why, vim.log.levels.WARN)
        return false
    end
    local cmd = entry.x == "D" and { "checkout", "HEAD", "--", entry.path }
        or { "checkout", "--", entry.path }
    local _, err = git(cmd, root)
    if err then
        notify(exec.with_stderr("restore failed", err), vim.log.levels.ERROR)
        return false
    end
    exec.reload_buffer(root, entry.path)
    return true
end

return M
