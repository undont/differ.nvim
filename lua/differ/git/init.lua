-- local git source: the runtime half of the diff source layer. resolves a
-- repo, turns a rev spec (rev.lua) into concrete old/new content, and opens a
-- view. local diffs are fast and offline, so reads run synchronously here: the
-- latency discipline is about the PR sidecar hot path, not local git.
-- pure parsing/grammar lives in git/rev.lua; this module only does I/O + wiring

local rev = require("differ.git.rev")
local cat_file = require("differ.git.cat_file")
local exec = require("differ.git.exec")
local index_ops = require("differ.git.index")
local operation_ops = require("differ.git.operation")
local notify, chomp, reload_buffer = exec.notify, exec.chomp, exec.reload_buffer
local git, git_raw, git_ok = exec.git, exec.git_raw, exec.git_ok
local set_staged, index_path = index_ops.set_staged, index_ops.index_path
local log = require("differ.git.log")
local watch = require("differ.git.watch")
local text_util = require("differ.util.text")
local fs_util = require("differ.util.fs")
local tab_util = require("differ.util.tab")
local open_session_tab, close_session_tab = tab_util.open_session, tab_util.close_session
local content_ops = require("differ.git.content")
local help = require("differ.ui.help")
local keymap = require("differ.util.keymap")
local HEAD, INDEX, WORKTREE = content_ops.HEAD, content_ops.INDEX, content_ops.WORKTREE
local read_file, raw_line = content_ops.read_file, content_ops.raw_line

local M = {}

M.read = content_ops.read
M.marker_size = content_ops.marker_size
M.merges_whole = content_ops.merges_whole

local GITLINK = index_ops.GITLINK
local ABSENT = "000000" -- the `diff --raw` mode of a side with no file

-- how long a network git call may block the editor; `wait()` has no budget of its own
M.fetch_timeout_ms = 20000

-- roots we've already reported conflicts for, cleared once a tree is clean
local notified = {} ---@type table<string, true>

-- report conflicts and point at the merge tool
---@param root string
---@param paths string[]
---@param rerouted boolean|nil
function M.notify_conflicts(root, paths, rerouted)
    if #paths == 0 then
        notified[root] = nil
        return
    end
    local files = #paths == 1 and "1 file" or (#paths .. " files")
    if rerouted then
        return notify(files .. " conflicted, opening the merge tool")
    end
    if notified[root] then
        return
    end
    notified[root] = true
    notify(files .. " conflicted; :Differ mergetool to resolve")
end

-- what a network call runs under. git prompts for credentials on the controlling
-- terminal, which under nvim is one nothing can be typed into, so prompting off turns
-- a hang into an error. read per call: the budget is settable
---@return { timeout: integer, env: table<string, string> }
local function fetch_opts()
    return { timeout = M.fetch_timeout_ms, env = { GIT_TERMINAL_PROMPT = "0" } }
end

---@type table<string, string>
local git_dirs = {}

-- repo root containing `path` (a file or directory), or nil if not in a repo. the same
-- read fills the root's git dir
---@param path string
---@return string|nil
function M.root(path)
    local dir = vim.fn.isdirectory(path) == 1 and path or vim.fs.dirname(path)
    local out = git({ "rev-parse", "--show-toplevel", "--absolute-git-dir" }, dir)
    if not out then
        return nil
    end
    local root, git_dir = out:match("^([^\n]+)\n([^\n]+)")
    if root then
        git_dirs[root] = git_dir
    end
    return root
end

-- the repo's current HEAD sha, or nil outside a repo
---@param root string
---@return string|nil
function M.head_sha(root)
    local out = git({ "rev-parse", "HEAD" }, root)
    return out and chomp(out) or nil
end

-- the repo's absolute git dir, or nil outside a repo. only found dirs are cached: a
-- directory outside a repo can become one
---@param root string
---@return string|nil
function M.git_dir(root)
    if git_dirs[root] then
        return git_dirs[root]
    end
    local out = git({ "rev-parse", "--absolute-git-dir" }, root)
    if not out then
        return nil
    end
    git_dirs[root] = chomp(out)
    return git_dirs[root]
end

-- does a local branch of this name already exist?
---@param root string
---@param ref string
---@return boolean|nil exists, string|nil err
local function has_branch(root, ref)
    return exec.git_succeeds({ "rev-parse", "--verify", "--quiet", "refs/heads/" .. ref }, root)
end

-- a fork PR's head branch lives on the contributor's repo, so origin carries it only
-- as refs/pull/<number>/head. fetch that and land on a local branch named for the head
-- ref, created only when it isn't there already: an existing one may hold local work,
-- and a stale one is what the session's head-mismatch warning is for. the branch fetch's
-- error is the one surfaced, since it names the ref the user actually asked for
---@param root string
---@param ref string
---@param number integer|nil
---@param fetch_err string  -- the failed branch fetch's stderr
---@return boolean ok, string|nil err
local function checkout_pull_ref(root, ref, number, fetch_err)
    if not number then
        return false, fetch_err
    end
    local _, perr =
        git({ "fetch", "origin", ("refs/pull/%d/head"):format(number) }, root, fetch_opts())
    if perr then
        return false, fetch_err
    end
    local exists, berr = has_branch(root, ref)
    if exists == nil then
        return false, berr
    end
    local args = { "checkout", "-b", ref, "FETCH_HEAD" }
    if exists then
        args = { "checkout", ref }
    end
    local _, cerr = git(args, root)
    if cerr then
        return false, cerr
    end
    return true
end

-- check out a PR's head branch locally (client-side action): fetch the ref from
-- origin, then check it out. fetch first so the branch exists even before its first
-- local pull; if a local branch of that name already tracks the ref, checkout lands on
-- it. origin has no such branch for a cross-repo (fork) PR, so that fetch fails and the
-- pull ref is the fallback. returns true on success, or false + the git stderr to surface
---@param root string
---@param ref string  -- the PR head branch name (head_ref)
---@param number integer|nil  -- the PR number; enables the fork fallback
---@return boolean ok, string|nil err
function M.checkout(root, ref, number)
    if not rev.valid_ref(ref) then
        return false, ("unsafe branch name, refusing to run git: %s"):format(ref)
    end
    local _, ferr = git({ "fetch", "origin", ref }, root, fetch_opts())
    if ferr then
        return checkout_pull_ref(root, ref, number, ferr)
    end
    local _, cerr = git({ "checkout", ref }, root)
    if cerr then
        return false, cerr
    end
    return true
end

-- resolve an unresolved merge_base ref to a concrete rev; other refs pass through.
-- returns nil on failure (e.g. unrelated histories), with a notification
---@param ref differ.git.Ref
---@param root string
---@return differ.git.Ref|nil
local function resolve_ref(ref, root)
    if ref.kind ~= "merge_base" then
        return ref
    end
    local out, err = git({ "merge-base", ref.base, ref.head }, root)
    if not out then
        local lead = ("no merge-base between %s and %s"):format(ref.base, ref.head)
        notify(exec.with_stderr(lead, err), vim.log.levels.ERROR)
        return nil
    end
    return { kind = "rev", rev = chomp(out), label = ref.label }
end

-- one present conflict stage's full content for `relpath`: 1=base, 2=ours, 3=theirs.
-- an absent stage (a modify/delete conflict has no :2:/:3:) fails, so callers read only
-- the stages M.stages lists
---@param root string
---@param relpath string
---@param stage 1|2|3
---@return string|nil text, string|nil err
function M.read_stage(root, relpath, stage)
    return git_raw({ "show", (":%d:"):format(stage) .. relpath }, root)
end

-- each present index stage's file mode and object id for `relpath`, by stage number
---@param root string
---@param relpath string
---@return table<integer, { mode: string, oid: string }>|nil entries, string|nil err
function M.stages(root, relpath)
    local listed, err = git({ "ls-files", "-s", "--", relpath }, root)
    if not listed then
        return nil, err
    end
    local entries = {}
    for mode, oid, stage in listed:gmatch("(%d+) (%x+) (%d)\t") do
        entries[tonumber(stage)] = { mode = mode, oid = oid }
    end
    return entries
end

-- whether the worktree holds `relpath` as a symlink
---@param root string
---@param relpath string
---@return boolean
function M.is_symlink(root, relpath)
    local st = vim.uv.fs_lstat(root .. "/" .. relpath)
    return st ~= nil and st.type == "link"
end

-- the subject of commit `oid` in the submodule at `relpath`, or nil when it isn't checked
-- out or doesn't have the commit
---@param root string
---@param relpath string
---@param oid string
---@return string|nil
function M.commit_subject(root, relpath, oid)
    if not index_ops.checked_out(root, relpath) then
        return nil
    end
    local out = git({ "log", "-1", "--format=%s", oid }, root .. "/" .. relpath)
    if not out or chomp(out) == "" then
        return nil
    end
    return chomp(out)
end

-- re-merge the three stage texts and return the result in diff3 conflict style (a base
-- slab between ||||||| and =======), whatever the user's merge.conflictStyle is. used to
-- recover base slabs when the worktree markers omit them (the default `merge` style).
-- git merge-file works on paths, so the stages go through temp files; a >0 exit is the
-- conflict count (expected), only a 255 exit is real trouble and returns nil
---@param ours_text string
---@param base_text string
---@param theirs_text string
---@param size integer  -- conflict marker length
---@return string|nil
function M.merge_file_diff3(ours_text, base_text, theirs_text, size)
    local paths = {}
    local function tmp(text)
        local p = vim.fn.tempname()
        local fd = io.open(p, "wb")
        if not fd then
            return nil
        end
        paths[#paths + 1] = p
        fd:write(text)
        fd:close()
        return p
    end
    local ours, base, theirs = tmp(ours_text), tmp(base_text), tmp(theirs_text)
    local out
    if ours and base and theirs then
        -- no text=true: it would strip the CRs git keeps, so a CRLF base slab would no
        -- longer match the :1: stage the input column locates it against
        local cmd =
            { "git", "merge-file", "-p", "--diff3", "--marker-size=" .. size, ours, base, theirs }
        local res = vim.system(cmd):wait()
        if res.code ~= 255 then
            out = res.stdout
        end
    end
    for _, p in ipairs(paths) do
        os.remove(p)
    end
    return out
end

-- repo-relative paths of the unmerged (conflicted) files, in git's order. diff-files,
-- since `git diff` writes refreshed stat data back to the index, which wakes the
-- session's git-dir watcher
---@param root string
---@return string[]|nil paths, string|nil err
function M.conflicted(root)
    local out, err = git({ "diff-files", "--name-only", "--diff-filter=U", "-z" }, root)
    if not out then
        return nil, err
    end
    return rev.parse_unmerged(out)
end

---@param err string|nil  -- a failed M.conflicted's
function M.report_conflicts_err(err)
    notify(exec.with_stderr("couldn't list conflicts", err), vim.log.levels.ERROR)
end

M.operation, M.operation_label = operation_ops.current, operation_ops.label
M.operation_theirs = operation_ops.theirs_name

M.untracked = index_ops.untracked

-- untracked line counts, keyed by repo path and invalidated by the file's own
-- mtime/size. every panel build and every refresh asks for all of them at once, and
-- a file that hasn't moved can't have a different count. wiped wholesale past a cap
-- rather than evicted one by one: the live set is whatever the panel lists, so a
-- table this size is a session that has walked many repos, not a working set
local untracked_counts, untracked_cached = {}, 0
local UNTRACKED_CACHE_MAX = 4096

-- an untracked file has no diff to numstat, so every line reads as an addition;
-- binary content counts as 0, matching how numstat's `-` markers already read
-- binary tracked changes as 0/0. read raw rather than through the clean filter
-- (M.read): eol conversion can't change how many lines there are, and the filter
-- costs three git processes and a loose blob per `\r`-carrying file
---@param root string
---@param relpath string
---@return integer
local function untracked_additions(root, relpath)
    local abs = root .. "/" .. relpath
    local st = (vim.uv or vim.loop).fs_stat(abs)
    if not st then
        return 0
    end
    local key = root .. "\0" .. relpath
    local stamp = ("%d.%d:%d"):format(st.mtime.sec, st.mtime.nsec, st.size)
    local hit = untracked_counts[key]
    if hit and hit.stamp == stamp then
        return hit.additions
    end
    local content = read_file(abs)
    local additions = 0
    if content and not text_util.is_binary(content) then
        additions = #text_util.to_lines(content)
    end
    if untracked_cached >= UNTRACKED_CACHE_MAX then
        untracked_counts, untracked_cached = {}, 0
    end
    if not hit then
        untracked_cached = untracked_cached + 1
    end
    untracked_counts[key] = { stamp = stamp, additions = additions }
    return additions
end

-- list changed files for a resolved source (used by the picker/panel). rev.source is
-- pure and can't tell a real ref from a typo, so this is the first call that finds
-- out: git's stderr rides along, else a typo reads as an empty change set
---@param source differ.git.Source
---@param root string
---@return differ.git.ChangedFile[] files, string|nil err
function M.changed_files(source, root)
    local args = { "diff", "--name-status", "-z" }
    vim.list_extend(args, rev.diff_args(source))
    local out, err = git(args, root)
    if not out then
        return {}, err
    end
    return rev.parse_name_status(out)
end

-- the commits behind a history request, newest first, plus git's stderr when the
-- run failed. a path with no history exits clean with no output, so an empty list
-- and no error is "nothing to show" rather than a failure. pure arg-building/parsing
-- live in git/log.lua
---@param root string
---@param opts differ.git.LogOpts
---@return differ.git.Commit[] commits, string|nil err
function M.log_commits(root, opts)
    local out, err = git(log.log_args(opts), root)
    return log.parse_log(out or ""), err
end

-- the "old" side for a commit's own diff: its first parent, or the empty tree when
-- it's a root commit (so the commit lists/reads as pure adds). history
---@param root string
---@param sha string
---@return differ.git.Ref|nil parent, string|nil err
local function parent_or_empty(root, sha)
    local has_parent, err =
        exec.git_succeeds({ "rev-parse", "--verify", "--quiet", sha .. "^" }, root)
    if has_parent == nil then
        return nil, err
    end
    if has_parent then
        return { kind = "rev", rev = sha .. "^", label = sha:sub(1, 7) .. "^" }
    end
    local empty, empty_err = exec.empty_tree(root)
    if not empty then
        return nil, empty_err
    end
    return { kind = "rev", rev = empty, label = "(root)" }
end

-- the commits in a rev-range, newest first, for branch-range history (dp).
-- `--no-merges` drops merge commits; a symmetric `a...b` range adds `--right-only`
-- to keep only the right side (the branch's own commits), mirroring the dp flow
---@param root string
---@param range string
---@return differ.git.Commit[] commits, string|nil err
function M.range_commits(root, range)
    local extra = vim.split(range, "%s+", { trimempty = true })
    extra[#extra + 1] = "--no-merges"
    if range:find("...", 1, true) then
        extra[#extra + 1] = "--right-only"
    end
    return M.log_commits(root, { extra = extra })
end

-- the files one commit changed, as panel FileEntry[] with +N -M counts (range
-- history): the commit diffed against its parent (or the empty tree for a root commit)
---@param root string
---@param sha string
---@return differ.FileEntry[] entries, string|nil err
function M.commit_files(root, sha)
    local parent, err = parent_or_empty(root, sha)
    if not parent then
        return {}, err
    end
    local source = {
        old = parent,
        new = { kind = "rev", rev = sha, label = sha:sub(1, 7) },
    }
    -- the sha came from git's own log, so there's no revspec here to mistype
    return M.file_entries(source, root)
end

-- resolve a source's refs to concrete revs (merge_base -> rev). returns nil if a
-- merge-base can't be found. do this once per source, then open each file against
-- the result; the picker and panel both share it
---@param source differ.git.Source
---@param root string
---@return differ.git.Source|nil
function M.resolve(source, root)
    local old = resolve_ref(source.old, root)
    local new = resolve_ref(source.new, root)
    if not (old and new) then
        return nil
    end
    return { old = old, new = new }
end

-- build a DiffModel for one changed file under an already-resolved source.
-- renames read the old side from `previous_path`; an absent side reads as empty, and a
-- side that fails to read builds an empty model whose notice says why.
-- `head` (the current branch) rides along for the synthetic buffer's statusline.
-- an index side reads `index_sha` when given: a listing's blob, so display only
---@param source differ.git.Source -- resolved (no merge_base refs)
---@param root string
---@param file { path: string, previous_path?: string, index_sha?: string }
---@param head string|nil
---@return differ.DiffModel
function M.model(source, root, file, head)
    local old_path = file.previous_path or file.path
    ---@param ref differ.git.Ref
    ---@param path string
    ---@return string text, string|nil err
    local function side(ref, path)
        if ref.kind == "index" and file.index_sha then
            local blob = content_ops.blob(root, file.index_sha)
            if not blob then
                return ""
            end
            return blob.text
        end
        local text, err = M.read(ref, root, path)
        if err then
            return "", err
        end
        return text or ""
    end
    local old_text, old_err = side(source.old, old_path)
    local new_text, new_err = side(source.new, file.path)
    local err = old_err or new_err
    if err then
        old_text, new_text = "", ""
    end
    local model = require("differ.model.diff").build({
        path = file.path,
        old_rev = source.old.label,
        new_rev = source.new.label,
        old_text = old_text,
        new_text = new_text,
        head = head,
        root = root,
    })
    model.notice = err
    return model
end

-- who wrote `sha`, when, its parents and full message, for the history details float.
-- nil when the read failed, which is reported
---@param root string
---@param sha string
---@return differ.git.CommitDetails|nil
function M.commit_details(root, sha)
    local out, err = git(log.details_args(sha), root)
    local details = out and log.parse_details(out)
    if not details then
        local lead = ("couldn't read %s's details"):format(sha:sub(1, 7))
        notify(exec.with_stderr(lead, err), vim.log.levels.ERROR)
        return nil
    end
    return details
end

-- the current branch name (for the buffer statusline), or nil on a detached HEAD
---@param root string
---@return string|nil
function M.head_branch(root)
    local why = "a label only; HEAD is unborn before the first commit"
    local name = chomp(exec.git_or_empty({ "rev-parse", "--abbrev-ref", "HEAD" }, root, why))
    if name == "" or name == "HEAD" then
        return nil
    end
    return name
end
local head_branch = M.head_branch

-- what one refresh read, shared by the change signature and the panel footer
---@class differ.git.Reads
---@field head? string -- the HEAD commit, nil on an unborn branch
---@field branch? string -- nil on a detached HEAD
---@field status? string -- raw STATUS_ARGS output, part of the change signature

---@class differ.git.ExternalRead -- a watcher refresh's background read
---@field sections differ.panel.Section[]
---@field reads differ.git.Reads
---@field err? string -- the listing's
---@field conflicted? string[] -- nil when unread
---@field conflicts_err? string

-- every worktree status read. its output is part of the change signature, so every
-- signature producer reads this same format. `--no-ahead-behind` skips the upstream
-- revision walk
local STATUS_ARGS = { "status", "--porcelain=v2", "--branch", "--no-ahead-behind", "-z", "-uall" }

-- a status read off the write path skips the opportunistic index refresh: taking
-- index.lock for it fires the session's git-dir watcher, whose refresh reads status again
local READ_OPTS = { env = { GIT_OPTIONAL_LOCKS = "0" } }

-- a STATUS_ARGS read as the change signature takes it: HEAD's sha stays, the branch
-- name and its upstream go, so a fetch or a branch switch at HEAD isn't a change
---@param status string
---@return string
local function signature_status(status)
    return (
        status:gsub("# branch%.(%a+) [^%z]*%z", function(key)
            if key ~= "oid" then
                return ""
            end
        end)
    )
end

-- the worktree's status entries and what the read carries for the refresh's reads.
-- `listing` is a STATUS_ARGS read already taken in this action
---@param root string
---@param listing? string
---@return differ.git.StatusEntry[] entries, differ.git.Reads reads, string|nil err
local function read_status(root, listing)
    local out, err = listing, nil
    if not out then
        out, err = git(STATUS_ARGS, root, READ_OPTS)
    end
    local entries, sha, branch = rev.parse_status(out or "")
    return entries, { head = sha, branch = branch, status = out }, err
end

-- the "Showing changes for:" footer label: the user's rev spec, or the resolved HEAD
-- commit for the default uncommitted view (mirrors diffview). `reads` are the
-- refresh's, which already carry HEAD
---@param args string[]
---@param reads? differ.git.Reads
---@return string|nil
local function footer_label(args, reads)
    if #args == 0 then
        if not reads then
            return nil
        end
        return reads.head
    elseif #args == 2 then
        return args[1] .. ".." .. args[2]
    end
    return table.concat(args, " ")
end

-- open the diff for one changed file under an already-resolved source
---@param source differ.git.Source
---@param root string
---@param file differ.git.ChangedFile
---@return differ.View
function M.open_file(source, root, file)
    return require("differ").diff_model(M.model(source, root, file))
end

-- parse a `git diff --numstat -z [...]` run into a path -> counts map
---@param args string[] -- extra args after `diff --numstat -z`
---@param root string
---@return table<string, { additions: integer, deletions: integer }>
local function numstat(args, root)
    local full = { "diff", "--numstat", "-z" }
    vim.list_extend(full, args)
    return rev.parse_numstat(
        exec.git_or_empty(full, root, "counts decorate rows another read listed")
    )
end

-- HEAD<->worktree counts through diff-index, which never writes the index (see
-- M.conflicted). plumbing ignores diff.renames, so `renames` carries it
---@param root string
---@param renames boolean
---@return table<string, { additions: integer, deletions: integer }>
local function head_numstat(root, renames)
    local pairing = "-M"
    if not renames then
        pairing = "--no-renames"
    end
    local base = exec.base(root)
    if not base then
        return {}
    end
    local args = { "diff-index", "--numstat", "-z", pairing, base }
    return rev.parse_numstat(
        exec.git_or_empty(args, root, "counts decorate rows another read listed")
    )
end

-- whether `git diff` pairs renames in `root`: diff.renames, on unless set false.
-- `copies` fails the bool read and counts as on
---@param root string
---@return boolean
local function diff_renames(root)
    -- exit 1 is unset
    local out = git({ "config", "--get", "--type=bool", "diff.renames" }, root)
    return not (out and vim.trim(out) == "false")
end

-- the change set as panel FileEntry records: one flat list with `+N -M` counts,
-- used for rev-pair sources. working-tree sources use status_sections instead.
-- `git diff` never lists untracked files regardless of the refs passed to it, so
-- a worktree new-side (branch total, `:Differ <rev>`, ...) unions them in here,
-- with a real line count (see untracked_additions) so they carry their weight in
-- the panel's --stat totals. no overlap to dedupe: untracked means absent from
-- the index, which `changed_files` always reads through, so the two lists are
-- disjoint
---@param source differ.git.Source -- resolved
---@param root string
---@return differ.FileEntry[] entries, string|nil err
function M.file_entries(source, root)
    local files, err = M.changed_files(source, root)
    if err then
        return {}, err -- a failed listing isn't an empty one; the caller reports it
    end
    local counts = numstat(rev.diff_args(source), root)
    local out = {}
    for _, f in ipairs(files) do
        local c = counts[f.path] or {}
        out[#out + 1] = {
            path = f.path,
            status = f.status,
            additions = c.additions or 0,
            deletions = c.deletions or 0,
            previous_path = f.previous_path,
        }
    end
    if source.new.kind == "worktree" then
        local untracked, untracked_err = M.untracked(root)
        if untracked_err then
            return {}, untracked_err
        end
        for _, listed in ipairs(untracked) do
            local path, nested = rev.untracked_path(listed)
            local additions = 0
            if not nested then
                additions = untracked_additions(root, path)
            end
            out[#out + 1] = {
                path = path,
                status = "?",
                additions = additions,
                deletions = 0,
                nested = nested,
            }
        end
    end
    return out
end

-- a porcelain entry's section and the letter its row shows. the section comes from
-- which of the index (X) and the worktree (Y) hold a change; the letter is the change
-- the row's HEAD<->worktree diff shows
---@param s { x: string, y: string }
---@return string section, string status
local function row_of(s)
    if s.x == "?" then
        return "Untracked", "?"
    end
    if s.x == "U" or s.y == "U" or (s.x == s.y and (s.x == "A" or s.x == "D")) then
        return "Conflicts", "U"
    end
    if s.y == " " then
        return "Staged", s.x
    end
    if s.x == " " then
        return "Unstaged", s.y
    end
    if s.y == "D" and s.x ~= "A" then
        return "Partial", "D"
    end
    return "Partial", s.x
end

-- the worktree's porcelain entries, the set of paths it lists as untracked, and the
-- reads they came from
---@param root string
---@param listing? string
---@return differ.git.StatusEntry[] entries, table<string, boolean> untracked, string|nil err, differ.git.Reads reads
local function porcelain(root, listing)
    local entries, reads, err = read_status(root, listing)
    local untracked = {}
    for _, s in ipairs(entries) do
        if s.x == "?" then
            untracked[s.path] = true
        end
    end
    return entries, untracked, err, reads
end

-- what a row leaves to review, from the two status letters: a conflict is the merge
-- tool's, and the panel's review walk steps past it
---@param x string  -- index side
---@param y string  -- worktree side
---@param status string
---@return differ.panel.Review
local function review_state(x, y, status)
    if status == "U" then
        return "conflict"
    end
    if x == " " or x == "?" then
        return "unstaged"
    end
    if y == " " then
        return "staged"
    end
    return "partial"
end

-- a panel row for porcelain entry `s`, lettered `status` and counted from `counts`
---@param s differ.git.StatusEntry
---@param status string
---@param counts table<string, { additions: integer, deletions: integer }>
---@param untracked table<string, boolean>
---@return differ.FileEntry
local function status_row(s, status, counts, untracked)
    local c = counts[s.path] or {}
    return {
        path = s.path,
        status = status,
        review = review_state(s.x, s.y, status),
        additions = c.additions or 0,
        deletions = c.deletions or 0,
        x = s.x,
        y = s.y,
        previous_path = s.previous_path,
        kept = (s.x == "D" and untracked[s.path]) or nil,
        nested = s.nested,
        modes = s.modes,
        index_sha = s.index_sha,
    }
end

-- working-tree status as panel sections: Staged / Partial / Unstaged / Untracked
-- (slice B). git status compares HEAD/index/worktree, so it only models the
-- default HEAD-vs-worktree source; rev-pair sources use file_entries instead.
-- every changed path takes one row, counted against HEAD since that is the diff it
-- opens. a staged deletion counts against the index: porcelain lists a file removed
-- from the index but still on disk twice (`D ` and `??`), and its one row is the
-- deletion, marked `kept`. empty sections are dropped by the caller. `reads` are what
-- the rows came from. `listing` is a STATUS_ARGS read already taken in this action;
-- `renames` is diff.renames (default on)
---@param root string
---@param listing? string
---@param renames? boolean
---@return differ.panel.Section[] sections, string|nil err, differ.git.Reads reads
function M.status_sections(root, listing, renames)
    local entries, untracked, err, reads = porcelain(root, listing)
    local head_counts = head_numstat(root, renames ~= false)
    local removed = {}
    for _, s in ipairs(entries) do
        if s.x == "D" then
            removed[s.path] = true
        end
    end
    local staged_counts = {}
    if next(removed) then
        staged_counts = numstat({ "--cached" }, root)
    end
    local rows = { Conflicts = {}, Staged = {}, Partial = {}, Unstaged = {}, Untracked = {} }
    for _, s in ipairs(entries) do
        if not (s.x == "?" and removed[s.path]) then
            local section, status = row_of(s)
            local counts = s.x == "D" and staged_counts or head_counts
            local row = status_row(s, status, counts, untracked)
            if status == "?" and not s.nested then
                row.additions = untracked_additions(root, s.path)
            end
            local list = rows[section]
            list[#list + 1] = row
        end
    end
    local sections = {
        { title = "Conflicts", entries = rows.Conflicts },
        { title = "Staged", entries = rows.Staged },
        { title = "Partial", entries = rows.Partial },
        { title = "Unstaged", entries = rows.Unstaged },
        { title = "Untracked", entries = rows.Untracked },
    }
    return sections, err, reads
end

-- the rows a commit would take, as one section: every path the index changes, counted
-- and lettered against HEAD. conflicts and untracked files hold nothing to commit
---@param root string
---@param listing? string -- a STATUS_ARGS read already taken in this action
---@return differ.panel.Section[] sections, string|nil err, differ.git.Reads reads
function M.staged_sections(root, listing)
    local entries, untracked, err, reads = porcelain(root, listing)
    local counts = numstat({ "--cached" }, root)
    local rows = {}
    for _, s in ipairs(entries) do
        local section = row_of(s)
        if section ~= "Untracked" and section ~= "Conflicts" and s.x ~= " " then
            rows[#rows + 1] = status_row(s, s.x, counts, untracked)
        end
    end
    return { { title = "Staged changes", entries = rows } }, err, reads
end

-- file-level staging ops driven from the panel (slice C); each is whole-file
-- and operates on the repo root. hunk-level staging stays in the diff view

-- the index ops the panel's file keys and the merge tool drive
M.stage, M.unstage = index_ops.stage, index_ops.unstage
M.remove, M.take_side, M.take_commit = index_ops.remove, index_ops.take_side, index_ops.take_commit
M.checked_out, M.remerge = index_ops.checked_out, index_ops.remerge
M.stage_all, M.unstage_all = index_ops.stage_all, index_ops.unstage_all

-- reverse-apply a single-hunk patch to the worktree, atomically. `--unidiff-zero`
-- because the patch carries no context (built straight from the hunk model). never
-- `--index` (index and worktree at once), which checks the whole path is in sync and so
-- refuses on any file that has changes on the other side, hunk-unrelated ones included;
-- a revert that must reach both writes the index separately. git apply is atomic, so a
-- non-applying patch fails cleanly with stderr rather than half-writing. the index is
-- never patched: staging works out the content it should hold and writes it whole
---@param root string
---@param text string  -- the unified diff to reverse
---@param check? boolean  -- only test that it applies, writing nothing
---@return boolean ok, string|nil err
function M.revert_patch(root, text, check)
    local cmd = { "git", "apply", "--unidiff-zero", "--whitespace=nowarn", "--reverse" }
    if check then
        cmd[#cmd + 1] = "--check"
    end
    cmd[#cmd + 1] = "-"
    local res = vim.system(cmd, { cwd = root, stdin = text, text = true }):wait()
    if res.code ~= 0 then
        return false, res.stderr
    end
    return true
end

-- git_ok's counterpart for the one discard path that isn't a git call
---@param abs string
---@return boolean ok
local function remove_ok(abs)
    local ok, err = os.remove(abs)
    -- a file already gone from disk is as discarded as one removed here
    if not ok and (vim.uv or vim.loop).fs_lstat(abs) then
        notify(exec.with_stderr("discard failed", err), vim.log.levels.ERROR)
        return false
    end
    return true
end

-- past this many pathspec bytes a live read lists the whole worktree, short of the
-- argv limit
local PATHSPEC_BYTES = 64 * 1024

-- each entry's porcelain line as git reports it now, from one status read; an entry
-- whose path has no changes left has none, and a failed read is nil with git's stderr.
-- the panel's entries are a snapshot, which an op or the confirm before it can leave
-- behind
---@param root string
---@param entries differ.FileEntry[]
---@return table<differ.FileEntry, differ.git.StatusEntry>|nil rows, string|nil err
local function live_rows(root, entries)
    local paths, bytes = {}, 0
    for _, entry in ipairs(entries) do
        -- git pairs a rename only with both paths in the pathspec; with one it reports an add
        for _, path in ipairs({ entry.path, entry.previous_path }) do
            paths[#paths + 1] = path
            bytes = bytes + #path + 1
        end
    end
    local args = { unpack(STATUS_ARGS) }
    if bytes <= PATHSPEC_BYTES then
        args[#args + 1] = "--"
        vim.list_extend(args, paths)
    end
    local out, err = git(args, root)
    if not out then
        return nil, err or ""
    end
    local by_path = {} ---@type table<string, differ.git.StatusEntry[]>
    for _, s in ipairs(rev.parse_status(out)) do
        by_path[s.path] = by_path[s.path] or {}
        table.insert(by_path[s.path], s)
    end
    local rows = {}
    for _, entry in ipairs(entries) do
        for _, s in ipairs(by_path[entry.path] or {}) do
            -- a kept deletion's copy on disk is its own `??` line, and not this row's status
            if not (s.x == "?" and entry.kept) then
                rows[entry] = s
                break
            end
        end
    end
    return rows
end

-- the entry's porcelain line as git reports it now, or nil when the path has no changes
-- left. a failed read is nil with git's stderr
---@param root string
---@param entry differ.FileEntry
---@return differ.git.StatusEntry|nil row, string|nil err
local function live_row(root, entry)
    local rows, err = live_rows(root, { entry })
    if not rows then
        return nil, err
    end
    return rows[entry]
end

-- a row's status letter as its panel lists it
---@param s differ.git.StatusEntry
---@param preview? boolean  -- lettered by its index side, as the commit preview lists it
---@return string
local function row_status(s, preview)
    if preview then
        return s.x
    end
    return (select(2, row_of(s)))
end

-- the entries `drops` says an s/S or u/U loses content from, each judged on its letters
-- as git reports them now: the listing can predate a change made outside differ. a
-- failed read counts every entry, so the op asks
---@param root string
---@param entries differ.FileEntry[]
---@param drops fun(entry: differ.FileEntry): boolean
---@param preview? boolean  -- the entries are lettered by their index side
---@return table<differ.FileEntry, true>
local function drops_now(root, entries, drops, preview)
    local dropping = {}
    local live = live_rows(root, entries)
    for _, entry in ipairs(entries) do
        local now = live and live[entry]
        if not live then
            dropping[entry] = true
        elseif now then
            local current = vim.tbl_extend("force", entry, {
                x = now.x,
                y = now.y,
                status = row_status(now, preview),
            })
            if drops(current) then
                dropping[entry] = true
            end
        end
    end
    return dropping
end

-- the entry's status as git reports it now, read from the side of the file the entry
-- came from, or nil when the path has no changes left. a failed read is nil with git's
-- stderr
---@param root string
---@param entry differ.FileEntry
---@param preview? boolean  -- the entry is lettered by its index side, as the commit preview lists it
---@return string|nil status, string|nil err
local function live_status(root, entry, preview)
    local s, err = live_row(root, entry)
    if not s then
        return nil, err
    end
    return row_status(s, preview)
end

-- the notice a zero-hunk entry opens on, or nil when it's stale (committed, staged
-- away or reverted outside differ) and the caller should re-source instead. a failed
-- read opens on git's error
---@param root string
---@param entry differ.FileEntry
---@param model differ.DiffModel
---@param args string[]|nil  -- names the entry's pair for `diff --raw`; nil when that read failed
---@param args_err? string
---@return string|nil
local function empty_notice(root, entry, model, args, args_err)
    local reason = require("differ.model.diff").empty_reason(model)
    local empty_or_not = reason == "empty" and "Empty file" or "No content change"
    local unread = ("Couldn't read %s's change"):format(entry.path)
    if entry.status == "?" then
        local status, err = live_status(root, entry)
        if err then
            return exec.with_stderr(unread, err)
        end
        if status ~= entry.status then
            return nil
        end
        if entry.nested then
            return "Untracked git repository"
        end
        return empty_or_not
    end
    if not args then
        return exec.with_stderr(unread, args_err)
    end
    local out, err = raw_line(root, args, entry)
    if err then
        return exec.with_stderr(unread, err)
    end
    if not out then
        -- a row changed on both sides whose worktree is back to HEAD: the staged change
        -- is real, it just has no HEAD<->worktree diff to show
        if entry.x ~= " " and entry.y ~= " " then
            local staged, cached_err = raw_line(root, { "--cached" }, entry)
            if cached_err then
                return exec.with_stderr(unread, cached_err)
            end
            if staged then
                return "Staged changes the worktree has put back"
            end
        end
        -- status lists a clean-filtered file whose cleaned content matches the index
        if content_ops.has_clean_attr(root, entry.path) then
            local status, status_err = live_status(root, entry)
            if status_err then
                return exec.with_stderr(unread, status_err)
            end
            if status then
                return "No change after the clean filter"
            end
        end
        return nil
    end
    if (entry.status == "R" or entry.status == "C") and entry.previous_path then
        return ("Renamed from %s, content unchanged"):format(entry.previous_path)
    end
    local old_mode, new_mode = rev.parse_raw_modes(out)
    -- a gitlink has no blob behind it (`git show :path` fails), so both sides read
    -- empty however the pointer moved.
    if old_mode == GITLINK or new_mode == GITLINK then
        if old_mode ~= GITLINK then
            return "Submodule added"
        elseif new_mode ~= GITLINK then
            return "Submodule removed"
        end
        return "Submodule commit changed"
    end
    local both = old_mode ~= nil and new_mode ~= nil and old_mode ~= ABSENT and new_mode ~= ABSENT
    if both and old_mode ~= new_mode then
        return ("Mode changed %s → %s"):format(old_mode, new_mode)
    end
    return empty_or_not
end

-- why dw has no local view for `entry`: a staged edit or move then deleted on disk has
-- one change on top, its deletion, which the whole change already stages
---@param keys differ.KeymapSet  -- the surface the reason shows on
---@param entry differ.FileEntry
---@return string
local function no_local_reason(keys, entry)
    if entry.y == "D" and (entry.x == "M" or entry.x == "R") then
        local msg = "%s's only local change is its deletion, which %s stages here"
        return msg:format(entry.path, help.key(keys, "stage"))
    end
    return "only a partly staged file has a local view"
end

-- whether X on a worktree row brings the file back as staged: an edit or move staged
-- and then deleted on disk, whose staged version nothing else holds
---@param entry differ.FileEntry
---@return boolean
local function restores_staged(entry)
    return entry.y == "D" and (entry.x == "M" or entry.x == "R")
end

-- every path of a submodule HEAD<->worktree changes, both sides of a rename, or nil when
-- the read failed. no pathspec, which would split rename pairs
---@param root string
---@return table<string, true>|nil
local function gitlink_paths(root)
    -- nil makes X refuse: it can't tell what's a submodule
    local base = exec.base(root)
    if not base then
        return nil
    end
    local out = git({ "diff", "--raw", "-z", base }, root)
    if not out then
        return nil
    end
    local paths = {}
    for _, f in ipairs(rev.parse_raw(out)) do
        if f.old_mode == GITLINK or f.new_mode == GITLINK then
            paths[f.path] = true
            if f.previous_path then
                paths[f.previous_path] = true
            end
        end
    end
    return paths
end

-- whether `entry` is a submodule HEAD<->worktree changes, looked up in `gitlinks` when
-- given, else read with its own diff. a failed read is false with git's stderr
---@param root string
---@param entry differ.FileEntry
---@param gitlinks? table<string, true>
---@return boolean, string|nil err
local function is_gitlink(root, entry, gitlinks)
    if not gitlinks then
        local line, err = content_ops.head_raw_line(root, entry)
        if err then
            return false, err
        end
        if not line then
            return false
        end
        local old_mode, new_mode = rev.parse_raw_modes(line)
        return old_mode == GITLINK or new_mode == GITLINK
    end
    if gitlinks[entry.path] then
        return true
    end
    return entry.previous_path ~= nil and gitlinks[entry.previous_path] == true
end

-- why X refuses an entry, or nil. a restore-as-staged row takes nothing from HEAD, and
-- an untracked one isn't in HEAD's diff, so only a row that discards to HEAD checks for a
-- submodule, and refuses when that check can't be read
---@param keys differ.KeymapSet  -- the surface the refusal shows on
---@param root string
---@param entry differ.FileEntry
---@param preview? boolean
---@param gitlinks? table<string, true>  -- from gitlink_paths
---@return string|nil
local function discard_refusal(keys, root, entry, preview, gitlinks)
    local why = index_ops.discard_refusal(keys, entry)
    if why or preview or restores_staged(entry) or entry.x == "?" then
        return why
    end
    local submodule, err = is_gitlink(root, entry, gitlinks)
    if err then
        local lead = ("couldn't tell whether %s is a submodule"):format(entry.path)
        return exec.with_stderr(lead, err)
    end
    if submodule then
        return index_ops.discard_refusal(keys, entry, GITLINK)
    end
    return nil
end

-- discard a file's changes: untracked or a staged-add drops the file (unstaging
-- first if needed); a staged edit or move then deleted on disk comes back as staged;
-- anything else tracked in HEAD reverts index + worktree to HEAD.
-- destructive, so the panel confirms before calling this. confirm() drains scheduled
-- callbacks while it blocks, so the status the caller holds can have moved under the
-- prompt: the three branches differ in whether they delete the file, so a status that
-- no longer matches refuses rather than picking by the stale one
---@param keys differ.KeymapSet  -- the surface the refusal shows on
---@param root string
---@param entry differ.FileEntry
---@param preview? boolean  -- the entry comes from the commit preview's listing
---@return boolean ok
function M.discard(keys, root, entry, preview)
    local status, err = live_status(root, entry, preview)
    if err then
        local lead = ("discard skipped: couldn't read %s's status"):format(entry.path)
        notify(exec.with_stderr(lead, err), vim.log.levels.ERROR)
        return false
    end
    if status ~= entry.status then
        notify(
            ("discard skipped: %s isn't as the list showed it any more"):format(entry.path),
            vim.log.levels.WARN
        )
        return false
    end
    local why = discard_refusal(keys, root, entry, preview)
    if why then
        notify("discard skipped: " .. why, vim.log.levels.WARN)
        return false
    end
    if not preview and restores_staged(entry) then
        return index_ops.restore_deleted(keys, root, entry)
    end
    local abs = root .. "/" .. entry.path
    -- an add, copy or rename the worktree then deleted is lettered D in the whole list,
    -- but its new path is unknown to HEAD, so it discards by what the index holds
    local kind = entry.status
    if entry.x == "A" or entry.x == "C" or entry.x == "R" then
        kind = entry.x
    end
    local ok
    if kind == "?" then
        ok = remove_ok(abs)
    elseif kind == "A" or kind == "C" then
        -- unstage the add before dropping the file, and don't drop it if that failed:
        -- the index would keep an add for a file no longer on disk. a copy's source is
        -- untouched, so its new path is an add
        ok = git_ok({ "reset", "-q", "HEAD", "--", entry.path }, root, "discard") and remove_ok(abs)
    elseif kind == "R" and entry.previous_path then
        -- undoing a move: the old path comes back from HEAD, the new one goes like an add.
        -- a file since recreated at the old path stays as it is, against HEAD in the index
        if (vim.uv or vim.loop).fs_lstat(root .. "/" .. entry.previous_path) then
            local unstage = { "reset", "-q", "HEAD", "--", entry.previous_path, entry.path }
            ok = git_ok(unstage, root, "discard") and remove_ok(abs)
        else
            ok = git_ok({ "checkout", "HEAD", "--", entry.previous_path }, root, "discard")
                and git_ok({ "reset", "-q", "HEAD", "--", entry.path }, root, "discard")
                and remove_ok(abs)
        end
    else
        ok = git_ok({ "checkout", "HEAD", "--", entry.path }, root, "discard") -- index + worktree
    end
    if not ok then
        return false
    end
    reload_buffer(root, entry.path)
    if entry.previous_path then
        reload_buffer(root, entry.previous_path) -- back on disk, so a buffer on it is stale
    end
    return true
end

-- drop empty sections so the panel never shows a bare "Staged (0)" header; returns
-- the kept sections and their total entry count
---@param sections differ.panel.Section[]
---@return differ.panel.Section[] nonempty, integer total
local function nonempty_sections(sections)
    local out, total = {}, 0
    for _, sec in ipairs(sections) do
        if #sec.entries > 0 then
            out[#out + 1] = sec
            total = total + #sec.entries
        end
    end
    return out, total
end

-- whether a worktree panel stays open with no rows: mid-operation it holds the continue
-- key
---@param root string
---@return boolean
local function keeps_empty(root)
    return M.operation(root) ~= nil
end

local blank_group = vim.api.nvim_create_augroup("differ.git.blank", { clear = true })

-- show an empty scratch buffer in `win`, wiped once something else takes the window,
-- with `map` bound on it. guarded like a diff window until the session's own diff
-- replaces it (unguard_blank)
---@param win integer
---@param map differ.panel.ExtraMap
local function blank_window(win, map)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    -- `:edit` reuses an empty unnamed buffer in place, so the guard would never see it leave
    if not pcall(vim.api.nvim_buf_set_name, buf, "differ://blank") then
        pcall(vim.api.nvim_buf_set_name, buf, "differ://blank#" .. buf)
    end
    keymap.bind(buf, map.spec, map.fn, map.desc)
    vim.api.nvim_win_set_buf(win, buf)
    M.guard(win, buf, { group = blank_group })
end

local function unguard_blank()
    vim.api.nvim_clear_autocmds({ group = blank_group })
end

-- the current buffer's file when it names a path in a real directory, saved or not
---@return string|nil
function M.current_file()
    if vim.bo.buftype ~= "" then
        return nil
    end
    local file = vim.api.nvim_buf_get_name(0)
    if vim.fn.isabsolutepath(file) == 0 or vim.fn.isdirectory(vim.fs.dirname(file)) == 0 then
        return nil
    end
    return file
end

---@class differ.git.TabSession
---@field root string|nil  nil with `refusal` for a pr session with no verified local clone
---@field refusal string|nil
---@field return_tab integer|nil
---@field close fun()|nil  ends the session; nil where navigating away doesn't carry out
---@field reopen (fun(): differ.vim_session.Reopen)|nil  nil for a session a vim session can't restore

---@param owner differ.Panel|differ.History
---@return differ.git.TabSession
local function owned_session(owner)
    return {
        root = owner.root,
        return_tab = owner.return_tab,
        reopen = owner.reopen,
        close = function()
            owner:close()
        end,
    }
end

-- the differ session hosted in `tab`, if any. the session singletons are global, so one
-- in another tab never counts. `tab` may be a closed tab's handle
---@param tab integer
---@return differ.git.TabSession|nil
function M.session_in_tab(tab)
    local merge = require("differ.merge").current()
    if merge and merge.session_tab == tab then
        return {
            root = merge.root,
            return_tab = merge.return_tab,
            close = require("differ.merge").close,
        }
    end
    local pr = require("differ.pr").current_session()
    if pr and pr.session_tab == tab then
        local session = { ---@type differ.git.TabSession
            root = pr.root,
            return_tab = pr.return_tab,
            reopen = pr.reopen,
            close = require("differ.pr").end_session,
        }
        if not pr.root then
            session.refusal = ("no local clone of %s/%s"):format(pr.coords.owner, pr.coords.repo)
        end
        return session
    end
    local panel = require("differ.panel").current()
    if panel and panel.session_tab == tab then
        return owned_session(panel)
    end
    local history = require("differ.history").current()
    if history and history.session_tab == tab then
        return owned_session(history)
    end
    return nil
end

-- the repo a command acts on: the current file's, else a differ session's in this tab,
-- else cwd's. nil with the refusal when the one that applies has no repo
---@return string|nil root
---@return string|nil refusal
function M.target_root()
    local file = M.current_file()
    if file then
        local root = M.root(file)
        if not root then
            return nil, "not inside a git repository"
        end
        return root
    end
    local session = M.session_in_tab(vim.api.nvim_get_current_tabpage())
    if session and not session.root then
        return nil, session.refusal
    end
    if session then
        return session.root
    end
    local root = M.root(vim.fn.getcwd())
    if not root then
        return nil, "not inside a git repository"
    end
    return root
end

-- target_root, warning with the refusal when there's no repo
---@return string|nil
function M.target_root_or_warn()
    local root, refusal = M.target_root()
    if not root then
        notify(refusal --[[@as string]], vim.log.levels.WARN)
    end
    return root
end

-- true when `source` is the default HEAD-vs-worktree view: the only source git
-- status can model as Staged/Unstaged/Untracked sections (slice B). rev-pair
-- and merge-base sources (old is a sha, not HEAD) stay a single counted list
---@param source differ.git.Source -- resolved
---@return boolean
local function is_worktree_status(source)
    return source.old.kind == "rev" and source.old.rev == "HEAD" and source.new.kind == "worktree"
end

-- the configured base branch resolved to a ref, for the `base` shortcut.
-- explicit config wins; else the remote's default (origin/HEAD -> "origin/main");
-- else the first of main/master that exists. nil when none resolve, with err when a
-- read failed
---@param root string
---@return string|nil ref, string|nil err
local function base_ref(root)
    local cfg = require("differ").get_config()
    if cfg.base and cfg.base ~= "" then
        return cfg.base
    end
    local out = git({ "rev-parse", "--abbrev-ref", "origin/HEAD" }, root)
    if out then
        return chomp(out) -- e.g. "origin/main"
    end
    for _, name in ipairs({ "main", "master" }) do
        local exists, err = exec.git_succeeds({ "rev-parse", "--verify", "--quiet", name }, root)
        if exists == nil then
            return nil, err
        end
        if exists then
            return name
        end
    end
    return nil
end

-- repo root + resolved base for the `base` shortcut, notifying on failure. returns
-- the base ref the caller suffixes (`...HEAD` for log, `...` for diff), or nil
---@return string|nil
function M.resolve_base()
    local root = M.target_root_or_warn()
    if not root then
        return nil
    end
    local base, err = base_ref(root)
    if err then
        return notify(exec.with_stderr("couldn't resolve a base branch", err), vim.log.levels.ERROR)
    end
    if not base then
        return notify("couldn't resolve a base branch (set `base` in config)", vim.log.levels.WARN)
    end
    return base
end

-- the commit key on the panel and diff view of a worktree session
---@param root string
---@param spec string|string[]|false
---@return differ.panel.ExtraMap
local function commit_map(root, spec)
    return {
        spec = spec,
        fn = function()
            require("differ.merge.continue").pick_resolved(root)
        end,
        desc = "continue the operation once resolved, else skip or abort",
    }
end

-- :Differ panel: open the file panel over a git change set (opts.toggle hides/shows
-- a live one). selecting a file re-sources the one View in place rather than spawning a new
-- one. `opts.rev` is the rev spec; position/listing/height/width pass through to
-- the panel and are runtime-adjustable via Panel.current(). `opts.open_first`
-- selects the first file straight away (DiffviewOpen-style: bare `:Differ`)
---@class differ.git.PanelOpts
---@field rev? string|string[]
---@field position? string
---@field listing? string
---@field height? integer
---@field width? integer
---@field open_first? boolean
---@field supersede? boolean  -- close a live session and reopen (`:Differ <rev>` idempotency)
---@field toggle? boolean  -- `:Differ panel`: hide/show the live sidebar in place
---@field root? string  -- the repo to open, else the current file's or cwd's
---@field select? string  -- repo-relative file `open_first` opens when it's listed
---@field cursor? integer[]  -- new-side line and column to land on in `select`
---@param opts differ.git.PanelOpts
---@return differ.Panel|nil
function M.panel(opts)
    local Panel = require("differ.panel")
    -- a live session, by gesture: `:Differ <rev>` (opts.supersede) re-runs idempotently —
    -- close the session and open a fresh diff of the new rev. `:Differ panel` (opts.toggle)
    -- hides/shows the sidebar in place. a bare `:Differ` just (re)opens — reveal a hidden
    -- sidebar and focus it, a no-op when already open, never toggling it shut. `:Differ
    -- close` ends the session
    local has_rev = (type(opts.rev) == "string" and opts.rev ~= "")
        or (type(opts.rev) == "table" and #opts.rev > 0)
    -- before a supersede closes the session this tab may be showing
    local root, refusal = opts.root, nil
    if not root then
        root, refusal = M.target_root()
    end
    local existing = Panel.current()
    -- refuse before closing anything: only revealing or toggling a live panel needs no repo
    if not root and (not existing or (opts.supersede and has_rev)) then
        return notify(refusal --[[@as string]], vim.log.levels.WARN)
    end
    if opts.supersede then
        -- a log/history session isn't a Panel, so it's invisible to the check below;
        -- `opts.supersede` is set for both a bare `:Differ` and `:Differ <rev>` (unlike
        -- the has_rev-gated Panel branch, there's no "reveal" reading for History: it
        -- has no show/toggle). without this, either gesture leaves a live log session
        -- open, and its lingering `History.current()` then makes an unrelated view's
        -- goto_hunk think it's still inside a single-commit history diff (in_history
        -- stays true)
        local history = require("differ.history").current()
        if history then
            history:close() -- close cascades to the diff view + session tab; current = nil
        end
    end
    if existing then
        if opts.supersede and has_rev then
            existing:close() -- close cascades to the diff view + session tab; current = nil
        elseif opts.toggle then
            existing:toggle()
            return existing
        else
            existing:show() -- reveal if hidden; no-op if already open
            if existing:is_open() then
                vim.api.nvim_set_current_win(existing.winid)
            end
            return existing
        end
    end

    -- the file + position :Differ was invoked from, so open_first can open that file at
    -- that position (mapped into the diff) instead of the first listed file
    local origin_file = vim.api.nvim_buf_get_name(0)
    local origin_line, origin_col = unpack(vim.api.nvim_win_get_cursor(0))
    ---@cast root string
    -- repo-relative origin path; resolve symlinks so the prefix strip lines up with
    -- git's realpath toplevel (as M.history does), and only when the file is under it
    local origin_rel ---@type string|nil
    if origin_file ~= "" and fs_util.on_disk(origin_file) then
        local resolved = vim.fn.resolve(origin_file)
        if resolved:sub(1, #root + 1) == root .. "/" then
            origin_rel = resolved:sub(#root + 2)
        end
    end
    -- normalise the rev spec to an arg list (bind to a local so type() narrows it)
    local rev_opt = opts.rev
    local args ---@type string[]
    if type(rev_opt) == "table" then
        args = rev_opt
    elseif rev_opt then
        args = { rev_opt }
    else
        args = {}
    end
    local source = M.resolve(rev.source(args), root)
    if not source then
        return
    end

    -- model_for picks the (old, new) pair per entry: a working-tree row diffs
    -- HEAD<->worktree, which staging never moves, while a rev-pair list diffs every entry
    -- against the one resolved source. a staged deletion diffs HEAD<->index, since its
    -- worktree copy is a row of its own. `actions` (file-level staging) is only
    -- meaningful for the worktree-status source
    local preview = false -- ds: the panel lists only what a commit would take
    local list_failed = false -- the last reload's listing failed, and said so
    local panel_keys = help.keys("panel")
    local preview_unstages = ("the commit preview only unstages: %s goes back"):format(
        help.key(panel_keys, "commit_preview")
    )
    local sections, model_for, raw_args_for, actions
    local list_err ---@type string|nil -- git's own words when the listing failed
    local opening ---@type differ.git.Reads|nil -- the opening listing's, for the first signature
    local staging_ops ---@type table -- assigned below; the hooks read it at call time
    local renames ---@type boolean|nil -- diff.renames, read once per session
    -- the worktree listing's reads alone, with no message or state, so it can run in the
    -- background. `listing` is a STATUS_ARGS read already taken
    ---@param listing? string
    ---@return differ.panel.Section[] sections, differ.git.Reads reads, string|nil err
    local function list_sections(listing)
        local live, err, reads
        if preview then
            live, err, reads = M.staged_sections(root, listing)
        else
            live, err, reads = M.status_sections(root, listing, renames)
        end
        return (nonempty_sections(live)), reads, err
    end
    ---@param err string|nil
    local function report_listing(err)
        list_failed = err ~= nil
        if err then
            notify(exec.with_stderr("couldn't list changes", err), vim.log.levels.ERROR)
        end
    end
    if is_worktree_status(source) then
        renames = diff_renames(root)
        sections, list_err, opening = M.status_sections(root, nil, renames)
        -- `branch` is read per build, so a branch switch under an open panel updates the
        -- synthetic buffer's statusline label
        model_for = function(entry, branch)
            local s = { old = HEAD, new = (preview or entry.x == "D") and INDEX or WORKTREE }
            return M.model(s, root, entry, branch)
        end
        -- the entry's own pair as `diff` args
        raw_args_for = function(entry)
            if preview or entry.x == "D" then
                return { "--cached" }
            end
            local base, err = exec.base(root)
            if not base then
                return nil, err
            end
            return { base }
        end
        actions = {
            stage = function(entry)
                if preview then
                    notify(preview_unstages, vim.log.levels.WARN)
                    return false
                end
                -- a Staged row has nothing on disk to take; a deletion kept on disk
                -- would take its untracked copy back in
                if entry.y == " " then
                    return false
                end
                local why = index_ops.stage_refusal(entry)
                if why then
                    notify(why, vim.log.levels.WARN)
                    return false
                end
                set_staged(root, entry, true)
            end,
            unstage = function(entry)
                set_staged(root, entry, false)
            end,
            stage_drops = function(entries)
                if preview then
                    return {}
                end
                return drops_now(root, entries, staging_ops.stage_drops, preview)
            end,
            drop_prompts = require("differ.git.staging").DROP_PROMPTS,
            unstage_drops = function(entries)
                return drops_now(root, entries, function(entry)
                    return staging_ops.unstage_drops(entry, function()
                        return M.model({ old = HEAD, new = WORKTREE }, root, entry)
                    end)
                end, preview)
            end,
            stage_all = function()
                if preview then
                    notify(preview_unstages, vim.log.levels.WARN)
                    return false
                end
                M.stage_all(root)
            end,
            unstage_all = function()
                M.unstage_all(root)
            end,
            discard = function(entry)
                M.discard(panel_keys, root, entry, preview)
            end,
            discard_refusals = function(entries)
                -- nil when the read failed: each entry then reads its own
                local gitlinks = nil
                if not preview then
                    gitlinks = gitlink_paths(root)
                end
                local refused = {}
                for _, e in ipairs(entries) do
                    refused[e] = discard_refusal(panel_keys, root, e, preview, gitlinks)
                end
                return refused
            end,
            discard_prompt = function(entry)
                if not preview and restores_staged(entry) then
                    return ("Restore %s as staged?"):format(entry.path)
                end
            end,
            -- a listing taken here is newer than any background one in flight, which
            -- would otherwise land over it
            reload = function()
                exec.supersede(root)
                local live, reads, err = list_sections()
                report_listing(err)
                return live, reads
            end,
        }
    else
        local entries
        entries, list_err = M.file_entries(source, root)
        sections = { { title = "Changes", entries = entries } }
        local branch = head_branch(root) -- once per source, for the buffer statuslines
        model_for = function(entry)
            return M.model(source, root, entry, branch)
        end
        raw_args_for = function()
            return rev.diff_args(source)
        end
    end

    local nonempty, total = nonempty_sections(sections)
    if total == 0 then
        -- an empty list and a failed one look the same from here, and a mistyped
        -- revspec only ever lands as the second: report what git said
        if list_err then
            return notify(exec.with_stderr("couldn't list changes", list_err), vim.log.levels.ERROR)
        end
        if not (is_worktree_status(source) and keeps_empty(root)) then
            return notify("no changes to show")
        end
    end

    local view ---@type differ.View|nil -- the single diff view the panel drives
    local panel ---@type differ.Panel|nil -- forward ref so staging can refresh it
    local watcher ---@type differ.git.Watcher|nil -- fs watcher, set for worktree panels
    local retarget_view ---@type fun(outside: boolean, reads?: differ.git.Reads): boolean -- assigned below
    local set_preview ---@type fun(on: boolean) -- assigned below

    -- hunk-level staging. content edits stage by hunk; anything with no lines to stage
    -- sets `whole_file`. `apply` stages one hunk, or unstages it with `reverse`
    local stageable = is_worktree_status(source)
    local diff_keys = help.keys("diff")
    local active_entry ---@type differ.FileEntry|nil -- the file the view currently shows
    local kept_empty = total == 0 -- an empty panel with no diff: the next change opens one

    -- a cheap fingerprint of the diff's inputs: porcelain status (HEAD and every changed
    -- path's index blob among it) + the shown file's mtime/size (the worktree side).
    -- external refreshes act only when it moved, so a stray event doesn't re-source over
    -- an in-progress in-differ staging session, and a differ stage records it so the index
    -- write it caused doesn't read as outside
    -- one row's worktree part of it. a partial stage that leaves the row MM moves only the
    -- status record's index blob
    ---@param entry differ.FileEntry
    ---@return string
    local function row_signature(entry)
        local st = (vim.uv or vim.loop).fs_stat(root .. "/" .. entry.path)
        if not (st and st.mtime) then
            return ""
        end
        return st.mtime.sec .. "." .. st.mtime.nsec .. ":" .. st.size
    end
    -- `reads` comes from the same refresh as the call, never an earlier one. nil when the
    -- status can't be read, so two failed reads in a row compare as no change
    ---@param reads? differ.git.Reads
    ---@return string|nil
    local function git_signature(reads)
        if not stageable then
            return ""
        end
        reads = reads or {}
        local status = reads.status or git(STATUS_ARGS, root, READ_OPTS)
        if not status then
            return nil
        end
        local sig = signature_status(status) .. "\0" .. (M.operation(root) or "")
        if active_entry then
            sig = sig .. "\0" .. row_signature(active_entry)
        end
        return sig
    end

    -- rows the review walk stepped off with nothing left for its key, by walk (false: s)
    -- then path, each with its status (HEAD and the index blob among it) and file stat as
    -- they were. any change to either puts the row back in the walk
    local passed = { [false] = {}, [true] = {} } ---@type table<boolean, table<string, string>>
    -- nil when the status can't be read, which never matches: the row stays in the walk
    ---@param entry differ.FileEntry
    ---@return string|nil
    local function passed_key(entry)
        local row_args = vim.list_extend(
            { unpack(STATUS_ARGS) },
            { "--", entry.path, entry.previous_path }
        )
        local status = git(row_args, root, READ_OPTS)
        if not status then
            return nil
        end
        return signature_status(status) .. "\0" .. row_signature(entry)
    end
    ---@type differ.panel.ReviewHooks
    local review_hooks = {
        accept = function(entry, staged)
            -- the preview and the local view aren't the whole change: what they show done
            -- says nothing about the row
            local badge = view and view.staging and view.staging.badge
            if preview or badge == "LOCAL" then
                return
            end
            passed[staged][entry.path] = passed_key(entry)
        end,
        accepted = function(entry, staged)
            local was = passed[staged][entry.path]
            if not was then
                return false
            end
            if was == passed_key(entry) then
                return true
            end
            passed[staged][entry.path] = nil
            return false
        end,
        has_local = function(entry)
            return staging_ops.partly_staged(entry)
        end,
        -- the paths index<->worktree lists, in one read for the whole list. a row left
        -- with only a move isn't listed, so dw opens empty on it
        local_paths = function()
            local out = {}
            local listed, err = git({ "diff", "--name-only", "-z" }, root)
            if not listed then
                local msg = exec.with_stderr("couldn't list the local changes", err)
                notify(msg, vim.log.levels.ERROR)
                return out
            end
            for _, path in ipairs(rev.parse_paths(listed)) do
                out[path] = true
            end
            return out
        end,
    }
    local last_sig = git_signature(opening)
    -- record the state the list now reflects, so the next external event doesn't read an
    -- in-differ op as an outside change and re-source over the in-place staged marks.
    -- wired as the panel's on_refresh, which is the one point every reload passes through:
    -- the panel's own staging keys never come through refresh_panel, and used to leave the
    -- signature stale enough that the watcher tore down an in-progress hunk review
    ---@param reads? differ.git.Reads
    local function record_state(reads)
        last_sig = git_signature(reads)
    end
    ---@return differ.git.Reads|nil
    local function refresh_panel()
        if panel then
            return panel:refresh() -- fires on_refresh -> record_state
        end
        record_state()
        return nil
    end

    -- the row-level staging ops. they read and write git, and call back here to reload
    -- the list and re-source the view
    staging_ops = require("differ.git.staging").new({
        root = root,
        keys = diff_keys,
        stageable = stageable,
        refresh = function()
            refresh_panel()
        end,
        retarget = function(outside)
            retarget_view(outside)
        end,
        retarget_later = function(refresh)
            vim.schedule(function()
                local reads ---@type differ.git.Reads|nil
                if refresh then
                    reads = refresh_panel()
                end
                retarget_view(false, reads)
            end)
        end,
        preview_off = function()
            set_preview(false)
        end,
        current_view = function()
            return view
        end,
    })

    local show_local ---@type fun(entry: differ.FileEntry)

    -- swap the open view onto `entry`'s local view, index<->worktree. back goes through
    -- retarget_view, which re-reads the row, since staging here can move it to another
    -- section
    ---@param entry differ.FileEntry
    show_local = function(entry)
        if not (view and view:is_open()) then
            return
        end
        -- a reopen after an op here reads a row the op may have finished: with nothing
        -- staged or nothing on top any more, the whole change takes over
        -- an unread row falls to retarget_view, which reports a failed listing
        local live = live_row(root, entry)
        if live then
            entry = vim.tbl_extend("force", entry, { x = live.x, y = live.y })
        end
        if not (live and staging_ops.partly_staged(entry)) then
            retarget_view(false)
            return
        end
        local focus_line, focus_col = view:cursor_new_line()
        -- a nil reads.status makes git_signature re-read; only the branch label is lost
        local _, reads = read_status(root)
        local at_index = index_path(entry)
        local prev = nil ---@type string|nil
        if at_index ~= entry.path then
            prev = at_index
        end
        local file = { path = entry.path, status = entry.status, previous_path = prev }
        local model = M.model({ old = INDEX, new = WORKTREE }, root, file, reads.branch)
        if #model.hunks == 0 and not model.binary and not model.notice then
            model.notice = empty_notice(root, entry, model, {}) or "No local content change"
        end
        local staging = staging_ops.for_local(entry, model, function()
            show_local(entry)
        end)
        local function back()
            retarget_view(false)
        end
        staging.badge, staging.toggle_local, staging.leave = "LOCAL", back, back
        local focus = focus_line and { focus_line = focus_line, focus_col = focus_col } or nil
        view:set_source(model, staging, focus)
        last_sig = git_signature(reads)
    end

    -- a row whose staged change the worktree has put back, or a staged add whose file is
    -- gone: HEAD<->worktree is empty, so the row draws HEAD<->index instead, where the
    -- change it still has is
    ---@param entry differ.FileEntry
    ---@param branch string|nil
    ---@return differ.DiffModel|nil
    local function staged_model(entry, branch)
        if preview or not stageable then
            return nil
        end
        local gone = entry.x == "A" and entry.y == "D"
        if not (gone or staging_ops.partly_staged(entry)) then
            return nil
        end
        local file = {
            path = entry.path,
            status = entry.status,
            previous_path = entry.previous_path,
            index_sha = entry.index_sha,
        }
        local model = M.model({ old = HEAD, new = INDEX }, root, file, branch)
        if #model.hunks == 0 then
            return nil
        end
        return model
    end

    -- (re)source the diff view from an entry's current git state. false when the
    -- entry has no diff anymore (committed / fully staged / reverted outside differ).
    -- `source_opts` goes to View:set_source when the view is open, and `reads` come from
    -- a listing earlier in the same action
    ---@param entry differ.FileEntry
    ---@param source_opts? differ.view.SourceOpts
    ---@param reads? differ.git.Reads
    ---@return boolean shown
    local function show_entry(entry, source_opts, reads)
        local branch ---@type string|nil
        if stageable then
            reads = reads or select(2, read_status(root))
            branch = reads.branch
        end
        local model = model_for(entry, branch)
        local staged_only = false
        if #model.hunks == 0 and not model.binary and not model.notice then
            local staged = staged_model(entry, branch)
            if staged then
                model = staged
                staged_only = true
            end
        end
        if #model.hunks == 0 and not model.binary and not model.notice then
            -- a real change with no lines to show (a mode change, a rename, a final
            -- newline, an empty new file) opens on a notice, like a binary file does;
            -- a stale entry has no notice and tells the caller to re-source
            local notice = empty_notice(root, entry, model, raw_args_for(entry))
            if not notice then
                return false
            end
            model.notice = notice
        end
        if entry.status == "U" then
            model.banner = "conflicted (:Differ mergetool)"
        elseif entry.kept then
            model.banner = "untracked copy on disk"
        end
        local staging ---@type differ.view.Staging|nil
        if preview then
            staging = staging_ops.for_preview(entry, model)
        elseif staged_only then
            staging = staging_ops.for_index(entry, model, false)
        else
            staging = staging_ops.for_head_work(entry, model)
        end
        if staging and not preview then
            if staging_ops.partly_staged(entry) then
                staging.toggle_local = function()
                    show_local(entry)
                end
            else
                staging.no_local = staging.no_local or no_local_reason(diff_keys, entry)
            end
        end
        if view and view:is_open() then
            view:set_source(model, staging, source_opts)
        else
            unguard_blank()
            view = require("differ").diff_model(model, {
                staging = staging,
                can_stage = stageable,
                commit_preview = stageable and function()
                    set_preview(not preview)
                end or nil,
                extra_keymaps = stageable and { commit_map(root, diff_keys.commit) } or nil,
            })
        end
        active_entry, kept_empty = entry, false
        if watcher then
            watcher:watch_file(root .. "/" .. entry.path)
        end
        -- record the state we're now showing
        last_sig = git_signature(reads)
        return true
    end

    -- the current changed-file entries for a path: an external op (lazygit) can move it
    -- to another section or out of the change set
    ---@param path string
    ---@return differ.FileEntry[] entries, differ.git.Reads reads, string|nil err
    local function entries_for_path(path)
        local out = {}
        local live, err, reads
        if preview then
            live, err, reads = M.staged_sections(root)
        else
            live, err, reads = M.status_sections(root, nil, renames)
        end
        for _, sec in ipairs(live) do
            for _, e in ipairs(sec.entries) do
                if e.path == path then
                    out[#out + 1] = e
                end
            end
        end
        return out, reads, err
    end

    -- the refreshed list's row for `path`, or nil once it has left the change set
    ---@param path string
    ---@return differ.FileEntry|nil
    local function listed(path)
        for _, sec in ipairs(panel and panel.sections or {}) do
            for _, e in ipairs(sec.entries) do
                if e.path == path then
                    return e
                end
            end
        end
        return nil
    end

    -- re-source the view onto the shown file's current row, else the nearest surviving
    -- change. `outside` announces a landing on a different change. `reads` come from the
    -- panel refresh just before, whose list is then current
    ---@param outside boolean
    ---@param reads? differ.git.Reads
    ---@return boolean sourced
    retarget_view = function(outside, reads)
        if not (view and view:is_open() and active_entry) then
            return false
        end
        -- hold the cursor near where it was rather than snapping to the top
        local focus_line, focus_col = view:cursor_new_line()
        local pick ---@type differ.FileEntry|nil
        if reads then
            pick = listed(active_entry.path)
        else
            local entries, err
            entries, reads, err = entries_for_path(active_entry.path)
            if err then
                -- the view keeps what it showed, so no caller lands elsewhere
                notify(exec.with_stderr("couldn't list changes", err), vim.log.levels.ERROR)
                return true
            end
            pick = entries[1]
        end
        local was = active_entry
        local source_opts = { focus_line = focus_line, focus_col = focus_col, keep_folds = true }
        if pick and show_entry(pick, source_opts, reads) then
            if outside and pick.status ~= was.status then
                notify(("%s changed outside differ"):format(pick.path))
            end
            return true
        end
        -- restore focus: nothing here came from a keypress
        local focused = vim.api.nvim_get_current_win()
        if panel:open_nearest(true) then
            if vim.api.nvim_win_is_valid(focused) then
                vim.api.nvim_set_current_win(focused)
            end
            return true
        end
        return false
    end

    -- keep the open row's dw in step with the list: the first s can turn an Unstaged row
    -- Partial, and the last a Partial row Staged, without the diff re-sourcing. the
    -- LOCAL, INDEX and STAGED views keep the keys they opened with
    local function sync_local()
        local staging = view and view:is_open() and view.staging
        if preview or not (staging and active_entry) or staging.badge then
            return
        end
        local live = listed(active_entry.path)
        if not live then
            return
        end
        staging.toggle_local, staging.no_local = nil, no_local_reason(diff_keys, live)
        if staging_ops.partly_staged(live) then
            staging.toggle_local = function()
                show_local(live)
            end
        end
    end

    -- ds: flip the panel between every change and the commit preview, then reopen the
    -- file on screen in the new listing, else the nearest one
    set_preview = function(on)
        if on then
            local staged, err = M.staged_sections(root)
            if err then
                return notify(exec.with_stderr("couldn't list changes", err), vim.log.levels.ERROR)
            end
            local _, staged_total = nonempty_sections(staged)
            if staged_total == 0 then
                return notify("nothing staged to preview")
            end
        end
        preview = on
        local path = active_entry and active_entry.path
        panel:refresh()
        if not panel:is_alive() then
            return
        end
        if not (path and panel:goto_path(path, true)) then
            panel:open_nearest(true)
        end
    end

    -- refresh_external's screen half: repaint the list from a background read, then
    -- re-source the open diff so it reflects the new state too rather than staying frozen
    ---@param read differ.git.ExternalRead
    local function land_external(read)
        local reads = panel:relist(read.sections, read.reads)
        if not panel:is_alive() then
            return -- the change set emptied and on_empty ended the session
        end
        -- a merge started under a live session runs no command, so the dispatch gate
        -- never sees it
        if read.conflicted then
            M.notify_conflicts(root, read.conflicted)
        elseif read.conflicts_err then
            M.report_conflicts_err(read.conflicts_err)
        end
        if retarget_view(true, reads) then
            return
        end
        if kept_empty then
            local focused = vim.api.nvim_get_current_win()
            if panel:open_nearest(true) then
                if vim.api.nvim_win_is_valid(focused) then
                    vim.api.nvim_set_current_win(focused)
                end
                return
            end
        end
        -- no view, and nothing to hand over to: just record the state
        record_state()
    end

    -- refresh_external calls so far: a queued refresh with a newer one behind it skips
    -- its reads, since the newer one takes them later
    local external_calls = 0

    -- after an external git change (lazygit, a tmux-pane commit, `:!git`): read the
    -- listing in the background, gated on the signature so unrelated terminal events
    -- are no-ops. a sync listing supersedes it (see actions.reload)
    local function refresh_external()
        -- a debounced watcher fire (or a queued schedule) can land after the panel is
        -- gone; bail before touching its deleted buffer. a hidden sidebar is still live
        -- (and still driving a visible diff), so it refreshes like an open one
        if not (panel and panel:is_alive()) then
            return
        end
        external_calls = external_calls + 1
        local call = external_calls
        exec.submit(root, function()
            if call ~= external_calls then
                return nil
            end
            -- a nil listing makes list_sections re-read and report
            local listing = git(STATUS_ARGS, root, READ_OPTS)
            if git_signature({ status = listing }) == last_sig then
                return nil
            end
            local live, reads, err = list_sections(listing)
            -- a failed listing is the one report, so its conflicts go unread
            local conflicted, conflicts_err
            if not err then
                conflicted, conflicts_err = M.conflicted(root)
            end
            return {
                sections = live,
                reads = reads,
                err = err,
                conflicted = conflicted,
                conflicts_err = conflicts_err,
            }
        end, function(ok, read)
            if not ok then
                error(read, 0)
            end
            if not (read and panel and panel:is_alive()) then
                return
            end
            report_listing(read.err)
            land_external(read)
        end)
    end

    -- watch the git dir and the shown file's dir so an external change (lazygit, an
    -- editor, a commit) re-sources instantly, not just on focus. worktree panels only:
    -- rev-pair diffs are against immutable SHAs and never go stale
    if stageable then
        local git_dir = M.git_dir(root)
        if git_dir then
            watcher = watch.new({ git_dir = git_dir, on_change = refresh_external })
        end
    end

    -- per-call opts (e.g. `:Differ panel`) win, else the resolved config's panel
    -- defaults, else Panel.new's own hardcoded fallbacks
    local cfg = require("differ").get_config()
    local panel_cfg = cfg.panel or {}
    local return_tab, session_tab = open_session_tab()
    -- the opening listing's reads, for the open below and only that one
    local first_open_reads = opening
    local release_reads ---@type fun()|nil -- set once the session opens
    panel = Panel.new({
        sections = nonempty,
        header_label = vim.fn.fnamemodify(root, ":~"),
        footer = function(reads)
            return footer_label(args, reads)
        end,
        reads = opening,
        operation = stageable and function()
            return M.operation_label(root)
        end or nil,
        actions = actions,
        on_external_change = refresh_external,
        on_refresh = function(reads)
            sync_local()
            record_state(reads)
        end,
        -- the panel's keys move the pair the diff was built from, so the window follows.
        -- only for the file on screen: another row's diff keeps its frozen marks
        on_staged = function(paths, reads)
            if active_entry and not (paths and not paths[active_entry.path]) then
                retarget_view(false, reads)
            end
        end,
        keymaps = cfg.keymaps.panel --[[@as differ.KeymapSet]],
        review = stageable and review_hooks or nil,
        extra_keymaps = stageable and {
            {
                spec = panel_keys.commit_preview,
                fn = function()
                    set_preview(not preview)
                end,
                desc = "commit preview: staged changes only",
            },
            -- the diff's own dw, driven from the row under the cursor: it opens the row
            -- first where the view is showing another one
            {
                spec = panel_keys.toggle_local,
                fn = function()
                    local entry = panel and panel:current_entry()
                    if not entry then
                        return
                    end
                    if preview then
                        local msg = "the commit preview has no local view: %s goes back"
                        return notify(
                            msg:format(help.key(panel_keys, "commit_preview")),
                            vim.log.levels.WARN
                        )
                    end
                    if not staging_ops.partly_staged(entry) then
                        return notify(no_local_reason(panel_keys, entry), vim.log.levels.WARN)
                    end
                    local on_row = active_entry ~= nil and active_entry.path == entry.path
                    local local_view = view ~= nil
                        and view.staging ~= nil
                        and view.staging.badge == "LOCAL"
                    if on_row and local_view then
                        return retarget_view(false) -- the same key takes it back
                    end
                    if not on_row and not show_entry(entry) then
                        return
                    end
                    show_local(entry)
                end,
                desc = "local view: changes since staging",
            },
            commit_map(root, panel_keys.commit),
        } or nil,
        listing = opts.listing or panel_cfg.listing,
        position = opts.position or panel_cfg.position,
        height = opts.height or panel_cfg.height,
        width = opts.width or panel_cfg.width,
        icons = panel_cfg.icons,
        progress = panel_cfg.progress,
        on_select = function(entry)
            local reads = first_open_reads
            first_open_reads = nil
            if show_entry(entry, nil, reads) then
                return true
            end
            -- a stale entry (committed or changed outside differ) has an empty diff;
            -- refresh the list rather than opening a blank view. that refresh can end
            -- the session (it was the last entry), which says so on its own. false tells
            -- the panel nothing was opened, so a review walk carries on past it instead
            -- of reporting the walk over
            refresh_panel()
            if panel and panel:is_alive() then
                notify(("no changes for %s"):format(entry.path))
            end
            return false
        end,
        -- the change set emptied under the session (a commit, or the last change
        -- reverted): there's nothing left to review, so end it rather than leave an
        -- empty sidebar next to a diff of a file that's now clean. mid-operation it stays
        -- for the continue key. only the worktree source can reach this; a rev-pair list
        -- never reloads
        on_empty = function()
            if preview and not list_failed then
                notify("nothing staged: back to every change")
                return set_preview(false)
            end
            if keeps_empty(root) then
                kept_empty = true
                if view then
                    local win ---@type integer|nil
                    if view:is_open() then
                        win = view.columns[1].winid
                    end
                    view:close(win)
                    view, active_entry = nil, nil
                    if win then
                        blank_window(win, commit_map(root, diff_keys.commit))
                    end
                end
                return
            end
            -- kept open for an operation that has now ended, which reports itself
            if not (kept_empty or list_failed) then
                notify("no changes left")
            end
            local back = panel and panel.return_tab
            if panel then
                panel:close() -- cascades to the diff view + the session tab
            end
            if back and vim.api.nvim_tabpage_is_valid(back) then
                vim.api.nvim_set_current_tabpage(back)
            end
        end,
        on_close = function()
            if watcher then
                watcher:stop()
            end
            if view then
                view:close() -- idempotent, and :q leaves the window already gone
            end
            close_session_tab(session_tab)
            if release_reads then
                release_reads()
            end
        end,
    }):open()
    release_reads = cat_file.hold(root)
    panel.return_tab = return_tab
    panel.session_tab = session_tab
    panel.root = root
    panel.reopen = function()
        return {
            open = "panel",
            opts = {
                root = root,
                rev = args,
                position = opts.position,
                listing = opts.listing,
                height = opts.height,
                width = opts.width,
                open_first = true,
                select = panel.selected_key,
                cursor = view and { view:cursor_new_line() },
            },
        }
    end
    if kept_empty then
        blank_window(panel.origin_win, commit_map(root, diff_keys.commit))
    elseif opts.open_first then
        -- land on the file (and line) :Differ was run from when it's in the change
        -- set, else the first file with unstaged work (skipping the Staged section);
        -- leave the cursor in the diff, not the panel
        local on_select = opts.select and panel:focus_file(opts.select)
        if on_select then
            origin_line, origin_col = unpack(opts.cursor or {})
        end
        local on_origin = on_select or (origin_rel and panel:focus_file(origin_rel))
        if not on_origin then
            panel:focus_first_unstaged()
        end
        -- a stale row refreshes out of the list on its failed open: step on to the next
        -- one, stopping on a path that already failed
        local tried = {} ---@type table<string, true>
        while panel:is_alive() do
            local entry = panel:current_entry()
            if not entry or tried[entry.path] then
                break
            end
            tried[entry.path] = true
            if panel:select(true) or not panel:is_alive() then
                break
            end
            on_origin = false
            panel:focus_first_unstaged()
        end
        if not view and panel:is_alive() then
            blank_window(panel:content_win(), commit_map(root, diff_keys.commit))
        end
        if on_origin and view and origin_line then
            -- hold the exact origin position when it's a changed line, so opening deep in
            -- a hunk stays put (column included) rather than snapping to the hunk's top;
            -- a cursor on unchanged context still falls back to the nearest hunk to review
            view:focus_new_line(origin_line, true, origin_col)
        end
    end
    first_open_reads = nil
    return panel
end

-- close any live local session (panel or history) so a fresh history opener supersedes it
-- in place rather than stacking a second session in its own tab. the two kinds are tracked
-- by independent singletons, so an opener tears down both to keep a single live session. the
-- panel opener doesn't share this: its bare `:Differ` / `:Differ panel` gestures reveal or
-- toggle a live panel, so it supersedes history and panel on its own terms
local function supersede_local_session()
    local panel = require("differ.panel").current()
    if panel then
        panel:close()
    end
    local history = require("differ.history").current()
    if history then
        history:close()
    end
end

-- M.commit_files for a history session: nil when the listing failed, which is reported
---@param root string
---@param commit differ.git.Commit
---@return differ.FileEntry[]|nil
local function list_commit_files(root, commit)
    local files, err = M.commit_files(root, commit.sha)
    if err then
        local lead = ("couldn't list %s's files"):format(commit.short)
        notify(exec.with_stderr(lead, err), vim.log.levels.ERROR)
        return nil
    end
    return files
end

-- land on the saved line when the history opened on the commit and file it was in
---@param history differ.History
---@param view differ.View|nil
---@param opts differ.git.HistoryOpts|differ.git.RangeHistoryOpts
local function restore_cursor(history, view, opts)
    local line, col = unpack(opts.cursor or {})
    if view and line and vim.deep_equal(history:selection(), opts.select) then
        view:focus_new_line(line, true, col)
    end
end

-- :Differ log [path] / the `dh` verb: single-file history. lists the file's
-- commits in a dedicated history panel; selecting/stepping a commit re-sources the
-- one driven View to that commit vs its parent. read-only (no staging). `opts.path`
-- defaults to the current buffer's file; position passes through to the panel
---@class differ.git.HistoryOpts
---@field path? string
---@field position? string
---@field select? differ.history.Selection  -- opens here, else on the newest commit
---@field cursor? integer[]  -- new-side line and column to land on in `select`
---@param opts differ.git.HistoryOpts
---@return differ.History|nil
function M.history(opts)
    local History = require("differ.history")
    -- re-running `:Differ log` over any live local session supersedes it (mirrors `:Differ
    -- <rev>`'s panel idempotency): close a live panel (`:Differ base`/`<rev>`) or history and
    -- fall through to open the new one, so we never stack a second session in its own tab
    supersede_local_session()

    -- the cursor position :Differ log was invoked from, to open the first commit's diff
    -- at that position when history is for the file we're sitting in (resolved below)
    local origin_line, origin_col = unpack(vim.api.nvim_win_get_cursor(0))
    local origin_buf = vim.fn.resolve(vim.api.nvim_buf_get_name(0))

    local file = opts.path and vim.fn.fnamemodify(opts.path, ":p") or vim.api.nvim_buf_get_name(0)
    if file == "" or not fs_util.on_disk(file) then
        return notify("no file to show history for", vim.log.levels.WARN)
    end
    -- resolve symlinks so the prefix strip below lines up with git's toplevel, which
    -- is itself realpath-resolved (e.g. macOS /var -> /private/var)
    file = vim.fn.resolve(file)
    local root = M.root(file)
    if not root then
        return notify("not inside a git repository", vim.log.levels.WARN)
    end
    local relpath = file:sub(#root + 2) -- strip "<root>/"; file is under root

    -- carry the cursor line into the first commit's diff only when history targets the
    -- file we're in; a `:Differ log <other>` has no meaningful origin line
    local origin = (origin_buf ~= "" and origin_buf == file) and origin_line or nil

    local commits, err = M.log_commits(root, { path = relpath })
    if #commits == 0 then
        if err then
            return notify(exec.with_stderr("couldn't read history", err), vim.log.levels.ERROR)
        end
        return notify("no history for " .. relpath)
    end
    local branch = head_branch(root)

    -- a commit's diff is the patch it introduced: the file at <commit> vs its parent
    ---@param commit differ.git.Commit
    ---@return differ.DiffModel|nil model, string|nil err
    local function model_for(commit)
        local parent, parent_err = parent_or_empty(root, commit.sha)
        if not parent then
            return nil, parent_err
        end
        local source = {
            old = parent,
            new = { kind = "rev", rev = commit.sha, label = commit.short },
        }
        return M.model(source, root, { path = relpath }, branch)
    end

    local view ---@type differ.View|nil -- the single diff view the panel drives
    local opened_origin = false -- the first commit shown holds the origin line, then stop
    local cfg = require("differ").get_config()
    local hist_cfg = cfg.history or {}
    local return_tab, session_tab = open_session_tab()
    local release_reads ---@type fun()|nil -- set once the session opens
    local history = History.new({
        commits = commits,
        path = vim.fn.fnamemodify(file, ":~"),
        keymaps = cfg.keymaps.history --[[@as differ.KeymapSet]],
        relative_dates = cfg.relative_dates,
        position = opts.position or hist_cfg.position,
        select = opts.select,
        height = hist_cfg.height,
        width = hist_cfg.width,
        commit_details = function(commit)
            return M.commit_details(root, commit.sha)
        end,
        expand = function(commit)
            return list_commit_files(root, commit)
        end,
        on_select = function(commit)
            local model, parent_err = model_for(commit)
            if not model then
                local lead = ("couldn't read %s's parent"):format(commit.short)
                return notify(exec.with_stderr(lead, parent_err), vim.log.levels.ERROR)
            end
            if view and view:is_open() then
                view:set_source(model)
            else
                view = require("differ").diff_model(model)
            end
            -- on the first commit shown, hold the origin line: a line changed by that
            -- commit lands exactly, otherwise it falls back to the first hunk. later
            -- commit steps land on the first hunk like before
            if origin and not opened_origin then
                opened_origin = true
                view:focus_new_line(origin, true, origin_col)
            end
        end,
        on_close = function()
            if view then
                view:close() -- idempotent, and :q leaves the window already gone
            end
            close_session_tab(session_tab)
            if release_reads then
                release_reads()
            end
        end,
    }):open()
    release_reads = cat_file.hold(root)
    history.return_tab = return_tab
    history.session_tab = session_tab
    history.root = root
    history.reopen = function()
        return {
            open = "history",
            opts = {
                path = file,
                position = opts.position,
                select = history:selection(),
                cursor = view and { view:cursor_new_line() },
            },
        }
    end
    restore_cursor(history, view, opts)
    return history
end

-- :Differ log <range> / the `dp` verb: branch-range history. lists the
-- range's commits in the history panel; a commit expands to its files (lazy), and
-- selecting/stepping a file re-sources the one driven View to that file at the
-- commit vs its parent. one expandable panel, read-only (no staging)
---@class differ.git.RangeHistoryOpts
---@field range? string
---@field position? string
---@field root? string  -- the repo to open, else the one a command acts on
---@field select? differ.history.Selection  -- opens here, else on the newest commit
---@field cursor? integer[]  -- new-side line and column to land on in `select`
---@param opts differ.git.RangeHistoryOpts
---@return differ.History|nil
function M.range_history(opts)
    local History = require("differ.history")
    -- re-running `:Differ log <range>` over any live local session supersedes it (mirrors
    -- `:Differ <rev>`'s panel idempotency): close a live panel (`:Differ base`/`<rev>`) or
    -- history, then open the new one, so we never stack a second session in its own tab
    local root = opts.root or M.target_root_or_warn()
    if not root then
        return
    end
    supersede_local_session()

    local range = opts.range
    if not range or range == "" then
        return notify("range history needs a rev-range (e.g. main...HEAD)", vim.log.levels.WARN)
    end
    local commits, err = M.range_commits(root, range)
    if #commits == 0 then
        if err then
            return notify(exec.with_stderr("couldn't read history", err), vim.log.levels.ERROR)
        end
        return notify("no commits in " .. range)
    end
    local branch = head_branch(root)

    local view ---@type differ.View|nil -- the single diff view the panel drives
    local cfg = require("differ").get_config()
    local hist_cfg = cfg.history or {}
    local return_tab, session_tab = open_session_tab()
    local release_reads ---@type fun()|nil -- set once the session opens
    local history = History.new({
        commits = commits,
        mode = "range",
        path = range, -- the header shows the range in place of a file path
        keymaps = cfg.keymaps.history --[[@as differ.KeymapSet]],
        relative_dates = cfg.relative_dates,
        position = opts.position or hist_cfg.position,
        select = opts.select,
        height = hist_cfg.height,
        width = hist_cfg.width,
        commit_details = function(commit)
            return M.commit_details(root, commit.sha)
        end,
        expand = function(commit)
            return list_commit_files(root, commit)
        end,
        on_file = function(commit, entry)
            local parent, parent_err = parent_or_empty(root, commit.sha)
            if not parent then
                local lead = ("couldn't read %s's parent"):format(commit.short)
                return notify(exec.with_stderr(lead, parent_err), vim.log.levels.ERROR)
            end
            local source = {
                old = parent,
                new = { kind = "rev", rev = commit.sha, label = commit.short },
            }
            local model = M.model(source, root, entry, branch)
            if view and view:is_open() then
                view:set_source(model)
            else
                view = require("differ").diff_model(model)
            end
        end,
        on_close = function()
            if view then
                view:close() -- idempotent, and :q leaves the window already gone
            end
            close_session_tab(session_tab)
            if release_reads then
                release_reads()
            end
        end,
    }):open()
    release_reads = cat_file.hold(root)
    history.return_tab = return_tab
    history.session_tab = session_tab
    history.root = root
    history.reopen = function()
        return {
            open = "range_history",
            opts = {
                root = root,
                range = range,
                position = opts.position,
                select = history:selection(),
                cursor = view and { view:cursor_new_line() },
            },
        }
    end
    restore_cursor(history, view, opts)
    return history
end

-- end the session when another buffer is swapped into `win` in place of `buf` (a picker,
-- :edit), handing `on_away` the swapped-in buffer; by default the session ends and
-- carries it out. a closed window is ignored. BufWinLeave fires before the swap lands,
-- hence the schedule
---@param win integer
---@param buf integer
---@param opts { group?: integer, on_away?: fun(foreign: integer) }
function M.guard(win, buf, opts)
    local tab = vim.api.nvim_win_get_tabpage(win)
    M.exempt(win)
    local on_away = opts.on_away
        or function(foreign)
            M.navigate_away(foreign, nil, tab)
        end
    vim.api.nvim_create_autocmd("BufWinLeave", {
        group = opts.group,
        buffer = buf,
        desc = "differ: end the session when its window is navigated away",
        callback = function()
            vim.schedule(function()
                if not vim.api.nvim_win_is_valid(win) then
                    return
                end
                local foreign = vim.api.nvim_win_get_buf(win)
                if foreign ~= buf and vim.api.nvim_buf_is_valid(foreign) then
                    on_away(foreign)
                end
            end)
        end,
    })
end

-- leave `win` to the session: the session tab watch never carries a file out of it
---@param win integer
function M.exempt(win)
    vim.w[win].differ_exempt = true
end

-- the cursor of the window in `tab` holding `buf`, the current window first
---@param tab integer
---@param buf integer
---@return integer[]|nil
local function cursor_in(tab, buf)
    if not vim.api.nvim_tabpage_is_valid(tab) then
        return nil
    end
    local current = vim.api.nvim_get_current_win()
    if
        vim.api.nvim_win_get_tabpage(current) == tab
        and vim.api.nvim_win_get_buf(current) == buf
    then
        return vim.api.nvim_win_get_cursor(current)
    end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_get_buf(win) == buf then
            return vim.api.nvim_win_get_cursor(win)
        end
    end
    return nil
end

-- the quickfix height and the location list showing in `tab`'s list windows
---@param tab integer
---@return { qf: integer|nil, loc: { height: integer, what: table }|nil }
local function lists_in(tab)
    local lists = {}
    if not vim.api.nvim_tabpage_is_valid(tab) then
        return lists
    end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        local kind = vim.fn.win_gettype(win)
        if kind == "quickfix" then
            lists.qf = vim.api.nvim_win_get_height(win)
        elseif kind == "loclist" and not lists.loc then
            lists.loc = {
                height = vim.api.nvim_win_get_height(win),
                what = vim.fn.getloclist(win, { items = 0, title = 0, idx = 0, context = 0 }),
            }
        end
    end
    return lists
end

-- reopen `lists` beside the current window and keep focus on it. a location list is
-- copied only onto a window without one of its own
---@param lists { qf: integer|nil, loc: { height: integer, what: table }|nil }
local function reopen_lists(lists)
    local win = vim.api.nvim_get_current_win()
    if lists.qf then
        vim.cmd("copen " .. lists.qf)
        vim.api.nvim_set_current_win(win)
    end
    if lists.loc and vim.fn.getloclist(win, { size = 0 }).size == 0 then
        vim.fn.setloclist(win, {}, " ", lists.loc.what)
        vim.cmd("lopen " .. lists.loc.height)
        vim.api.nvim_set_current_win(win)
    end
end

-- is `buf` a file in the git dir of the session in `tab`? git hands its editor those
-- (COMMIT_EDITMSG, git-rebase-todo, ...), and a linked worktree's git dir holds its own
---@param buf integer
---@param tab integer
---@return boolean
local function in_git_dir(buf, tab)
    local session = M.session_in_tab(tab)
    if not (session and session.root) then
        return false
    end
    local git_dir = M.git_dir(session.root)
    if not git_dir then
        return false
    end
    local name = vim.api.nvim_buf_get_name(buf)
    -- git reports the dir symlink-resolved
    local path = (vim.uv or vim.loop).fs_realpath(name) or vim.fs.normalize(name)
    return vim.startswith(path, git_dir .. "/")
end

-- a real file arrived in `win` in session tab `tab` outside the session's own windows
-- (a split off a list, :split file, <C-w>f): end the session and carry the file out
---@param win integer
---@param tab integer
local function carry_out(win, tab)
    if not vim.api.nvim_win_is_valid(win) or vim.w[win].differ_exempt then
        return
    end
    if vim.fn.win_gettype(win) ~= "" then
        return
    end
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].buftype ~= "" or in_git_dir(buf, tab) then
        return
    end
    M.navigate_away(buf, nil, tab)
end

-- watch every session tab for a real file opened outside the session's own windows.
-- BufWinEnter fires before the session exempts a window it is filling, hence the schedule
function M.watch_session_tabs()
    vim.api.nvim_create_autocmd("BufWinEnter", {
        group = vim.api.nvim_create_augroup("differ.git.watch", { clear = true }),
        desc = "differ: carry a file opened in a session tab out of the session",
        callback = function()
            local win = vim.api.nvim_get_current_win()
            local tab = vim.api.nvim_win_get_tabpage(win)
            vim.schedule(function()
                carry_out(win, tab)
            end)
        end,
    })
end

-- the user navigated away in place inside a differ window (a picker / :edit swapped a
-- buffer into the diff, panel or compose window). the session's windows live in their
-- own tabpage, so end the session and carry the swapped-in buffer out to the tab it was
-- launched from, else the navigation dies with the tab. a no-op once the session is
-- already gone (idempotent)
---@param repurposed integer|nil  the buffer the user navigated to, to re-home
---@param fallback_view differ.View|nil  a diff view to close when no session carries out
---@param tab integer|nil  the session's tab, the current one when nil
function M.navigate_away(repurposed, fallback_view, tab)
    tab = tab or vim.api.nvim_get_current_tabpage()
    local session = M.session_in_tab(tab)
    if not (session and session.close) then
        -- the _discard guard leaves the navigated window in place, so there's nothing
        -- to carry out
        if fallback_view then
            fallback_view:close()
        end
        return
    end
    local return_tab = session.return_tab
    -- a jump keeps its line: `:vimgrep | copen` focuses the list before this runs
    local cursor = nil
    if repurposed then
        cursor = cursor_in(tab, repurposed)
    end
    local lists = lists_in(tab)
    -- closing the session tab hides the buffer, which would destroy it before it's re-homed
    local bufhidden = nil
    if repurposed and vim.api.nvim_buf_is_valid(repurposed) then
        bufhidden = vim.bo[repurposed].bufhidden
        vim.bo[repurposed].bufhidden = "hide"
    end
    session.close() -- cascades to the diff view + the session tab
    if not (repurposed and vim.api.nvim_buf_is_valid(repurposed)) then
        return
    end
    if #vim.fn.win_findbuf(repurposed) == 0 then
        if return_tab and vim.api.nvim_tabpage_is_valid(return_tab) then
            vim.api.nvim_set_current_tabpage(return_tab)
        end
        vim.api.nvim_set_current_buf(repurposed)
        if cursor then
            vim.api.nvim_win_set_cursor(0, cursor)
        end
        reopen_lists(lists)
    end
    vim.bo[repurposed].bufhidden = bufhidden
end

-- :Differ close: tear down the whole local session: the panel (which closes the
-- diff view it drives via on_close) or, failing that, a bare diff view
function M.close()
    local panel = require("differ.panel").current()
    if panel then
        return panel:close()
    end
    local history = require("differ.history").current()
    if history then
        return history:close()
    end
    local view = require("differ.view").current()
    if view then
        return view:close()
    end
    notify("no differ view open")
end

M.live_row = live_row
M.drops_now = drops_now

return M
