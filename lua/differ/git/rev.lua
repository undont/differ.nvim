-- git source resolution: pure mapping from :Differ args to a (old, new) pair of
-- side refs, the `git diff` args that list that pairing's changed files, and a
-- parser for `--name-status -z` output. no nvim or subprocess here (exec lives
-- in git/init.lua) so this stays unit-testable under plain busted

local M = {}

---@class differ.git.Ref
---@field kind "worktree"|"index"|"rev"|"merge_base"
---@field rev string|nil    -- kind == "rev"
---@field base string|nil   -- kind == "merge_base": one side of the merge-base
---@field head string|nil   -- kind == "merge_base": the other side
---@field label string      -- display name (becomes old_rev/new_rev on the model)

---@class differ.git.Source
---@field old differ.git.Ref
---@field new differ.git.Ref

local WORKTREE = { kind = "worktree", label = "WORKTREE" }

---@param rev string
---@return differ.git.Ref
local function rev_ref(rev)
    return { kind = "rev", rev = rev, label = rev }
end

-- an unresolved merge-base ref; git/init.lua resolves it to a concrete rev
---@param base string
---@param head string
---@param label string
---@return differ.git.Ref
local function merge_base_ref(base, head, label)
    return { kind = "merge_base", base = base, head = head, label = label }
end

-- is `ref` safe to hand git as a positional argument. git reads any positional
-- beginning with `-` as an option, so a branch name is data git will happily execute:
-- `--upload-pack=<cmd>` is a valid ref name, and git runs <cmd> through a shell. a PR's
-- head_ref comes straight off the github api, so it is checked here, at the boundary,
-- rather than trusted per call site. a `--` separator is not the fix: it works for
-- fetch but turns `checkout` into a pathspec restore, which fails silently wrong.
-- these are git's own check-ref-format rules, the subset a branch name can break
---@param ref string
---@return boolean
function M.valid_ref(ref)
    return type(ref) == "string"
        and ref ~= ""
        and ref ~= "@"
        and ref:sub(1, 1) ~= "-"
        and ref:sub(1, 1) ~= "/"
        and ref:sub(-1) ~= "/"
        and ref:sub(-1) ~= "."
        and ref:sub(-5) ~= ".lock"
        and not ref:find("[%c ~^:?*%[\\]")
        and not ref:find("%.%.")
        and not ref:find("@{", 1, true)
        and not ref:find("//", 1, true)
end

-- resolve :Differ args into a source pairing. mirrors git/diffview rev
-- syntax so existing muscle memory carries over. these forms cover the whole
-- daily loop (uncommitted / branch-total / range / since-rev); staged-only has no
-- entry (staged/unstaged is a file-panel concern, not a diff-open flag):
--   (none)              -> HEAD vs worktree              (all uncommitted changes)
--   <a>..<b>            -> <a> vs <b>                     (plain two-dot range)
--   <a>...<b>           -> merge-base(a,b) vs <b>         (three-dot; since they diverged)
--   <a>...              -> merge-base(a,HEAD) vs worktree (branch total, incl. uncommitted)
--   <a> <b>             -> <a> vs <b>
--   <rev>               -> <rev> vs worktree             (changes since <rev>, incl. uncommitted)
---@param args string[]|nil
---@return differ.git.Source
function M.source(args)
    args = args or {}
    local first = args[1]
    if first == nil or first == "" then
        return { old = rev_ref("HEAD"), new = WORKTREE }
    end
    -- three-dot before two-dot (it's a superset). empty RHS is the branch-total
    -- convenience: merge-base vs the working tree, so uncommitted work is included
    local ta, tb = first:match("^(.-)%.%.%.(.*)$")
    if ta and ta ~= "" then
        if tb == "" then
            return { old = merge_base_ref(ta, "HEAD", ta .. "..."), new = WORKTREE }
        end
        return { old = merge_base_ref(ta, tb, ta .. "..." .. tb), new = rev_ref(tb) }
    end
    local a, b = first:match("^(.-)%.%.(.+)$")
    if a and a ~= "" and b then
        return { old = rev_ref(a), new = rev_ref(b) }
    end
    if args[2] and args[2] ~= "" then
        return { old = rev_ref(first), new = rev_ref(args[2]) }
    end
    return { old = rev_ref(first), new = WORKTREE }
end

-- whether a (old, new) label pairing puts the file on disk on the new side, editable in
-- place: HEAD/index vs worktree, and HEAD vs index
---@param old string
---@param new string
---@return boolean
function M.editable(old, new)
    if new == "WORKTREE" then
        return old == "HEAD" or old == "INDEX"
    end
    return new == "INDEX" and old == "HEAD"
end

-- the arguments to append after `git diff --name-status -z` to list this source's
-- changed files. expects a *resolved* source (merge_base already turned into a
-- rev by git/init.lua), so old is always a rev:
--   rev vs worktree -> `git diff <rev>`   (uncommitted diff against rev)
--   rev vs rev      -> `git diff <a> <b>`
---@param source differ.git.Source
---@return string[]
function M.diff_args(source)
    local o, n = source.old, source.new
    if n.kind == "worktree" then
        return { o.rev }
    end
    return { o.rev, n.rev }
end

-- the old/new file modes off a `git diff --raw` run, whose first line is
-- ":<oldmode> <newmode> <oldsha> <newsha> <status>\t<path>"
---@param out string
---@return string|nil old_mode, string|nil new_mode
function M.parse_raw_modes(out)
    return out:match("^:(%d+) (%d+) ")
end

-- split a NUL-delimited byte string into fields. pure (avoids vim.split's vim dep)
-- and trailing-NUL tolerant, matching git's `-z` framing
---@param s string
---@return string[]
local function nul_split(s)
    local out, start = {}, 1
    while start <= #s do
        local z = s:find("\0", start, true)
        if not z then
            out[#out + 1] = s:sub(start)
            break
        end
        out[#out + 1] = s:sub(start, z - 1)
        start = z + 1
    end
    return out
end

---@class differ.git.ChangedFile
---@field status string                -- single-letter: A/M/D/R/C/T...
---@field path string
---@field previous_path string|nil     -- source path on rename/copy

-- parse `git diff --name-status -z [...]` output. rename/copy records carry the
-- similarity-suffixed status (e.g. "R100") followed by old then new path
---@param out string
---@return differ.git.ChangedFile[]
function M.parse_name_status(out)
    local toks = nul_split(out)
    local files, i = {}, 1
    while i <= #toks do
        local status = toks[i]
        i = i + 1
        if status == "" then
            break -- trailing empty field from the final NUL
        end
        local code = status:sub(1, 1)
        if code == "R" or code == "C" then
            local prev, path = toks[i], toks[i + 1]
            i = i + 2
            files[#files + 1] = { status = code, path = path, previous_path = prev }
        else
            files[#files + 1] = { status = code, path = toks[i] }
            i = i + 1
        end
    end
    return files
end

---@class differ.git.RawFile: differ.git.ChangedFile
---@field old_mode string
---@field new_mode string

-- parse `git diff --raw -z [...]`. each record is ":<oldmode> <newmode> <oldsha>
-- <newsha> <status>" then its path, or old then new path on a rename/copy
---@param out string
---@return differ.git.RawFile[]
function M.parse_raw(out)
    local toks = nul_split(out)
    local files, i = {}, 1
    while i <= #toks do
        local old_mode, new_mode, code = toks[i]:match("^:(%d+) (%d+) %S+ %S+ (%a)")
        i = i + 1
        if not old_mode then
            break
        end
        local file = { status = code, old_mode = old_mode, new_mode = new_mode, path = toks[i] }
        i = i + 1
        if code == "R" or code == "C" then
            file.previous_path, file.path = file.path, toks[i]
            i = i + 1
        end
        files[#files + 1] = file
    end
    return files
end

---@class differ.git.StatusEntry
---@field x string                  -- index/staged status letter (" " if clean)
---@field y string                  -- worktree/unstaged status letter (" " if clean)
---@field path string
---@field previous_path string|nil  -- source path on rename/copy
---@field modes differ.git.Modes|nil  -- tracked, unconflicted rows
---@field index_sha string|nil  -- the stage-0 blob, all zeros when the index has none
---@field nested boolean|nil  -- an untracked git repo, listed whole

---@class differ.git.Modes
---@field head string
---@field index string
---@field worktree string

-- the fields between XY and the path in each `status --porcelain=v2` record kind: `1`
-- ordinary, `2` rename/copy (its source path is the next NUL field), `u` unmerged
local STATUS_FIELDS = { ["1"] = 6, ["2"] = 7, u = 8 }

-- a v2 XY letter, with git's `.` for unchanged read as v1's " "
---@param c string
---@return string
local function status_letter(c)
    if c == "." then
        return " "
    end
    return c
end

-- an untracked path as git lists it, and whether it names a nested repo: git stops at
-- one and lists it as the dir with a trailing `/`, which is stripped
---@param path string
---@return string path, boolean|nil nested
function M.untracked_path(path)
    if path:sub(-1) == "/" then
        return path:sub(1, -2), true
    end
    return path, nil
end

-- parse `git status --porcelain=v2 --branch -z -uall`. X is the staged (HEAD<->index)
-- state, Y the unstaged (index<->worktree) state. untracked
-- and ignored records take their kind for both letters. the HEAD commit is nil on an
-- unborn branch and the branch nil on a detached HEAD
---@param out string
---@return differ.git.StatusEntry[] entries, string|nil head, string|nil branch
function M.parse_status(out)
    local toks = nul_split(out)
    local entries, i = {}, 1
    local head, branch ---@type string|nil, string|nil
    while i <= #toks do
        local rec = toks[i]
        i = i + 1
        local kind = rec:sub(1, 1)
        local fields = STATUS_FIELDS[kind]
        if kind == "#" then
            local key, value = rec:match("^# (%S+) (.*)$")
            if key == "branch.oid" and value ~= "(initial)" then
                head = value
            elseif key == "branch.head" and value ~= "(detached)" then
                branch = value
            end
        elseif kind == "?" then
            local path, nested = M.untracked_path(rec:sub(3))
            entries[#entries + 1] = { x = kind, y = kind, path = path, nested = nested }
        elseif kind == "!" then
            entries[#entries + 1] = { x = kind, y = kind, path = rec:sub(3) }
        elseif fields then
            local entry = {
                x = status_letter(rec:sub(3, 3)),
                y = status_letter(rec:sub(4, 4)),
                path = rec:match("^%S %S%S" .. (" %S+"):rep(fields) .. " (.*)$"),
            }
            if kind ~= "u" then
                local mh, mi, mw, hi = rec:match("^%S %S%S %S+ (%d+) (%d+) (%d+) %x+ (%x+) ")
                entry.modes = { head = mh, index = mi, worktree = mw }
                entry.index_sha = hi
            end
            if kind == "2" then
                entry.previous_path = toks[i]
                i = i + 1
            end
            entries[#entries + 1] = entry
        end
    end
    return entries, head, branch
end

-- parse `git diff --numstat -z` into a path -> {additions, deletions} map
-- (slice B). a normal record is `<add>\t<del>\t<path>`; a rename leaves the path
-- field empty and emits the old then new path as the next two NUL fields (we key
-- on the new path). binary files report `-` counts, which become 0
---@param out string
---@return table<string, { additions: integer, deletions: integer }>
function M.parse_numstat(out)
    local toks = nul_split(out)
    local counts, i = {}, 1
    while i <= #toks do
        local rec = toks[i]
        i = i + 1
        if rec == "" then
            break
        end
        local add, del, path = rec:match("^(%S+)\t(%S+)\t(.*)$")
        if add then
            if path == "" then -- rename: old then new follow
                path = toks[i + 1]
                i = i + 2
            end
            counts[path] = { additions = tonumber(add) or 0, deletions = tonumber(del) or 0 }
        end
    end
    return counts
end

-- parse a bare NUL-separated path list (`git diff --name-only -z`,
-- `git ls-files -z`). each path appears once; the trailing NUL leaves an
-- empty field we drop
---@param out string
---@return string[]
function M.parse_paths(out)
    local paths = {}
    for _, p in ipairs(nul_split(out)) do
        if p ~= "" then
            paths[#paths + 1] = p
        end
    end
    return paths
end

-- parse `git diff --name-only --diff-filter=U -z` into the conflicted paths
---@param out string
---@return string[]
function M.parse_unmerged(out)
    return M.parse_paths(out)
end

return M
