-- runs under headless nvim against a throwaway repo with a real merge conflict:
-- exercises the slice-2 merge session end-to-end (layout, region highlight, conflict
-- nav). identity is pinned inline so commits work without a global gitconfig

-- some specs change cwd, and the runner's package.path is relative to the repo
local repo_dir = vim.fn.getcwd()
package.path = ("%s/lua/?.lua;%s/lua/?/init.lua;%s/?.lua;"):format(repo_dir, repo_dir, repo_dir)
    .. package.path

local merge = require("differ.merge")
local fixture = require("test.nvim.fixture")

local function git(cwd, ...)
    local args =
        { "git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "init.defaultBranch=main" }
    vim.list_extend(args, { ... })
    return vim.system(args, { cwd = cwd, text = true }):wait()
end

local function git_ok(cwd, ...)
    local res = git(cwd, ...)
    assert(
        res.code == 0,
        "git failed: " .. table.concat({ ... }, " ") .. "\n" .. (res.stderr or "")
    )
    return res.stdout
end

local function write(path, content)
    local fd = assert(io.open(path, "wb"))
    fd:write(content)
    fd:close()
end

-- a repo on `main` where `main` and `feature` both changed line 2 of f.txt
local diverged_repo = fixture.cached(function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/f.txt", "a\nb\nc\n")
    git_ok(root, "add", "f.txt")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", "a\nTHEIRS\nc\n")
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/f.txt", "a\nOURS\nc\n")
    git_ok(root, "commit", "-q", "-am", "ours")
    return root
end)

-- a repo where merging `feature` into `main` conflicts on f.txt (both changed line 2).
-- `style` picks the merge.conflictStyle: nil for git's default, "diff3" to get the
-- ||||||| base marker as well
---@param style string|nil
local conflict_repo = fixture.cached(function(style)
    local root = diverged_repo()
    if style then
        git(root, "-c", "merge.conflictStyle=" .. style, "merge", "feature")
    else
        git(root, "merge", "feature") -- conflicts: exit non-zero, expected
    end
    return root
end)

-- a diverged repo stopped on f.txt's conflict by `op`, each its own way of replaying one
-- side onto the other; "stash" pops a stash over a conflicting commit, which has no --continue
---@param op "merge"|"rebase"|"rebase-apply"|"am"|"cherry-pick"|"revert"|"stash"
local operation_repo = fixture.cached(function(op)
    local root = diverged_repo()
    if op == "merge" then
        git(root, "merge", "feature")
    elseif op == "rebase" then
        git_ok(root, "checkout", "-q", "feature")
        git(root, "rebase", "main")
    elseif op == "rebase-apply" then
        git_ok(root, "checkout", "-q", "feature")
        git(root, "rebase", "--apply", "main")
    elseif op == "am" then
        local patch = root .. "/../" .. vim.fn.fnamemodify(root, ":t") .. ".patch"
        write(patch, git_ok(root, "format-patch", "-1", "--stdout", "feature"))
        git(root, "am", "-3", patch)
    elseif op == "cherry-pick" then
        git(root, "cherry-pick", "feature")
    elseif op == "revert" then
        write(root .. "/f.txt", "a\nLATER\nc\n")
        git_ok(root, "commit", "-q", "-am", "later")
        git(root, "revert", "--no-edit", "HEAD~1")
    elseif op == "stash" then
        write(root .. "/f.txt", "a\nSTASHED\nc\n")
        git_ok(root, "stash", "-q")
        git_ok(root, "checkout", "-q", "feature")
        git(root, "stash", "pop")
    end
    return root
end)

-- a stash pop that conflicts on both f.txt and g.txt, with no operation in progress
local stash_repo_two = fixture.cached(function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/f.txt", "a\nb\nc\n")
    write(root .. "/g.txt", "a\nb\nc\n")
    git_ok(root, "add", ".")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", "a\nTHEIRS\nc\n")
    write(root .. "/g.txt", "a\nTHEIRS\nc\n")
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "-")
    write(root .. "/f.txt", "a\nSTASHED\nc\n")
    write(root .. "/g.txt", "a\nSTASHED\nc\n")
    git_ok(root, "stash", "-q")
    git_ok(root, "checkout", "-q", "feature")
    git(root, "stash", "pop")
    return root
end)

-- a repo with a single conflict buried in a long file, so the unchanged spans either side
-- are large enough to fold (the small repo's block fills the file and folds nothing)
local conflict_repo_big = fixture.cached(function()
    local function body(mid)
        local out = {}
        for i = 1, 14 do
            out[#out + 1] = "line" .. i
        end
        out[#out + 1] = mid
        for i = 15, 30 do
            out[#out + 1] = "line" .. i
        end
        return table.concat(out, "\n") .. "\n"
    end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/f.txt", body("base15"))
    git_ok(root, "add", "f.txt")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", body("THEIRS15"))
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/f.txt", body("OURS15"))
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo with three separate conflicts down one long file, so ]x has to walk and wrap and
-- the last conflict sits near EOF (where a scroll-bound input pane used to drag the result
-- cursor off-target and stall ]x)
local conflict_repo_multi = fixture.cached(function()
    local function body(a, b, c)
        local out = {}
        for i = 1, 30 do
            if i == 5 then
                out[#out + 1] = a
            elseif i == 15 then
                out[#out + 1] = b
            elseif i == 25 then
                out[#out + 1] = c
            else
                out[#out + 1] = "line" .. i
            end
        end
        return table.concat(out, "\n") .. "\n"
    end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/f.txt", body("base5", "base15", "base25"))
    git_ok(root, "add", "f.txt")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", body("THEIRS5", "THEIRS15", "THEIRS25"))
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/f.txt", body("OURS5", "OURS15", "OURS25"))
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where both sides change lines 2-3 of four, so each input slab spans two rows
-- with an unchanged line after it
local conflict_repo_tall = fixture.cached(function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/f.txt", "a\nb\nc\nd\n")
    git_ok(root, "add", "f.txt")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", "a\nTHEIRS1\nTHEIRS2\nd\n")
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/f.txt", "a\nOURS1\nOURS2\nd\n")
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where both sides change two spots two unchanged lines apart. ort coalesces them
-- into one conflict block while git merge-file keeps them separate, which is the grouping
-- disagreement base recovery has to map across (a gap of four or more stops coalescing)
local conflict_repo_coalesced = fixture.cached(function()
    local function body(a, b)
        return table.concat({ a, "pad1", "pad2", b }, "\n") .. "\n"
    end
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/f.txt", body("A", "B"))
    git_ok(root, "add", "f.txt")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", body("A_THEIRS", "B_THEIRS"))
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/f.txt", body("A_OURS", "B_OURS"))
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where both branches independently add the same path, so the merge carries no `:1:`
-- stage: there is no ancestor for the base pane to show or for take-base to restore
local conflict_repo_add_add = fixture.cached(function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/seed.txt", "seed\n")
    git_ok(root, "add", "seed.txt")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", "theirs1\ntheirs2\n")
    git_ok(root, "add", "f.txt")
    git_ok(root, "commit", "-q", "-m", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/f.txt", "ours1\nours2\n")
    git_ok(root, "add", "f.txt")
    git_ok(root, "commit", "-q", "-m", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where merging `feature` conflicts on TWO files (f.txt then g.txt), to exercise
-- ]f/[f stepping through the conflict set
local conflict_repo_two = fixture.cached(function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/f.txt", "a\nb\nc\n")
    write(root .. "/g.txt", "a\nb\nc\n")
    git_ok(root, "add", "f.txt", "g.txt")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", "a\nTHEIRS\nc\n")
    write(root .. "/g.txt", "a\nTHEIRS\nc\n")
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/f.txt", "a\nOURS\nc\n")
    write(root .. "/g.txt", "a\nOURS\nc\n")
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where merging `feature` conflicts on notes.md's body while ours added a setext
-- heading whose `=======` underline merges cleanly above the conflict
local setext_repo = fixture.cached(function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/notes.md", "Notes\n\na\nb\nbody\n")
    git_ok(root, "add", "notes.md")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/notes.md", "Notes\n\na\nb\nTHEIRS\n")
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/notes.md", "Heading\n=======\n\na\nb\nOURS\n")
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where merging `feature` leaves a.txt modify/delete, sorted before a content
-- conflict in each of `files`. `deleter` is the side that deletes it, theirs by default
---@param files string[]
---@param deleter "ours"|"theirs"|nil
local conflict_repo_modify_delete = fixture.cached(function(files, deleter)
    local root = vim.fn.tempname()
    local function change_a(side)
        if side == (deleter or "theirs") then
            git_ok(root, "rm", "-q", "a.txt")
        else
            write(root .. "/a.txt", side:upper() .. "\n")
        end
    end
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/a.txt", "a\n")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nb\nc\n")
    end
    git_ok(root, "add", ".")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    change_a("theirs")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nTHEIRS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    change_a("ours")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nOURS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where merging `feature` renames a.txt on both sides, a-ours.txt and a-theirs.txt,
-- leaving them AU and UA and a.txt DD, sorted before a content conflict in each of `files`.
-- with `link`, a.txt is a symlink to target.txt
---@param files string[]
---@param link boolean|nil
local conflict_repo_renamed = fixture.cached(function(files, link)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    if link then
        write(root .. "/target.txt", "target\n")
        vim.uv.fs_symlink("target.txt", root .. "/a.txt")
    else
        write(root .. "/a.txt", "renamed\n")
    end
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nb\nc\n")
    end
    git_ok(root, "add", ".")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    git_ok(root, "mv", "a.txt", "a-theirs.txt")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nTHEIRS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    git_ok(root, "mv", "a.txt", "a-ours.txt")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nOURS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where merging `feature` conflicts on the gitlink a-sub (no submodule checked out),
-- sorted before a content conflict in each of `files`
---@param files string[]
local conflict_repo_submodule = fixture.cached(function(files)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nb\nc\n")
    end
    git_ok(root, "add", ".")
    local tree = vim.trim(git_ok(root, "write-tree"))
    local function gitlink(msg)
        local commit = vim.trim(git_ok(root, "commit-tree", "-m", msg, tree))
        git_ok(root, "update-index", "--add", "--cacheinfo", "160000," .. commit .. ",a-sub")
    end
    gitlink("base")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    gitlink("theirs")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nTHEIRS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    gitlink("ours")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nOURS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where merging `feature` conflicts on a.lnk, a symlink to ours-target, base-target
-- or theirs-target (none exist), sorted before a content conflict in each of `files`
---@param files string[]
local conflict_repo_symlink = fixture.cached(function(files)
    local root = vim.fn.tempname()
    local function link(target)
        vim.fn.delete(root .. "/a.lnk")
        vim.uv.fs_symlink(target, root .. "/a.lnk")
    end
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    link("base-target")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nb\nc\n")
    end
    git_ok(root, "add", ".")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    link("theirs-target")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nTHEIRS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    link("ours-target")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nOURS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where merging `feature` leaves a.lnk modify/delete: `deleter` deletes the link,
-- the other side points it at target.txt instead of f.txt. sorted before a content
-- conflict in each of `files`
---@param files string[]
---@param deleter "ours"|"theirs"
local conflict_repo_symlink_modify_delete = fixture.cached(function(files, deleter)
    local root = vim.fn.tempname()
    local function change_link(side)
        if side == deleter then
            git_ok(root, "rm", "-q", "a.lnk")
        else
            vim.fn.delete(root .. "/a.lnk")
            vim.uv.fs_symlink("target.txt", root .. "/a.lnk")
            git_ok(root, "add", "a.lnk")
        end
    end
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/target.txt", "target\n")
    vim.uv.fs_symlink("f.txt", root .. "/a.lnk")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nb\nc\n")
    end
    git_ok(root, "add", ".")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    change_link("theirs")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nTHEIRS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    change_link("ours")
    for _, f in ipairs(files) do
        write(root .. "/" .. f, "a\nOURS\nc\n")
    end
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

-- a repo where merging `feature` conflicts on a.bin, a binary file git writes no markers
-- into, sorted before a content conflict in f.txt. `kind` "add" adds a.bin on both sides
-- (no base), "delete" deletes it on theirs
---@param kind "add"|"delete"|nil
local conflict_repo_binary = fixture.cached(function(kind)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    if kind ~= "add" then
        write(root .. "/a.bin", "base\0")
    end
    write(root .. "/f.txt", "a\nb\nc\n")
    git_ok(root, "add", ".")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    if kind == "delete" then
        git_ok(root, "rm", "-q", "a.bin")
    else
        write(root .. "/a.bin", "theirs\0")
    end
    write(root .. "/f.txt", "a\nTHEIRS\nc\n")
    git_ok(root, "add", ".")
    git_ok(root, "commit", "-q", "-m", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/a.bin", "ours\0")
    write(root .. "/f.txt", "a\nOURS\nc\n")
    git_ok(root, "add", ".")
    git_ok(root, "commit", "-q", "-m", "ours")
    git(root, "merge", "feature")
    return root
end)

-- winbar text without its %#Group# / %* highlight items
---@param bar string
---@return string
-- conflict_repo's f.txt conflict, written with 9-char markers by a `conflict-marker-size`
-- attribute
local conflict_repo_size9 = fixture.cached(function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git_ok(root, "init", "-q")
    write(root .. "/.gitattributes", "f.txt conflict-marker-size=9\n")
    write(root .. "/f.txt", "a\nb\nc\n")
    git_ok(root, "add", ".gitattributes", "f.txt")
    git_ok(root, "commit", "-q", "-m", "base")
    git_ok(root, "checkout", "-q", "-b", "feature")
    write(root .. "/f.txt", "a\nTHEIRS\nc\n")
    git_ok(root, "commit", "-q", "-am", "theirs")
    git_ok(root, "checkout", "-q", "main")
    write(root .. "/f.txt", "a\nOURS\nc\n")
    git_ok(root, "commit", "-q", "-am", "ours")
    git(root, "merge", "feature")
    return root
end)

local function plain(bar)
    return (bar:gsub("%%#[^#]*#", ""):gsub("%%%*", ""))
end

local merge_ns = vim.api.nvim_create_namespace("differ.merge")
local flash_ns = vim.api.nvim_create_namespace("differ.merge.flash")

-- open the merge tool on a file no other window shows, from an untracked one beside it
local function open_unshown(root, relpath, layout)
    write(root .. "/untracked.txt", "x\n")
    vim.cmd.edit(root .. "/untracked.txt")
    merge.open({ path = root .. "/" .. relpath, layout = layout })
    return assert(merge.current())
end

-- whether the current window carries none of the merge tool's window dressing
local function assert_undressed()
    assert.are.equal("", vim.api.nvim_get_option_value("winbar", { scope = "local" }))
    for _, opt in ipairs({ "number", "signcolumn", "cursorline", "scrollbind", "foldmethod" }) do
        assert.are.equal(vim.go[opt], vim.wo[opt], opt)
    end
end

describe(":Differ mergetool", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    it("notifies rather than opening when invoked outside a git repository", function()
        -- warm the require cache before chdir makes it unresolvable
        require("differ.git")
        require("differ.panel")
        require("differ.history")
        local outside = vim.fn.tempname()
        vim.fn.mkdir(outside, "p")
        local cwd = vim.fn.getcwd()
        vim.cmd("enew") -- an unnamed scratch buffer, so M.open falls back to cwd
        vim.fn.chdir(outside)
        _G.notifs = {}
        merge.open({})
        vim.fn.chdir(cwd)
        assert.is_nil(merge.current())
        assert.are.equal("differ: not inside a git repository", _G.notifs[1].msg)
        assert.are.equal(vim.log.levels.WARN, _G.notifs[1].level)
    end)

    it("opens a session over the conflicted current file", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})

        local s = merge.current()
        assert.is_not_nil(s)
        assert.are.equal("f.txt", s.path)
        -- three windows in the session tab: ours, theirs, result
        assert.are.equal(3, #vim.api.nvim_tabpage_list_wins(0))
    end)

    it("shows the markers in the result and highlights the conflict block", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()

        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        local has_marker = false
        for _, l in ipairs(lines) do
            if l:sub(1, 7) == "<<<<<<<" then
                has_marker = true
            end
        end
        assert.is_true(has_marker)

        local marks = vim.api.nvim_buf_get_extmarks(s.result_buf, merge_ns, 0, -1, {})
        assert.is_true(#marks > 0)
    end)

    it("lands on the first conflict", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local first = s.regions[1].result_start
        assert.are.equal(first, vim.api.nvim_win_get_cursor(s.result_win)[1])
    end)

    it("shows the base column under diff4", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        assert.are.equal(4, #vim.api.nvim_tabpage_list_wins(0))
    end)

    it("keeps a float moved into the session tab on TabEnter", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        local buf = vim.api.nvim_create_buf(false, true)
        local float = vim.api.nvim_open_win(
            buf,
            false,
            { relative = "editor", row = 1, col = 1, width = 5, height = 1 }
        )
        -- how ui2 carries its cmdline and message floats along to a newly entered tab
        vim.api.nvim_create_autocmd("TabEnter", {
            once = true,
            callback = function()
                vim.api.nvim_win_set_config(float, { win = vim.api.nvim_tabpage_get_win(0) })
            end,
        })
        merge.open({})

        assert.is_true(vim.api.nvim_win_is_valid(float))
        assert.are.equal(vim.api.nvim_get_current_tabpage(), vim.api.nvim_win_get_tabpage(float))
        local normal = vim.tbl_filter(function(w)
            return vim.api.nvim_win_get_config(w).relative == ""
        end, vim.api.nvim_tabpage_list_wins(0))
        assert.are.equal(3, #normal)
    end)

    it("closes cleanly", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        merge.close()
        assert.is_nil(merge.current())
    end)

    it("hands the result buffer back without its window options", function()
        local root = conflict_repo()
        open_unshown(root, "f.txt")
        merge.close()
        vim.cmd.edit(root .. "/f.txt")
        assert_undressed()
    end)

    -- 'wrap' in each input pane, then in the result
    local function pane_wraps()
        local s = assert(merge.current())
        local inputs = {}
        for _, inp in ipairs(s.inputs) do
            inputs[#inputs + 1] = vim.wo[inp.win].wrap
        end
        return inputs, vim.wo[s.result_win].wrap
    end

    it("follows the user's wrap in every pane", function()
        for _, wrap in ipairs({ true, false }) do
            local root = conflict_repo()
            vim.cmd("enew | set " .. (wrap and "wrap" or "nowrap"))
            open_unshown(root, "f.txt", "diff4")
            local inputs, result = pane_wraps()
            assert.are.same({ wrap, wrap, wrap }, inputs)
            assert.are.equal(wrap, result)
            merge.close()
        end
        vim.cmd("enew | set wrap&")
    end)

    it("keeps a :setlocal wrap on the result file through the session", function()
        for _, wrap in ipairs({ true, false }) do
            local root = conflict_repo()
            vim.cmd("enew | set " .. (wrap and "nowrap" or "wrap"))
            vim.cmd.edit(root .. "/f.txt")
            vim.cmd("setlocal " .. (wrap and "wrap" or "nowrap"))
            open_unshown(root, "f.txt") -- so only the buffer's stored options carry it
            local inputs, result = pane_wraps()
            assert.are.same({ not wrap, not wrap }, inputs)
            assert.are.equal(wrap, result)
            merge.close()
            vim.cmd.edit(root .. "/f.txt")
            assert.are.equal(wrap, vim.wo.wrap)
            assert.are.equal(not wrap, vim.go.wrap)
        end
        vim.cmd("enew | set wrap&")
    end)

    it("hands the result buffer's own keymap back", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        local buf = vim.api.nvim_get_current_buf()
        vim.keymap.set("n", "<leader>ca", "<Nop>", { buffer = buf, desc = "code action" })
        merge.open()
        assert.are.equal("differ: take both", vim.fn.maparg("<leader>ca", "n", false, true).desc)
        merge.close()
        vim.api.nvim_set_current_buf(buf)
        assert.are.equal("code action", vim.fn.maparg("<leader>ca", "n", false, true).desc)
    end)

    it("keeps a keymap set over the merge tool's during the session", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        local buf = vim.api.nvim_get_current_buf()
        merge.open()
        vim.keymap.set("n", "<leader>ca", "<Nop>", { buffer = buf, desc = "code action" })
        merge.close()
        vim.api.nvim_set_current_buf(buf)
        assert.are.equal("code action", vim.fn.maparg("<leader>ca", "n", false, true).desc)
        assert.are.same({}, vim.fn.maparg("<leader>ct", "n", false, true))
    end)

    it("leaves q to native macro recording on the editable result buffer", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(s.result_buf, "n")) do
            assert.are_not.equal("q", m.lhs) -- :Differ close ends the session instead
        end
        merge.close()
    end)

    it("widens a short timeoutlen in the result buffer and restores it on close", function()
        local root = conflict_repo()
        local saved = vim.o.timeoutlen
        vim.o.timeoutlen = 200 -- a short which-key-style window the chords can't land in
        vim.cmd.edit(root .. "/f.txt")
        merge.open({}) -- lands in the result buffer, firing the bump
        assert.is_true(vim.o.timeoutlen >= 1000)
        merge.close()
        assert.are.equal(200, vim.o.timeoutlen)
        vim.o.timeoutlen = saved
    end)

    it("never lowers an already-generous timeoutlen", function()
        local root = conflict_repo()
        local saved = vim.o.timeoutlen
        vim.o.timeoutlen = 1500
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        assert.are.equal(1500, vim.o.timeoutlen)
        merge.close()
        assert.are.equal(1500, vim.o.timeoutlen)
        vim.o.timeoutlen = saved
    end)

    it("opens a g? keymap cheatsheet listing the conflict verbs", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()

        local cb
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(s.result_buf, "n")) do
            if m.desc == "differ: keymap help" then
                cb = m.callback
            end
        end
        assert.is_not_nil(cb)

        cb() -- opens the floating cheatsheet
        local float
        for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_config(w).relative ~= "" then
                float = w
            end
        end
        assert.is_not_nil(float)
        local txt = table.concat(
            vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(float), 0, -1, false),
            "\n"
        )
        assert.is_true(txt:find("take ours", 1, true) ~= nil)
        assert.is_true(txt:find("next / previous conflict", 1, true) ~= nil)
        vim.api.nvim_win_close(float, true)
    end)

    it("binds conflict nav and g? on the input panes, with a pane-scoped cheatsheet", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()

        local function callback(buf, desc)
            for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
                if m.desc == desc then
                    return m.callback
                end
            end
        end
        for _, buf in ipairs(s.bufs) do
            assert.is_not_nil(callback(buf, "differ: next conflict"))
            assert.is_not_nil(callback(buf, "differ: previous conflict"))
            assert.is_not_nil(callback(buf, "differ: keymap help"))
        end

        local inp = s.inputs[1]
        vim.api.nvim_set_current_win(inp.win)
        vim.api.nvim_win_set_cursor(s.result_win, { 1, 0 })
        callback(s.bufs[1], "differ: next conflict")()
        assert.are.equal(s.regions[1].result_start, vim.api.nvim_win_get_cursor(s.result_win)[1])
        assert.are.equal(inp.win, vim.api.nvim_get_current_win()) -- focus stays on the input

        callback(s.bufs[1], "differ: keymap help")()
        local float
        for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_config(w).relative ~= "" then
                float = w
            end
        end
        assert.is_not_nil(float)
        local txt = table.concat(
            vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(float), 0, -1, false),
            "\n"
        )
        assert.is_true(txt:find("next / previous conflict", 1, true) ~= nil)
        assert.is_nil(txt:find("take ours", 1, true))
        assert.is_nil(txt:find("marker line", 1, true))
        vim.api.nvim_win_close(float, true)
    end)

    it("opts the result buffer out of format-on-save and restores it on close", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        assert.is_true(vim.b[s.result_buf].disable_autoformat)
        local buf = s.result_buf
        merge.close()
        assert.is_nil(vim.b[buf].disable_autoformat) -- restored to its prior (unset) value
    end)

    it("disables diagnostics on the result buffer and restores them on close", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local buf = merge.current().result_buf
        local seen = {}
        vim.api.nvim_create_autocmd("DiagnosticChanged", {
            buffer = buf,
            callback = function()
                seen[#seen + 1] = vim.diagnostic.is_enabled({ bufnr = buf })
            end,
        })
        local ns = vim.api.nvim_create_namespace("differ.test.diag")
        vim.diagnostic.set(ns, buf, { { lnum = 0, col = 0, message = "x", severity = 1 } })
        assert.is_true(#seen > 0)
        assert.is_false(vim.tbl_contains(seen, true)) -- a later renderer sees them off
        assert.are.same({}, vim.diagnostic.get(buf))
        merge.close()
        assert.is_true(vim.diagnostic.is_enabled({ bufnr = buf }))
    end)
end)

-- fire a buffer-local keymap by its description, so the test doesn't depend on <leader>
local function fire(buf, desc)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
        if m.desc == desc and m.callback then
            m.callback()
            return true
        end
    end
    return false
end

-- run `fn` with vim.fn.confirm answering `choice` (1 yes, 2 no), returning the prompt
local function confirming(choice, fn)
    local orig, prompt = vim.fn.confirm, nil
    vim.fn.confirm = function(msg)
        prompt = msg
        return choice
    end
    local ok, err = pcall(fn)
    vim.fn.confirm = orig
    assert(ok, err)
    return prompt
end

local function has_marker(buf)
    for _, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if l:sub(1, 7) == "<<<<<<<" then
            return true
        end
    end
    return false
end

-- take ours and settle it, as ]f and gC do first
local function take_ours_and_settle(s)
    fire(s.result_buf, "differ: take ours")
    return merge.settle()
end

-- wait until the session's git-dir watcher delivers events. on macOS a new watch goes
-- live on libuv's FSEvents thread some time after it starts; a change before then is lost
local function watching(s)
    local files = require("differ.merge.files")
    local on_git_change, seen = files.on_git_change, false
    files.on_git_change = function(this)
        seen = seen or this == s
        return on_git_change(this)
    end
    local live = false
    for _ = 1, 30 do
        -- a write inside the wait's condition wakes the wait again at once, and every
        -- event restarts the watcher's debounce
        write(s.root .. "/.git/differ-spec-probe", tostring(vim.uv.hrtime()))
        live = vim.wait(100, function()
            return seen
        end, 10)
        if live then
            break
        end
    end
    files.on_git_change = on_git_change
    assert(live, "the watcher never went live")
end

-- run `fn`, then wait for the session's git-dir watcher to handle a change
local function after_git_change(s, fn)
    watching(s)
    local files = require("differ.merge.files")
    local on_git_change, seen = files.on_git_change, false
    files.on_git_change = function(this)
        if this == s then
            seen = true
        end
        return on_git_change(this)
    end
    local ok, err = pcall(fn)
    local handled = false
    if ok then
        handled = vim.wait(3000, function()
            return seen
        end)
    end
    files.on_git_change = on_git_change
    assert(ok, err)
    assert(handled, "the watcher never handled a change")
end

describe(":Differ mergetool resolution", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    it("takes ours for the conflict under the cursor, stripping the markers", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        assert.is_true(fire(s.result_buf, "differ: take ours"))
        assert.is_false(has_marker(s.result_buf))
        assert.are.same(
            { "a", "OURS", "c" },
            vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        )
    end)

    it("takes both in ours-then-theirs order", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        fire(s.result_buf, "differ: take both")
        assert.are.same(
            { "a", "OURS", "THEIRS", "c" },
            vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        )
    end)

    it("leaves a marker-free write conflicted, staging it on a settle", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        fire(s.result_buf, "differ: take ours")
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
        assert.is_true(merge.settle())
        assert.are.same({}, require("differ.git").conflicted(root))
    end)

    it("stages and re-stages quietly, leaving progress to the winbar", function()
        local root = conflict_repo_two()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        _G.notifs = {}
        take_ours_and_settle(s)
        vim.api.nvim_buf_set_lines(s.result_buf, 0, 0, false, { "extra" })
        merge.settle()
        assert.are.same({}, _G.notifs)
        assert.matches("^extra\n", git_ok(root, "show", ":f.txt"))
        assert.are.same({ "g.txt" }, require("differ.git").conflicted(root))
    end)

    it("doesn't move on when the stage fails", function()
        local root = conflict_repo_two()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local git_mod = require("differ.git")
        local stage = git_mod.stage
        git_mod.stage = function()
            return false
        end
        local ok, err = pcall(function()
            take_ours_and_settle(s)
            -- ]f holds on a marker-free result the stage left unstaged
            fire(s.result_buf, "differ: next conflicted file")
        end)
        git_mod.stage = stage
        assert(ok, err)
        assert.are.equal(s, merge.current())
        assert.are.same({ "f.txt", "g.txt" }, require("differ.git").conflicted(root))
    end)

    it("stays open and quiet once the last conflict is settled", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        _G.notifs = {}
        take_ours_and_settle(s)
        assert.are.equal(s, merge.current())
        assert.are.same({}, _G.notifs)
        assert.are.same({}, require("differ.git").conflicted(root))
    end)

    it("opens a conflicted symlink asked for by path, not its target", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        git_ok(root, "merge", "--abort")
        git_ok(root, "checkout", "-q", "feature")
        vim.uv.fs_symlink("f.txt", root .. "/link.txt")
        git_ok(root, "add", "link.txt")
        git_ok(root, "commit", "-q", "-m", "link theirs")
        git_ok(root, "checkout", "-q", "main")
        vim.uv.fs_symlink("a.txt", root .. "/link.txt")
        git_ok(root, "add", "link.txt")
        git_ok(root, "commit", "-q", "-m", "link ours")
        git(root, "merge", "feature")
        assert.is_true(vim.tbl_contains(require("differ.git").conflicted(root), "link.txt"))
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ path = root .. "/link.txt" })
        local s = assert(merge.current())
        assert.are.equal("link.txt", s.path)
        assert.are.equal("symlink", s.whole)
    end)

    it("does not stage while conflicts remain on write", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write") -- markers still present
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
    end)

    it("refuses to stage when a format-on-save has indented the markers", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        -- stand in for a format_on_save that ignored disable_autoformat: reflow the region so
        -- every marker is indented, which the column-0 parser then can't see as a conflict
        vim.bo[s.result_buf].modifiable = true
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        for i, l in ipairs(lines) do
            lines[i] = "    " .. l
        end
        vim.api.nvim_buf_set_lines(s.result_buf, 0, -1, false, lines)
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        -- the parser reads zero regions, but the file is still conflicted: not staged
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
    end)

    it("says why ]f stays put once a reformatted save was warned about", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        for i, l in ipairs(lines) do
            lines[i] = "    " .. l
        end
        vim.api.nvim_buf_set_lines(s.result_buf, 0, -1, false, lines)
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal(1, #_G.notifs)
        assert.matches(
            "f.txt isn't staged: a formatter changed its conflict markers",
            _G.notifs[1].msg
        )
    end)

    it("keeps the session when the next file's conflicts can't be listed", function()
        local root = conflict_repo_two()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        -- the step's own listing reads, the one laying out the next file fails
        local git_src = require("differ.git")
        local conflicted, calls = git_src.conflicted, 0
        git_src.conflicted = function(...)
            calls = calls + 1
            if calls > 1 then
                return nil, "fatal: index file corrupt"
            end
            return conflicted(...)
        end
        _G.notifs = {}
        local ok, err = pcall(fire, s.result_buf, "differ: next conflicted file")
        git_src.conflicted = conflicted
        assert(ok, err)
        assert.are.equal(1, #_G.notifs)
        assert.matches("couldn't list conflicts: fatal: index file corrupt", _G.notifs[1].msg)
        assert.are.equal(vim.log.levels.ERROR, _G.notifs[1].level)
        assert.are.equal(s, merge.current())
        assert.are.equal("f.txt", s.path)
        assert.is_true(vim.api.nvim_win_is_valid(s.result_win))
    end)

    ---@param s table
    ---@param marker string  -- the line to delete
    local function drop_marker(s, marker)
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        for i, l in ipairs(lines) do
            if l == marker then
                vim.api.nvim_buf_set_lines(s.result_buf, i - 1, i, false, {})
                return
            end
        end
        error("no " .. marker .. " line")
    end

    it("refuses to settle with an unmatched marker left, then stages once it's gone", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_marker(s, "=======")
        vim.api.nvim_set_current_win(s.result_win)
        _G.notifs = {}
        merge.settle()
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
        assert.are.equal(1, #_G.notifs)
        assert.matches("incomplete conflict at line 2; not staged", _G.notifs[1].msg)
        assert.are.equal(vim.log.levels.WARN, _G.notifs[1].level)
        -- every refused settle says so
        merge.settle()
        assert.are.equal(2, #_G.notifs)
        drop_marker(s, "<<<<<<< HEAD")
        drop_marker(s, ">>>>>>> feature")
        merge.settle()
        assert.are.same({}, require("differ.git").conflicted(root))
    end)

    it("holds ]f on a file with an unmatched marker", function()
        local root = conflict_repo_two()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_marker(s, ">>>>>>> feature")
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal(s, merge.current())
        assert.are.equal("f.txt", s.path)
        assert.are.same({ "f.txt", "g.txt" }, require("differ.git").conflicted(root))
        assert.are.equal(1, #_G.notifs)
        assert.matches("incomplete conflict at line 2; not staged", _G.notifs[1].msg)
    end)

    it("reads the path's conflict-marker-size", function()
        local root = conflict_repo_size9()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        assert.are.equal(9, s.marker_size)
        assert.are.equal(1, #s.regions)
        assert.is_true(#vim.api.nvim_buf_get_extmarks(s.result_buf, merge_ns, 0, -1, {}) > 0)
        drop_marker(s, "=========")
        vim.api.nvim_set_current_win(s.result_win)
        _G.notifs = {}
        merge.settle()
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
        assert.matches("incomplete conflict at line 2; not staged", _G.notifs[1].msg)
    end)

    it("stages a markdown file whose setext ======= sits outside the conflict", function()
        local root = setext_repo()
        vim.cmd.edit(root .. "/notes.md")
        merge.open({})
        local s = merge.current()
        assert.are.equal("=======", vim.api.nvim_buf_get_lines(s.result_buf, 1, 2, false)[1])
        assert.are.equal(1, s.total)
        assert.are.same({}, s.orphans)
        assert.are.same({}, s.strays)
        take_ours_and_settle(s)
        assert.are.same({}, require("differ.git").conflicted(root))
        assert.are.same(
            { "Heading", "=======", "", "a", "b", "OURS" },
            vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        )
    end)

    it("asks before staging a bare ======= left inside a conflict", function()
        local root = setext_repo()
        vim.cmd.edit(root .. "/notes.md")
        merge.open({})
        local s = merge.current()
        drop_marker(s, "<<<<<<< HEAD")
        drop_marker(s, ">>>>>>> feature")
        vim.api.nvim_set_current_win(s.result_win)
        _G.notifs = {}
        local prompt = confirming(2, function()
            merge.settle()
        end)
        assert.are.equal("Line 7 looks like a conflict marker. Stage it as content?", prompt)
        assert.are.same({ "notes.md" }, require("differ.git").conflicted(root))
        assert.are.equal(1, #s.conflicts)
        assert.matches("incomplete conflict at line 7; not staged", _G.notifs[1].msg)
        confirming(1, function()
            merge.settle()
        end)
        assert.are.same({}, require("differ.git").conflicted(root))
        assert.are.same({}, s.conflicts)
        assert.are.same({}, s.orphans)
    end)

    it("asks before staging a bare ======= typed outside every conflict", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        fire(s.result_buf, "differ: take ours")
        vim.api.nvim_buf_set_lines(s.result_buf, 0, 0, false, { "Heading", "=======" })
        vim.api.nvim_set_current_win(s.result_win)
        local prompt = confirming(1, function()
            merge.settle()
        end)
        assert.are.equal("Line 2 looks like a conflict marker. Stage it as content?", prompt)
        assert.are.same({}, require("differ.git").conflicted(root))
        assert.are.same({}, s.strays)
    end)

    it("refuses without asking while a labelled marker is left", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_marker(s, "<<<<<<< HEAD")
        vim.api.nvim_set_current_win(s.result_win)
        local prompt = confirming(1, function()
            vim.cmd("silent write")
        end)
        assert.is_nil(prompt)
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
    end)

    it("paints an unmatched marker and counts its conflict in the winbar", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_marker(s, "=======")
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        -- a, <<<<<<< HEAD, OURS, THEIRS, >>>>>>> feature, c
        assert.are.same({ 2, 5 }, s.orphans)
        for _, row in ipairs({ 2, 5 }) do
            local marks = vim.api.nvim_buf_get_extmarks(
                s.result_buf,
                merge_ns,
                { row - 1, 0 },
                { row - 1, -1 },
                { details = true }
            )
            assert.are.equal(1, #marks)
            assert.are.equal("differMergeConflict", marks[1][4].hl_group)
        end
        vim.g.statusline_winid = s.result_win
        assert.are.equal("RESULT · file 1/1 · conflict 1/1", plain(merge.winbar()))

        -- ]x lands on the incomplete conflict without a message
        vim.api.nvim_win_set_cursor(s.result_win, { 1, 0 })
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflict")
        assert.are.equal(2, vim.api.nvim_win_get_cursor(s.result_win)[1])
        fire(s.result_buf, "differ: next conflict")
        assert.are.equal(2, vim.api.nvim_win_get_cursor(s.result_win)[1])

        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(5, vim.api.nvim_win_get_cursor(s.result_win)[1])
        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(2, vim.api.nvim_win_get_cursor(s.result_win)[1])
        assert.are.equal(0, #_G.notifs)
    end)

    it("steps ]x through complete and incomplete conflicts in order", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        local seps = {}
        for i, l in ipairs(lines) do
            if l == "=======" then
                seps[#seps + 1] = i
            end
        end
        vim.api.nvim_buf_set_lines(s.result_buf, seps[3] - 1, seps[3], false, {})
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        assert.are.equal(2, #s.regions)
        assert.are.equal(2, #s.orphans) -- the third region's <<<<<<< and >>>>>>>, one stop
        local first, second, broken =
            s.regions[1].result_start, s.regions[2].result_start, s.orphans[1]

        vim.api.nvim_win_set_cursor(s.result_win, { 1, 0 })
        _G.notifs = {}
        local visited = {}
        for _ = 1, 4 do
            fire(s.result_buf, "differ: next conflict")
            visited[#visited + 1] = vim.api.nvim_win_get_cursor(s.result_win)[1]
        end
        assert.are.same({ first, second, broken, first }, visited)
        assert.are.equal(0, #_G.notifs)

        fire(s.result_buf, "differ: previous conflict")
        assert.are.equal(broken, vim.api.nvim_win_get_cursor(s.result_win)[1])
    end)

    it("steps ]n through an orphan between complete regions", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        vim.api.nvim_buf_set_lines(s.result_buf, 0, 1, false, { ">>>>>>> stray" })
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        assert.are.equal(1, #s.regions)
        assert.are.same({ 1 }, s.orphans)
        vim.api.nvim_win_set_cursor(s.result_win, { 7, 0 })
        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(1, vim.api.nvim_win_get_cursor(s.result_win)[1])
        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(2, vim.api.nvim_win_get_cursor(s.result_win)[1])
    end)

    -- the rows each input pane tints, by side
    ---@param s table
    ---@return table<string, integer[]>
    local function pane_rows(s)
        local out = {}
        for _, inp in ipairs(s.inputs) do
            local rows = {}
            local buf = vim.api.nvim_win_get_buf(inp.win)
            local marks = vim.api.nvim_buf_get_extmarks(buf, merge_ns, 0, -1, { details = true })
            for _, m in ipairs(marks) do
                if m[4].hl_group then
                    rows[#rows + 1] = m[2] + 1
                end
            end
            out[inp.side] = rows
        end
        return out
    end

    -- the rows each input pane draws a gutter sign on, by side
    ---@param s table
    ---@return table<string, integer[]>
    local function sign_rows(s)
        local out = {}
        for _, inp in ipairs(s.inputs) do
            local rows = {}
            local buf = vim.api.nvim_win_get_buf(inp.win)
            local marks = vim.api.nvim_buf_get_extmarks(buf, merge_ns, 0, -1, { details = true })
            for _, m in ipairs(marks) do
                if m[4].sign_text then
                    rows[#rows + 1] = m[2] + 1
                    -- a ranged mark draws its sign on its end row as well
                    if m[4].end_row then
                        rows[#rows + 1] = m[4].end_row + 1
                    end
                end
            end
            out[inp.side] = rows
        end
        return out
    end

    it("signs only a slab's own rows", function()
        for _, case in ipairs({
            { root = conflict_repo(), rows = { 2 } },
            { root = conflict_repo_tall(), rows = { 2, 3 } },
        }) do
            vim.cmd.edit(case.root .. "/f.txt")
            merge.open({})
            local s = merge.current()
            assert.are.same({ ours = case.rows, theirs = case.rows }, pane_rows(s))
            assert.are.same({ ours = case.rows, theirs = case.rows }, sign_rows(s))
            merge.close()
        end
    end)

    ---@param s table
    ---@param k integer
    ---@return integer  -- the line the k-th ======= sat on
    local function drop_sep(s, k)
        local seen = 0
        for i, l in ipairs(vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)) do
            if l == "=======" then
                seen = seen + 1
                if seen == k then
                    vim.api.nvim_buf_set_lines(s.result_buf, i - 1, i, false, {})
                    return i
                end
            end
        end
        error("no ======= #" .. k)
    end

    it("tints the panes for regions a hand edit restores after a reopen", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        -- the first region drops out until its ======= is back
        local sep = drop_sep(s, 1)
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        merge.close()

        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        s = merge.current()
        assert.are.equal(2, #s.regions)
        -- the broken conflict is rebuilt from the stages: tinted and counted
        assert.are.same({ ours = { 5, 15, 25 }, theirs = { 5, 15, 25 } }, pane_rows(s))
        assert.are.equal(3, s.total)
        vim.api.nvim_buf_set_lines(s.result_buf, sep - 1, sep - 1, false, { "=======" })
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        assert.are.equal(3, #s.regions)
        assert.are.same({ ours = { 5, 15, 25 }, theirs = { 5, 15, 25 } }, pane_rows(s))
        vim.api.nvim_win_set_cursor(s.result_win, { s.regions[1].result_start, 0 })
        vim.cmd("doautocmd CursorMoved")
        vim.g.statusline_winid = s.result_win
        assert.are.equal("RESULT · file 1/1 · conflict 1/3", plain(merge.winbar()))
    end)

    it("keeps a broken conflict's pane tint and count across a reopen", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local sep = drop_sep(s, 1)
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        merge.close()

        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        s = merge.current()
        assert.are.same({ ours = { 2 }, theirs = { 2 } }, pane_rows(s))
        assert.are.equal(1, s.total)
        -- restoring the ======= finds the conflict's own anchor, so nothing is counted twice
        vim.api.nvim_buf_set_lines(s.result_buf, sep - 1, sep - 1, false, { "=======" })
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        assert.are.same({ ours = { 2 }, theirs = { 2 } }, pane_rows(s))
        assert.are.equal(1, s.total)
    end)

    it("keeps the next conflict whole when a middle one loses its =======", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_sep(s, 2)
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        assert.are.equal(2, #s.regions)
        local first, third = s.regions[1], s.regions[2]
        local broken = s.orphans[1]
        assert.are.same({ "OURS25" }, third.ours)
        assert.are.same({ "THEIRS25" }, third.theirs)
        -- the broken conflict keeps the slabs it was opened with
        assert.are.same({ ours = { 5, 15, 25 }, theirs = { 5, 15, 25 } }, pane_rows(s))
        local marks = vim.api.nvim_buf_get_extmarks(
            s.result_buf,
            merge_ns,
            { third.mark_sep - 1, 0 },
            { third.mark_sep - 1, -1 },
            { details = true }
        )
        assert.matches("^differMergeTheirs", marks[1][4].hl_group)

        vim.api.nvim_win_set_cursor(s.result_win, { 1, 0 })
        local visited = {}
        for _ = 1, 3 do
            fire(s.result_buf, "differ: next conflict")
            visited[#visited + 1] = vim.api.nvim_win_get_cursor(s.result_win)[1]
        end
        assert.are.same({ first.result_start, broken, third.result_start }, visited)
    end)

    it("reopens a file saved with only an unmatched marker left", function()
        local root = conflict_repo_two()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_marker(s, "=======")
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        merge.close()

        merge.open({ path = "g.txt" })
        assert.are.equal("g.txt", merge.current().path)
        fire(merge.current().result_buf, "differ: next conflicted file")
        local f = merge.current()
        assert.are.equal("f.txt", f.path)
        assert.are.same({}, f.regions)
        assert.are.same({ 2, 5 }, f.orphans)
        assert.are.equal(2, vim.api.nvim_win_get_cursor(f.result_win)[1])
    end)

    ---@param s table
    local function changed(s)
        vim.api.nvim_exec_autocmds("TextChanged", { buffer = s.result_buf })
    end

    ---@param s table
    ---@return string[]
    local function result(s)
        return vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
    end

    it("keeps a conflict that loses its ======= counted, tinted and a ]x stop", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local stops = {}
        for _, r in ipairs(s.regions) do
            stops[#stops + 1] = r.result_start
        end
        drop_sep(s, 2)
        changed(s)
        assert.are.equal(3, s.total)
        assert.are.equal(3, #s.conflicts)
        assert.are.same({ ours = { 5, 15, 25 }, theirs = { 5, 15, 25 } }, pane_rows(s))
        local marks = vim.api.nvim_buf_get_extmarks(
            s.result_buf,
            merge_ns,
            { stops[2] - 1, 0 },
            { stops[2] - 1, -1 },
            { details = true }
        )
        assert.are.equal("differMergeConflict", marks[1][4].hl_group)

        vim.api.nvim_win_set_cursor(s.result_win, { 1, 0 })
        local visited = {}
        for _ = 1, 3 do
            fire(s.result_buf, "differ: next conflict")
            visited[#visited + 1] = vim.api.nvim_win_get_cursor(s.result_win)[1]
        end
        assert.are.same({ stops[1], stops[2], stops[3] - 1 }, visited)
        vim.api.nvim_win_set_cursor(s.result_win, { stops[2], 0 })
        vim.cmd("doautocmd CursorMoved")
        vim.g.statusline_winid = s.result_win
        assert.are.equal("RESULT · file 1/1 · conflict 2/3", plain(merge.winbar()))
    end)

    it("numbers the winbar over the unresolved conflicts only", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        vim.api.nvim_set_current_win(s.result_win)
        vim.api.nvim_win_set_cursor(s.result_win, { s.conflicts[2].stop, 0 })
        vim.cmd("doautocmd CursorMoved")
        fire(s.result_buf, "differ: take ours")
        assert.are.equal(2, #s.conflicts)

        vim.g.statusline_winid = s.result_win
        local function at(lnum)
            vim.api.nvim_win_set_cursor(s.result_win, { lnum, 0 })
            vim.cmd("doautocmd CursorMoved")
            return plain(merge.winbar())
        end
        assert.are.equal("RESULT · file 1/1 · conflict 1/2", at(s.conflicts[1].stop))
        assert.are.equal("RESULT · file 1/1 · conflict 2/2", at(s.conflicts[2].stop))
        assert.are.equal("RESULT · file 1/1 · 2 conflicts", at(s.conflicts[1].result_end + 1))
    end)

    it("takes a side of a conflict that lost its =======", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_marker(s, "=======")
        changed(s)
        vim.api.nvim_win_set_cursor(s.result_win, { 2, 0 })
        local prompt = confirming(2, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.is_nil(prompt)
        assert.are.same({ "a", "THEIRS", "c" }, result(s))
        assert.are.equal(0, #s.conflicts)
        merge.settle()
        assert.are.same({}, require("differ.git").conflicted(root))
    end)

    it("confirms before a take replaces hand edits in a broken conflict", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_marker(s, "=======")
        -- a, <<<<<<< HEAD, OURS, THEIRS, >>>>>>> feature, c
        vim.api.nvim_buf_set_lines(s.result_buf, 3, 3, false, { "mine" })
        changed(s)
        vim.api.nvim_win_set_cursor(s.result_win, { 2, 0 })
        local before = result(s)
        local prompt = confirming(2, function()
            fire(s.result_buf, "differ: take ours")
        end)
        assert.matches("^Replace your edits in the conflict at line 2 with ours", prompt)
        assert.are.same(before, result(s))
        assert.are.equal(1, #s.conflicts)
        confirming(1, function()
            fire(s.result_buf, "differ: take ours")
        end)
        assert.are.same({ "a", "OURS", "c" }, result(s))
    end)

    -- each edit leaves the broken conflict holding only lines from its sides
    for name, edit in pairs({
        ["reordered sides"] = function(buf)
            vim.api.nvim_buf_set_lines(buf, 2, 4, false, { "THEIRS", "OURS" })
        end,
        ["a side dropped"] = function(buf)
            vim.api.nvim_buf_set_lines(buf, 3, 4, false, {})
        end,
        ["a side line repeated"] = function(buf)
            vim.api.nvim_buf_set_lines(buf, 3, 3, false, { "OURS" })
        end,
        ["a base line"] = function(buf)
            vim.api.nvim_buf_set_lines(buf, 3, 4, false, { "b" })
        end,
    }) do
        it("takes a side of a broken conflict holding " .. name .. " without asking", function()
            local root = conflict_repo()
            vim.cmd.edit(root .. "/f.txt")
            merge.open({})
            local s = merge.current()
            drop_marker(s, "=======")
            -- a, <<<<<<< HEAD, OURS, THEIRS, >>>>>>> feature, c
            edit(s.result_buf)
            changed(s)
            vim.api.nvim_win_set_cursor(s.result_win, { 2, 0 })
            local prompt = confirming(2, function()
                fire(s.result_buf, "differ: take theirs")
            end)
            assert.is_nil(prompt)
            assert.are.same({ "a", "THEIRS", "c" }, result(s))
        end)
    end

    it("resolves a conflict whose whole region is deleted, and undo restores it", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local first = s.regions[1]
        vim.api.nvim_set_current_win(s.result_win)
        vim.api.nvim_win_set_cursor(s.result_win, { first.result_start, 0 })
        vim.cmd(("silent %d,%ddelete"):format(first.result_start, first.result_end))
        changed(s)
        assert.are.equal(2, #s.conflicts)
        assert.are.equal(3, s.total)
        vim.cmd("silent undo")
        changed(s)
        assert.are.equal(3, #s.conflicts)
        assert.are.equal(3, s.total)
        assert.are.equal(first.result_start, s.conflicts[1].stop)
    end)

    it("tracks a conflict again when a deleted marker comes back", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        drop_marker(s, "<<<<<<< HEAD")
        changed(s)
        assert.are.equal(1, #s.conflicts)
        vim.api.nvim_buf_set_lines(s.result_buf, 1, 1, false, { "<<<<<<< HEAD" })
        changed(s)
        assert.are.equal(1, s.total)
        assert.are.equal(1, #s.conflicts)
        assert.is_not_nil(s.conflicts[1].region)

        -- every marker gone resolves it; one back reopens the same conflict
        drop_marker(s, "<<<<<<< HEAD")
        drop_marker(s, "=======")
        drop_marker(s, ">>>>>>> feature")
        changed(s)
        assert.are.equal(0, #s.conflicts)
        vim.api.nvim_buf_set_lines(s.result_buf, 2, 2, false, { "=======" })
        changed(s)
        assert.are.equal(1, s.total)
        assert.are.equal(1, #s.conflicts)
        assert.are.equal(1, s.conflicts[1].index)
    end)
end)

-- the located input slab line for a side (the row sync_inputs centres on)
---@param s table
---@param side string
local function input(s, side)
    for _, inp in ipairs(s.inputs) do
        if inp.side == side then
            return inp
        end
    end
end

describe(":Differ mergetool in-progress operation", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    local cases = {
        { "merge", "merge" },
        { "rebase", "rebase" },
        { "rebase-apply", "rebase" },
        { "am", "am" },
        { "cherry-pick", "cherry-pick" },
        { "revert", "revert" },
    }
    for _, case in ipairs(cases) do
        it(("reads %s as %s"):format(case[1], case[2]), function()
            local root = operation_repo(case[1])
            local git_mod = require("differ.git")
            assert.are.same({ "f.txt" }, git_mod.conflicted(root))
            assert.are.equal(case[2], git_mod.operation(root))
        end)
    end

    it("reads no operation for conflicts a stash pop left", function()
        local root = operation_repo("stash")
        local git_mod = require("differ.git")
        assert.are.same({ "f.txt" }, git_mod.conflicted(root))
        assert.is_nil(git_mod.operation(root))
    end)

    for _, op in ipairs({ "rebase", "stash" }) do
        it("says nothing once the last file of a " .. op .. " is written", function()
            local root = operation_repo(op)
            vim.cmd.edit(root .. "/f.txt")
            merge.open({})
            local s = merge.current()
            _G.notifs = {}
            take_ours_and_settle(s)
            assert.are.equal(s, merge.current())
            assert.are.same({}, _G.notifs)
        end)
    end

    describe("gC with no operation", function()
        local continue_desc = "differ: continue, skip or abort the operation"
        local select, picked

        before_each(function()
            select, picked = vim.ui.select, false
            vim.ui.select = function()
                picked = true
            end
        end)

        after_each(function()
            vim.ui.select = select
        end)

        ---@param root string
        local function unmerged(root)
            return vim.trim(git_ok(root, "ls-files", "-u"))
        end

        it("resolves the file, closes the merge tool and opens the panel", function()
            local root = operation_repo("stash")
            vim.cmd.edit(root .. "/f.txt")
            merge.open({})
            local s = assert(merge.current())
            fire(s.result_buf, "differ: take theirs")
            _G.notifs = {}
            fire(s.result_buf, continue_desc)
            assert.are.equal("", unmerged(root))
            assert.are.equal("differ: conflicts resolved", _G.notifs[1].msg)
            assert.is_nil(merge.current())
            local p = assert(require("differ.panel").current())
            assert.are.equal(vim.fn.resolve(root), vim.fn.resolve(p.root))
            assert.is_false(picked)
        end)

        it("warns the count and keeps the session with a region left", function()
            local root = operation_repo("stash")
            vim.cmd.edit(root .. "/f.txt")
            merge.open({})
            local s = assert(merge.current())
            _G.notifs = {}
            fire(s.result_buf, continue_desc)
            assert.are.equal("differ: 1 conflicted file left", _G.notifs[1].msg)
            assert.are.equal(vim.log.levels.WARN, _G.notifs[1].level)
            assert.are_not.equal("", unmerged(root))
            assert.are.equal(s, merge.current())
            assert.is_false(picked)
        end)

        it("counts the conflicted files left once the open one is resolved", function()
            local root = stash_repo_two()
            vim.cmd.edit(root .. "/f.txt")
            merge.open({})
            local s = assert(merge.current())
            fire(s.result_buf, "differ: take ours")
            _G.notifs = {}
            fire(s.result_buf, continue_desc)
            assert.are.equal("differ: 1 conflicted file left", _G.notifs[1].msg)
            assert.are.same({ "g.txt" }, require("differ.git").conflicted(root))
            assert.are.equal(s, merge.current())
            assert.is_false(picked)
        end)

        it("resolves and reports the same from :Differ continue", function()
            local root = operation_repo("stash")
            vim.cmd.edit(root .. "/f.txt")
            merge.open({})
            local s = assert(merge.current())
            _G.notifs = {}
            require("differ.command").dispatch({ "continue" })
            assert.are.equal("differ: 1 conflicted file left", _G.notifs[1].msg)
            assert.are.equal(s, merge.current())
            fire(s.result_buf, "differ: take theirs")
            _G.notifs = {}
            require("differ.command").dispatch({ "continue" })
            assert.are.equal("", unmerged(root))
            assert.are.equal("differ: conflicts resolved", _G.notifs[1].msg)
            assert.is_nil(merge.current())
            assert.is_false(picked)
        end)
    end)
end)

describe(":Differ mergetool file stepping", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    ---@param root string
    ---@param relpath string
    local function open_at(root, relpath)
        vim.cmd.edit(root .. "/" .. relpath)
        merge.open({})
        return assert(merge.current())
    end

    it("steps to the next conflicted file with ]f, keeping the layout", function()
        local root = conflict_repo_two()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        fire(merge.current().result_buf, "differ: next conflicted file")
        assert.are.equal("g.txt", merge.current().path)
        assert.are.equal("diff4", merge.current().layout)
    end)

    it("wraps past either end, saying so", function()
        local root = conflict_repo_two()
        local s = open_at(root, "g.txt")
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("f.txt", merge.current().path)
        assert.are.equal("differ: wrapped to the first conflicted file", _G.notifs[1].msg)
        _G.notifs = {}
        fire(merge.current().result_buf, "differ: previous conflicted file")
        assert.are.equal("g.txt", merge.current().path)
        assert.are.equal("differ: wrapped to the last conflicted file", _G.notifs[1].msg)
    end)

    it("steps from an input pane too", function()
        local root = conflict_repo_two()
        local s = open_at(root, "f.txt")
        local ours = vim.api.nvim_win_get_buf(input(s, "ours").win)
        fire(ours, "differ: next conflicted file")
        assert.are.equal("g.txt", merge.current().path)
    end)

    it("saves and stages an unwritten resolved result on the way out", function()
        local root = conflict_repo_two()
        local s = open_at(root, "f.txt")
        fire(s.result_buf, "differ: take ours")
        assert.is_true(vim.bo[s.result_buf].modified)
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("g.txt", merge.current().path)
        assert.is_false(vim.bo[s.result_buf].modified)
        assert.are.same({ "g.txt" }, require("differ.git").conflicted(root))
    end)

    it("saves without staging a result that still has markers, and moves on", function()
        local root = conflict_repo_two()
        local s = open_at(root, "f.txt")
        vim.api.nvim_buf_set_lines(s.result_buf, 0, 0, false, { "extra" })
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("g.txt", merge.current().path)
        assert.are.equal("extra", vim.fn.readfile(root .. "/f.txt")[1])
        assert.are.same({ "f.txt", "g.txt" }, require("differ.git").conflicted(root))
    end)

    it("skips staged files, stepping onto a submodule", function()
        local root = conflict_repo_submodule({ "f.txt", "g.txt", "h.txt" })
        local s = open_at(root, "f.txt")
        assert.are.same({ "a-sub", "f.txt", "g.txt", "h.txt" }, s.files)
        fire(s.result_buf, "differ: next conflicted file") -- f -> g
        local g = merge.current()
        fire(g.result_buf, "differ: take ours")
        fire(g.result_buf, "differ: next conflicted file") -- g staged -> h
        assert.are.equal("h.txt", merge.current().path)
        -- forward from h wraps to the submodule, back from h skips g (staged)
        fire(merge.current().result_buf, "differ: next conflicted file")
        assert.are.equal("a-sub", merge.current().path)
        fire(merge.current().result_buf, "differ: previous conflicted file")
        assert.are.equal("h.txt", merge.current().path)
        fire(merge.current().result_buf, "differ: previous conflicted file")
        assert.are.equal("f.txt", merge.current().path)
    end)

    it("says so when no conflicted file is left", function()
        local root = conflict_repo()
        local s = open_at(root, "f.txt")
        fire(s.result_buf, "differ: take ours")
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal(s, merge.current())
        assert.are.equal(
            "differ: no conflicted files left: gC to continue",
            _G.notifs[#_G.notifs].msg
        )
    end)

    it("shows file progress in the result winbar", function()
        local root = conflict_repo_two()
        local s = open_at(root, "f.txt")
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · conflict 1/1 · 2 files left",
            plain(merge.winbar())
        )
        fire(s.result_buf, "differ: take ours")
        assert.are.equal(
            "RESULT · file 1/2 · all resolved · ]f to stage · 2 files left",
            plain(merge.winbar())
        )
        merge.settle()
        assert.are.equal("RESULT · file 1/2 · staged · 1 file left", plain(merge.winbar()))
        fire(s.result_buf, "differ: next conflicted file")
        local g = merge.current()
        vim.g.statusline_winid = g.result_win
        assert.is_truthy(merge.winbar():find("RESULT · file 2/2", 1, true))
        take_ours_and_settle(g)
        assert.are.equal(
            "RESULT · file 2/2 · staged · all conflicts resolved · gC to continue",
            plain(merge.winbar())
        )
    end)

    it("colours the result's index state in the winbar", function()
        local root = conflict_repo_two()
        local s = open_at(root, "f.txt")
        vim.g.statusline_winid = s.result_win
        fire(s.result_buf, "differ: take ours")
        assert.is_truthy(merge.winbar():find("%#differMergeUnstaged#]f to stage%*", 1, true))
        merge.settle()
        assert.is_truthy(merge.winbar():find("%#differMergeStaged#staged%*", 1, true))
    end)
end)

describe(":Differ mergetool changes outside the session", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    ---@param root string
    local function open_two(root)
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = assert(merge.current())
        watching(s)
        return s
    end

    ---@param msg string
    local function wait_closed_with(msg)
        vim.wait(3000, function()
            return merge.current() == nil
        end)
        assert.is_nil(merge.current())
        local found = false
        for _, n in ipairs(_G.notifs) do
            found = found or n.msg == msg
        end
        assert.is_true(found, msg)
    end

    it("closes once the file is resolved and staged outside it", function()
        local root = conflict_repo_two()
        open_two(root)
        _G.notifs = {}
        write(root .. "/f.txt", "a\nOURS\nc\n")
        git_ok(root, "add", "f.txt")
        wait_closed_with("differ: f.txt was resolved outside the merge tool")
    end)

    it("warns when an outside add stages the conflict markers", function()
        local root = conflict_repo_two()
        open_two(root)
        _G.notifs = {}
        git_ok(root, "add", ".")
        wait_closed_with("differ: f.txt was staged with conflict markers outside the merge tool")
    end)

    it("warns when an outside add stages an unmatched marker", function()
        local root = conflict_repo_two()
        open_two(root)
        _G.notifs = {}
        write(root .. "/f.txt", "a\n<<<<<<< HEAD\nOURS\nc\n")
        git_ok(root, "add", "f.txt")
        wait_closed_with("differ: f.txt was staged with conflict markers outside the merge tool")
    end)

    it("reads a setext ======= staged outside it as resolved, not a marker", function()
        local root = setext_repo()
        vim.cmd.edit(root .. "/notes.md")
        merge.open({})
        watching(assert(merge.current()))
        _G.notifs = {}
        write(root .. "/notes.md", "Heading\n=======\n\na\nb\nOURS\n")
        git_ok(root, "add", "notes.md")
        wait_closed_with("differ: notes.md was resolved outside the merge tool")
    end)

    it("refreshes the files left when another file is staged outside it", function()
        local root = conflict_repo_two()
        local s = open_two(root)
        assert.are.equal(2, s.left)
        after_git_change(s, function()
            git_ok(root, "add", "g.txt")
        end)
        assert.are.equal(1, s.left)
        assert.are.equal(s, merge.current())
    end)

    it("closes once the operation moves on outside it", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        watching(s)
        take_ours_and_settle(s)
        _G.notifs = {}
        git_ok(root, "commit", "-q", "--no-edit")
        wait_closed_with("differ: git moved on outside the merge tool")
    end)

    it("stays open through its own stage", function()
        local root = conflict_repo_two()
        local s = open_two(root)
        after_git_change(s, function()
            take_ours_and_settle(s)
        end)
        assert.are.equal(s, merge.current())
        assert.are.equal(1, s.left)
        assert.are.same({ "g.txt" }, require("differ.git").conflicted(root))
    end)
end)

describe(":Differ mergetool navigation", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    it("steps marker to marker with ]n and wraps, leaving ]x alone", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local function cur()
            return vim.api.nvim_win_get_cursor(s.result_win)[1]
        end
        -- default conflictStyle: no ||||||| line, so three markers per conflict
        local first = s.regions[1]
        assert.is_nil(first.mark_base)
        assert.are.equal(first.result_start, cur())
        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(first.mark_sep, cur())
        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(first.result_end, cur())
        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(s.regions[2].result_start, cur()) -- straight into the next block

        fire(s.result_buf, "differ: previous conflict marker")
        assert.are.equal(first.result_end, cur())

        vim.api.nvim_win_set_cursor(s.result_win, { s.regions[3].result_end, 0 })
        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(first.result_start, cur()) -- wrapped to the first marker
    end)

    it("includes the base marker under diff3", function()
        local root = conflict_repo("diff3")
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local r = s.regions[1]
        assert.is_not_nil(r.mark_base) -- diff3 adds the ||||||| line
        fire(s.result_buf, "differ: next conflict marker")
        assert.are.equal(r.mark_base, vim.api.nvim_win_get_cursor(s.result_win)[1])
    end)

    it("walks every conflict with ]x and wraps at the end", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        assert.are.equal(3, #s.regions)
        local starts = {}
        for _, r in ipairs(s.regions) do
            starts[#starts + 1] = r.result_start
        end
        local function cur()
            return vim.api.nvim_win_get_cursor(s.result_win)[1]
        end
        assert.are.equal(starts[1], cur()) -- landed on the first
        fire(s.result_buf, "differ: next conflict")
        assert.are.equal(starts[2], cur())
        fire(s.result_buf, "differ: next conflict")
        assert.are.equal(starts[3], cur()) -- the one that used to stick the cursor
        fire(s.result_buf, "differ: next conflict")
        assert.are.equal(starts[1], cur()) -- wrapped back to the first
    end)

    it("notifies rather than silently no-opping ]x once every conflict is resolved", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        fire(s.result_buf, "differ: take ours") -- the file's only conflict, now resolved
        assert.are.equal(0, #s.regions)
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflict")
        assert.are.equal("differ: no conflicts remain", _G.notifs[1].msg)
    end)

    it("scroll-binds the merge windows for tandem scrolling", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            assert.is_true(vim.wo[win].scrollbind)
            assert.is_false(vim.wo[win].cursorbind) -- the panes aren't row-aligned
        end
    end)

    it("restores scrollbind after centring the inputs (an input zz never drags result)", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        -- ]x to the last conflict (the one that used to stick) and back, then confirm the
        -- bind is intact and the result cursor landed where nav put it
        fire(s.result_buf, "differ: next conflict")
        fire(s.result_buf, "differ: next conflict")
        assert.are.equal(s.regions[3].result_start, vim.api.nvim_win_get_cursor(s.result_win)[1])
        assert.is_true(vim.wo[s.result_win].scrollbind)
        for _, inp in ipairs(s.inputs) do
            assert.is_true(vim.wo[inp.win].scrollbind)
        end
    end)

    it("re-parses and survives a hand-edit that shifts the markers", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local before = #s.regions
        -- hand-delete the last conflict and everything after it, leaving the cached regions
        -- pointing past the new EOF
        vim.bo[s.result_buf].modifiable = true
        local last = s.regions[before]
        vim.api.nvim_buf_set_lines(s.result_buf, last.result_start - 1, -1, false, {})
        -- a cursor move before the re-parse must not crash on the now out-of-range ranges
        local ok = pcall(function()
            vim.api.nvim_win_set_cursor(s.result_win, { 1, 0 })
            vim.api.nvim_exec_autocmds("CursorMoved", { buffer = s.result_buf })
        end)
        assert.is_true(ok)
        -- the edit re-parses: one fewer conflict, every region within the buffer
        vim.api.nvim_exec_autocmds("TextChanged", { buffer = s.result_buf })
        assert.are.equal(before - 1, #s.regions)
        local count = vim.api.nvim_buf_line_count(s.result_buf)
        for _, r in ipairs(s.regions) do
            assert.is_true(r.result_end <= count)
        end
    end)

    it("recentres the input panes as the result cursor moves between conflicts", function()
        local root = conflict_repo_multi()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        local ours = input(s, "ours").win
        -- the ours slab lines sit at the conflicting rows 5/15/25 of the stage file
        vim.api.nvim_win_set_cursor(s.result_win, { s.regions[1].result_start + 1, 0 })
        vim.api.nvim_win_call(s.result_win, function()
            vim.api.nvim_exec_autocmds("CursorMoved", { buffer = s.result_buf })
        end)
        assert.are.equal(5, vim.api.nvim_win_get_cursor(ours)[1])
        vim.api.nvim_win_set_cursor(s.result_win, { s.regions[3].result_start + 1, 0 })
        vim.api.nvim_win_call(s.result_win, function()
            vim.api.nvim_exec_autocmds("CursorMoved", { buffer = s.result_buf })
        end)
        assert.are.equal(25, vim.api.nvim_win_get_cursor(ours)[1])
    end)
end)

describe(":Differ mergetool UX", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    it("keeps the raw markers visible and tints the whole region per side", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()

        -- nothing is hidden or overlaid: the result is the file the user edits
        local marks =
            vim.api.nvim_buf_get_extmarks(s.result_buf, merge_ns, 0, -1, { details = true })
        for _, m in ipairs(marks) do
            local d = m[4]
            assert.is_nil(d.conceal)
            assert.is_nil(d.conceal_lines)
            assert.is_nil(d.virt_text)
        end

        -- the marker lines are still real text and carry their section's colour: <<<<<<< (2)
        -- reads as ours, ======= (4) and the closing >>>>>>> (6) as theirs
        local function hl_at(row)
            local m = vim.api.nvim_buf_get_extmarks(
                s.result_buf,
                merge_ns,
                { row - 1, 0 },
                { row - 1, -1 },
                { details = true }
            )
            for _, e in ipairs(m) do
                if e[4].hl_group then
                    return e[4].hl_group
                end
            end
        end
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        assert.are.equal("<<<<<<< HEAD", lines[2])
        assert.are.equal("differMergeOursActive", hl_at(2))
        assert.are.equal("differMergeTheirsActive", hl_at(4))
        assert.are.equal("differMergeTheirsActive", hl_at(6))
    end)

    it("colours the section bodies with the per-side groups", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        -- ours body is line 3 (OURS), theirs body line 5 (THEIRS)
        local function hl_at(row)
            local m = vim.api.nvim_buf_get_extmarks(
                s.result_buf,
                merge_ns,
                { row - 1, 0 },
                { row - 1, -1 },
                { details = true }
            )
            for _, e in ipairs(m) do
                if e[4].hl_group then
                    return e[4].hl_group
                end
            end
        end
        -- the active conflict (under the cursor on land) paints at full strength
        assert.are.equal("differMergeOursActive", hl_at(3))
        assert.are.equal("differMergeTheirsActive", hl_at(5))
    end)

    it("sets a winbar on the merge windows", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        assert.is_true(vim.wo[s.result_win].winbar ~= "")
    end)

    it("winbar shows the result counter and the input side labels", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()

        vim.g.statusline_winid = s.result_win
        assert.is_truthy(merge.winbar():match("conflict 1/1"))

        vim.g.statusline_winid = input(s, "ours").win
        assert.are.equal("OURS (HEAD)", merge.winbar())
        vim.g.statusline_winid = input(s, "theirs").win
        assert.are.equal("THEIRS (feature)", merge.winbar())
    end)

    it("syncs the input windows to the active conflict's slab on land", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        -- the ours stage file is a/OURS/c: the slab sits on line 2
        assert.are.equal(2, vim.api.nvim_win_get_cursor(input(s, "ours").win)[1])
        assert.are.equal(2, vim.api.nvim_win_get_cursor(input(s, "theirs").win)[1])
    end)

    it("tracks the active conflict index and emphasises it", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        assert.are.equal(1, s.active_index) -- landed on the only conflict
    end)

    it("lays down latent folds in the result, open by default", function()
        local root = conflict_repo_big()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        vim.api.nvim_win_call(s.result_win, function()
            assert.are.equal(-1, vim.fn.foldclosed(1)) -- open out of the box
            vim.cmd("normal! zM")
            assert.is_true(vim.fn.foldclosed(1) > 0) -- zM collapses the unchanged span
            vim.cmd("normal! zR")
            assert.are.equal(-1, vim.fn.foldclosed(1))
        end)
    end)

    it("flashes the produced lines on a take-this, then clears", function()
        local root = conflict_repo_big()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = merge.current()
        assert.is_true(fire(s.result_buf, "differ: take ours"))
        local during = vim.api.nvim_buf_get_extmarks(s.result_buf, flash_ns, 0, -1, {})
        assert.is_true(#during > 0)
        vim.wait(400, function()
            return false
        end)
        local after = vim.api.nvim_buf_get_extmarks(s.result_buf, flash_ns, 0, -1, {})
        assert.are.equal(0, #after)
    end)
end)

describe(":Differ mergetool layout config", function()
    local differ = require("differ")
    local saved

    before_each(function()
        saved = differ.config
        differ.config = require("differ.config").resolve({ merge = { layout = "diff4" } })
    end)

    after_each(function()
        differ.config = saved
        if merge.current() then
            merge.close()
        end
    end)

    it("opens the configured layout when no argument names one", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        assert.are.equal(4, #vim.api.nvim_tabpage_list_wins(0))
    end)

    it("lets an explicit layout beat the configured one", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "default" })
        assert.are.equal(3, #vim.api.nvim_tabpage_list_wins(0))
    end)
end)

describe(":Differ mergetool diff4 base pane", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    it("locates and paints the base pane under the default conflict style", function()
        local root = conflict_repo() -- default merge style: the markers carry no base slab
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        local s = merge.current()
        local base = input(s, "base")
        assert.is_not_nil(base)
        assert.is_true(#base.regions > 0) -- recovered, so the slab is located
        local marks =
            vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(base.win), merge_ns, 0, -1, {})
        assert.is_true(#marks > 0) -- painted, unlike the pre-recovery inert pane
    end)

    it("takes base for the conflict, resolving to the common ancestor", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        local s = merge.current()
        assert.is_true(fire(s.result_buf, "differ: take base"))
        assert.is_false(has_marker(s.result_buf))
        assert.are.same({ "a", "b", "c" }, vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false))
    end)

    it("recovers base across a block ort coalesced but merge-file kept apart", function()
        local root = conflict_repo_coalesced()
        vim.cmd.edit(root .. "/f.txt")
        -- precondition: if a future git stops coalescing here, the mapping this exercises
        -- isn't being exercised at all, so fail loudly rather than passing on the easy path
        local conflict = require("differ.git.conflict")
        local to_lines = require("differ.util.text").to_lines
        local wt = conflict.parse(
            to_lines(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n") .. "\n")
        )
        assert.are.equal(1, #wt, "fixture no longer coalesces under ort")
        merge.open({ layout = "diff4" })
        local s = merge.current()
        local base = input(s, "base")
        assert.is_not_nil(base)
        assert.is_true(#base.regions > 0) -- located, so the run mapped across the grouping
    end)

    it("takes base across a coalesced block, interstitials and all", function()
        local root = conflict_repo_coalesced()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        local s = merge.current()
        assert.is_true(fire(s.result_buf, "differ: take base"))
        assert.is_false(has_marker(s.result_buf))
        -- the span, not the two changed lines: the unchanged pads between them come back too
        assert.are.same(
            { "A", "pad1", "pad2", "B" },
            vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        )
    end)

    it("says the base pane has no common ancestor on an add/add conflict", function()
        local root = conflict_repo_add_add()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        local s = merge.current()
        vim.g.statusline_winid = input(s, "base").win
        assert.are.equal("BASE · no common ancestor", merge.winbar())
    end)

    it("refuses take base on an add/add conflict rather than dropping the block", function()
        local root = conflict_repo_add_add()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        local s = merge.current()
        _G.notifs = {}
        assert.is_true(fire(s.result_buf, "differ: take base"))
        assert.is_true(has_marker(s.result_buf)) -- the block survives, nothing spliced
        assert.are.equal("differ: no base version in this conflict", _G.notifs[1].msg)
    end)

    it("says so in the base winbar when a conflict has no recovered slab", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        local s = merge.current()
        vim.g.statusline_winid = input(s, "base").win
        assert.are.equal("BASE", merge.winbar())
        s.base_slabs = {} -- as if the mapping had been too ambiguous to trust here
        assert.are.equal("BASE · none for this conflict", merge.winbar())
    end)

    it("takes the right base on a later conflict after the order map shifts", function()
        local root = conflict_repo_multi() -- three conflicts, base slabs base5/base15/base25
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        local s = merge.current()
        -- resolve the first (the cursor moves onto the second), then take base there: the live
        -- index -> original mapping has shifted, so this proves the lookup follows `order`
        fire(s.result_buf, "differ: take base")
        fire(s.result_buf, "differ: take base")
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        assert.is_true(vim.tbl_contains(lines, "base5")) -- first conflict -> its own base
        assert.is_true(vim.tbl_contains(lines, "base15")) -- second -> its base, not base5/base25
        assert.is_true(has_marker(s.result_buf)) -- the third conflict is still open
    end)
end)

-- take-base recovers the ancestor from a slab table keyed by the conflict's *original*
-- index, so the live->original map has to survive anything that changes the region count.
-- when it doesn't, take-base splices a different conflict's ancestor into the file, and
-- :w stages it: wrong bytes in a tracked file with no warning
describe(":Differ mergetool take-base anchoring", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    -- three conflicts in one file, ancestors base5 / base15 / base25, far enough apart that
    -- a mis-mapped slab is unmistakable. default conflictStyle: the markers carry no base,
    -- so take-base goes through the recovered slabs
    local three_conflict_repo = fixture.cached(function()
        local function body(a, b, c)
            local out = {}
            for i = 1, 4 do
                out[#out + 1] = "line" .. i
            end
            out[#out + 1] = a
            for i = 6, 14 do
                out[#out + 1] = "line" .. i
            end
            out[#out + 1] = b
            for i = 16, 24 do
                out[#out + 1] = "line" .. i
            end
            out[#out + 1] = c
            out[#out + 1] = "tail"
            return table.concat(out, "\n") .. "\n"
        end
        local root = vim.fn.tempname()
        vim.fn.mkdir(root, "p")
        git_ok(root, "init", "-q")
        write(root .. "/f.txt", body("base5", "base15", "base25"))
        git_ok(root, "add", "f.txt")
        git_ok(root, "commit", "-q", "-m", "base")
        git_ok(root, "checkout", "-q", "-b", "feature")
        write(root .. "/f.txt", body("THEIRS5", "THEIRS15", "THEIRS25"))
        git_ok(root, "commit", "-q", "-am", "theirs")
        git_ok(root, "checkout", "-q", "main")
        write(root .. "/f.txt", body("OURS5", "OURS15", "OURS25"))
        git_ok(root, "commit", "-q", "-am", "ours")
        git(root, "merge", "feature")
        return root
    end)

    -- the line the cursor must sit on for `region_at` to pick conflict `n` (1-based)
    local function nth_marker_row(buf, n)
        local seen = 0
        for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
            if l:sub(1, 7) == "<<<<<<<" then
                seen = seen + 1
                if seen == n then
                    return i
                end
            end
        end
    end

    local function body_of(buf)
        return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    end

    -- hand-resolving an *earlier* conflict changes the region count, which is what
    -- collapses the map; take-base on what is now the first region must still recover
    -- that region's own ancestor
    it("recovers the right ancestor after an earlier conflict is hand-resolved", function()
        local root = three_conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = assert(merge.current())

        -- hand-resolve conflict 1: replace its whole block with OURS5
        local first = nth_marker_row(s.result_buf, 1)
        local last = first
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        while lines[last]:sub(1, 7) ~= ">>>>>>>" do
            last = last + 1
        end
        vim.bo[s.result_buf].modifiable = true
        vim.api.nvim_buf_set_lines(s.result_buf, first - 1, last, false, { "OURS5" })

        vim.api.nvim_win_set_cursor(s.result_win, { nth_marker_row(s.result_buf, 1), 0 })
        assert.is_true(fire(s.result_buf, "differ: take base"))

        local out = body_of(s.result_buf)
        assert.is_truthy(out:find("base15", 1, true)) -- its own ancestor
        assert.is_nil(out:find("base5\n", 1, true)) -- not conflict 1's

        -- and through to the index: a settle stages once no markers remain, so the wrong
        -- bytes were committable without another gesture
        vim.api.nvim_win_set_cursor(s.result_win, { nth_marker_row(s.result_buf, 1), 0 })
        take_ours_and_settle(s)
        local staged = git_ok(root, "show", ":f.txt")
        assert.is_truthy(staged:find("base15", 1, true))
        assert.is_nil(staged:find("base5\n", 1, true))
    end)

    -- no hand-editing at all: two keymap resolves then one undo restores a region, so the
    -- count no longer matches what the splices left behind
    it("recovers the right ancestor after a resolve is undone", function()
        local root = three_conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = assert(merge.current())

        vim.api.nvim_set_current_win(s.result_win)
        vim.api.nvim_win_set_cursor(s.result_win, { nth_marker_row(s.result_buf, 1), 0 })
        fire(s.result_buf, "differ: take ours")
        -- force a new undo block, the way returning to the keyboard between two real
        -- keystrokes does; without it both splices coalesce and one undo reverts both
        vim.api.nvim_buf_call(s.result_buf, function()
            vim.cmd("let &l:undolevels = &l:undolevels")
        end)
        vim.api.nvim_win_set_cursor(s.result_win, { nth_marker_row(s.result_buf, 1), 0 })
        fire(s.result_buf, "differ: take ours")
        vim.cmd("silent undo")

        vim.api.nvim_win_set_cursor(s.result_win, { nth_marker_row(s.result_buf, 1), 0 })
        assert.is_true(fire(s.result_buf, "differ: take base"))

        -- the restored conflict is the middle one, so its ancestor is base15; any other
        -- conflict's ancestor appearing means the map handed back the wrong slab
        local out = body_of(s.result_buf)
        assert.is_truthy(out:find("base15", 1, true))
        assert.is_nil(out:find("base25", 1, true))
        assert.is_nil(out:find("base5\n", 1, true))
    end)
end)

-- the stages are raw blob bytes, so on a CRLF repo each line ends `\r`. nvim strips that
-- into fileformat=dos when it loads the worktree file, so a base slab carrying its own CR
-- makes :w write two — wrong bytes in a tracked file, silently staged
describe(":Differ mergetool take-base on CRLF", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    local crlf_conflict_repo = fixture.cached(function()
        local function body(mid)
            local out = {}
            for i = 1, 5 do
                out[#out + 1] = "line" .. i
            end
            out[#out + 1] = mid
            out[#out + 1] = "line7"
            return table.concat(out, "\r\n") .. "\r\n"
        end
        local root = vim.fn.tempname()
        vim.fn.mkdir(root, "p")
        git_ok(root, "init", "-q")
        write(root .. "/f.txt", body("base6"))
        git_ok(root, "add", "f.txt")
        git_ok(root, "commit", "-q", "-m", "base")
        git_ok(root, "checkout", "-q", "-b", "feature")
        write(root .. "/f.txt", body("THEIRS6"))
        git_ok(root, "commit", "-q", "-am", "theirs")
        git_ok(root, "checkout", "-q", "main")
        write(root .. "/f.txt", body("OURS6"))
        git_ok(root, "commit", "-q", "-am", "ours")
        git(root, "merge", "feature")
        return root
    end)

    local function bytes_of(path)
        local fd = assert(io.open(path, "rb"))
        local data = fd:read("*a")
        fd:close()
        return data
    end

    it("writes one CR per line, not two", function()
        local root = crlf_conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = assert(merge.current())
        assert.are.equal("dos", vim.bo[s.result_buf].fileformat)

        assert.is_true(fire(s.result_buf, "differ: take base"))
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")

        local data = bytes_of(root .. "/f.txt")
        assert.is_nil(data:find("\r\r", 1, true)) -- the doubled CR
        assert.is_truthy(data:find("base6\r\n", 1, true)) -- the ancestor, cleanly terminated
    end)

    it("renders the input panes without a trailing ^M", function()
        local root = crlf_conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ layout = "diff4" })
        local s = assert(merge.current())
        for _, inp in ipairs(s.inputs) do
            local buf = vim.api.nvim_win_get_buf(inp.win)
            for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
                assert.is_nil(line:find("\r", 1, true), inp.side .. " pane carries a CR")
            end
        end
    end)
end)

-- an open/close cycle has to leave nothing behind. the result column is the user's real
-- worktree file, so its extmarks, keymaps and hooks are differ's to take off by hand;
-- and the session has to end when its window does, rather than outliving it
describe(":Differ mergetool teardown", function()
    local NAMESPACES = { "differ.merge", "differ.merge.flash", "differ.merge.anchor" }
    local saved_timeoutlen

    -- nvim_get_autocmds errors on an unknown group and returns {} for an empty one,
    -- so a pcall is the existence check
    local function group_exists(name)
        return (pcall(vim.api.nvim_get_autocmds, { group = name }))
    end

    -- the scratch buffers differ owns, by their differ:// naming
    local function differ_bufs()
        local out = {}
        for _, b in ipairs(vim.api.nvim_list_bufs()) do
            local name = vim.api.nvim_buf_get_name(b)
            if vim.api.nvim_buf_is_valid(b) and name:find("differ://", 1, true) then
                out[#out + 1] = name:gsub(".*differ://", "differ://")
            end
        end
        table.sort(out)
        return out
    end

    -- differ.highlights is deliberately process-lifetime (one ColorScheme hook, registered
    -- on first use), so it isn't part of what a session has to give back
    local function differ_autocmds()
        local n = 0
        for _, ac in ipairs(vim.api.nvim_get_autocmds({})) do
            local g = ac.group_name
            if g and g:find("^differ%.") and g ~= "differ.highlights" then
                n = n + 1
            end
        end
        return n
    end

    local function extmark_count(buf)
        local n = 0
        for _, name in ipairs(NAMESPACES) do
            local ns = vim.api.nvim_create_namespace(name)
            n = n + #vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
        end
        return n
    end

    local function differ_maps(buf)
        local out = {}
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
            if (m.desc or ""):find("differ", 1, true) then
                out[#out + 1] = m.lhs
            end
        end
        return out
    end

    before_each(function()
        merge.close() -- a session an earlier case left open
        saved_timeoutlen = vim.o.timeoutlen
    end)

    after_each(function()
        merge.close()
        vim.o.timeoutlen = saved_timeoutlen
    end)

    it("hands the real file back with no extmarks, keymaps or hooks", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        local bufs, autocmds = differ_bufs(), differ_autocmds()

        merge.open({})
        local s = assert(merge.current())
        local buf = s.result_buf
        assert.is_true(#differ_bufs() > #bufs) -- the ours/theirs scratch panes
        assert.is_true(extmark_count(buf) > 0) -- the conflict paint
        assert.is_true(#differ_maps(buf) > 0) -- the conflict chords
        assert.is_true(group_exists("differ.merge." .. buf))

        merge.close()
        assert.are.same(bufs, differ_bufs())
        assert.are.equal(autocmds, differ_autocmds())
        assert.are.equal(0, extmark_count(buf))
        assert.are.same({}, differ_maps(buf))
        assert.is_false(group_exists("differ.merge." .. buf))
        assert.is_false(group_exists("differ.merge.diag." .. buf))
    end)

    it("gives the user's timeoutlen back, and never bumps it again", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        vim.o.timeoutlen = 200 -- a which-key-style short timeout
        merge.open({})
        local buf = assert(merge.current()).result_buf
        vim.api.nvim_exec_autocmds("BufEnter", { buffer = buf }) -- focus the result pane
        assert.are.equal(1000, vim.o.timeoutlen) -- widened for the multi-key chords

        merge.close()
        assert.are.equal(200, vim.o.timeoutlen)
        -- re-entering the file later is not a merge session
        vim.cmd.edit(root .. "/f.txt")
        vim.api.nvim_exec_autocmds("BufEnter", { buffer = vim.api.nvim_get_current_buf() })
        assert.are.equal(200, vim.o.timeoutlen)
    end)

    it("ends the session when its tab closes, rather than stranding it", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        local bufs, autocmds = differ_bufs(), differ_autocmds()
        merge.open({})
        local buf = assert(merge.current()).result_buf

        vim.cmd("tabclose")
        vim.wait(200, function()
            return merge.current() == nil
        end)
        assert.is_nil(merge.current()) -- not a live session aimed at a dead window
        assert.are.same(bufs, differ_bufs())
        assert.are.equal(autocmds, differ_autocmds())
        assert.are.same({}, differ_maps(buf))
    end)

    it("ends the session when the result window closes", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local tabs = #vim.api.nvim_list_tabpages()
        vim.api.nvim_set_current_win(assert(merge.current()).result_win)

        vim.cmd("close")
        vim.wait(200, function()
            return merge.current() == nil
        end)
        assert.is_nil(merge.current())
        assert.are.equal(tabs - 1, #vim.api.nvim_list_tabpages()) -- the session tab went too
    end)

    it("does not raise from a conflict verb once the window is gone", function()
        local root = conflict_repo()
        vim.cmd.edit(root .. "/f.txt")
        merge.open({})
        local s = assert(merge.current())
        local take_ours
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(s.result_buf, "n")) do
            if (m.desc or "") == "differ: take ours" then
                take_ours = m.callback
            end
        end
        assert.is_truthy(take_ours)
        -- close the window out from under the session without letting the hooks run
        vim.api.nvim_win_close(s.result_win, true)
        assert.is_true(pcall(take_ours)) -- used to raise E5108 on the dead window
        assert.is_nil(merge.current()) -- and takes the session down with it
    end)
end)

-- the merge result column and the `df` edit window load the same real file, so on a
-- conflicted path they share a bufnr and the second g? bind replaces the first
describe("g? over a buffer the merge tool shares", function()
    local git_src = require("differ.git")
    local Panel = require("differ.panel")

    ---@return table view, integer buf
    local function edit_window_over(root)
        vim.cmd.edit(root .. "/f.txt")
        git_src.panel({ rev = {}, open_first = true })
        local p = assert(Panel.current())
        local view = require("differ.view").for_buf(vim.api.nvim_win_get_buf(p.origin_win))
        view:edit_file() -- the df key: the real file in a transient split
        return view, vim.api.nvim_get_current_buf()
    end

    -- the desc of whatever holds g? on `buf`, so a failure names the owner
    ---@return string
    local function help_desc(buf)
        for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
            if m.lhs == "g?" then
                return m.desc or "<no desc>"
            end
        end
        return "<unmapped>"
    end

    after_each(function()
        if merge.current() then
            merge.close()
        end
        local p = Panel.current()
        if p then
            p:close()
        end
    end)

    it("restores the diff session's g? once the merge tool closes", function()
        local root = conflict_repo()
        local _, edit_buf = edit_window_over(root)
        assert.are.equal("differ: keymap help", help_desc(edit_buf))
        local edit_win = vim.api.nvim_get_current_win()

        merge.open({})
        assert.are.equal(edit_buf, assert(merge.current()).result_buf) -- the shared bufnr
        merge.close()

        vim.api.nvim_set_current_win(edit_win) -- focus fires the re-arm
        assert.are.equal("differ: keymap help", help_desc(edit_buf))
    end)

    it("leaves g? to the merge tool while its session is live", function()
        local root = conflict_repo()
        local _, edit_buf = edit_window_over(root)
        local edit_win = vim.api.nvim_get_current_win()

        merge.open({})
        local merge_desc = help_desc(edit_buf)
        vim.api.nvim_set_current_win(edit_win)

        assert.are.equal(merge_desc, help_desc(edit_buf)) -- not stolen back mid-merge
    end)

    -- the file's own g?, set before differ holds the buffer
    ---@return table view, integer buf
    local function edit_window_over_own_map(root)
        vim.cmd.edit(root .. "/f.txt")
        vim.keymap.set("n", "g?", function() end, { buffer = true, desc = "own help" })
        return edit_window_over(root)
    end

    it("gives the file its own g? back when the diff session closes first", function()
        local root = conflict_repo()
        local _, edit_buf = edit_window_over_own_map(root)

        merge.open({})
        assert.are.equal(edit_buf, assert(merge.current()).result_buf)
        assert(Panel.current()):close()
        merge.close()

        assert.are.equal("own help", help_desc(edit_buf))
    end)

    it("gives the file its own g? back when the merge tool closes first", function()
        local root = conflict_repo()
        local _, edit_buf = edit_window_over_own_map(root)

        merge.open({})
        merge.close()
        assert.are.equal("differ: keymap help", help_desc(edit_buf))
        assert(Panel.current()):close()

        assert.are.equal("own help", help_desc(edit_buf))
    end)
end)

local function open_at(root, relpath)
    merge.open({ path = root .. "/" .. relpath })
    return assert(merge.current())
end

-- the text of the dim virtual line on a notice pane, or nil
local function notice(buf)
    local ns = vim.api.nvim_get_namespaces()["differ.merge.notice"]
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    return marks[1] and marks[1][4].virt_text[1][1]
end

local function help_text(s)
    vim.api.nvim_set_current_win(s.result_win)
    fire(s.result_buf, "differ: keymap help")
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative ~= "" then
            local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false)
            vim.api.nvim_win_close(w, true)
            return table.concat(lines, "\n")
        end
    end
end

local function status(root, path)
    return vim.trim(git_ok(root, "status", "--porcelain", "--", path))
end

describe(":Differ mergetool modify/delete", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    it("opens a file theirs deleted, the theirs pane empty and labelled", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        assert.are.equal("theirs", s.deleted)
        assert.are.same({ "OURS" }, vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false))
        local theirs = input(s, "theirs")
        assert.are.equal("deleted in theirs", notice(vim.api.nvim_win_get_buf(theirs.win)))
        assert.is_false(vim.wo[theirs.win].number)
        assert.is_nil(notice(vim.api.nvim_win_get_buf(input(s, "ours").win)))
        assert.are.same(
            { "" },
            vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(theirs.win), 0, -1, false)
        )
        vim.g.statusline_winid = theirs.win
        assert.are.equal("THEIRS (feature) · deleted", merge.winbar())
        vim.g.statusline_winid = input(s, "ours").win
        assert.are.equal("OURS (HEAD)", merge.winbar())
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · deleted in theirs · 2 files left",
            plain(merge.winbar())
        )
    end)

    it("labels the ours pane deleted when ours deleted the file", function()
        local root = conflict_repo_modify_delete({ "f.txt" }, "ours")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        assert.are.equal("ours", s.deleted)
        vim.g.statusline_winid = input(s, "ours").win
        assert.are.equal("OURS (HEAD) · deleted", merge.winbar())
        vim.g.statusline_winid = input(s, "theirs").win
        assert.are.equal("THEIRS (feature)", merge.winbar())
    end)

    it("shows the original in the diff4 base pane", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ path = root .. "/a.txt", layout = "diff4" })
        local base = input(assert(merge.current()), "base")
        assert.are.same(
            { "a" },
            vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(base.win), 0, -1, false)
        )
    end)

    it("lists which take key keeps and which deletes in g?", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local txt = help_text(open_at(root, "a.txt"))
        assert.is_truthy(txt:find("<leader>co%s+keep the file"))
        assert.is_truthy(txt:find("<leader>ct%s+delete the file"))
        assert.is_nil(txt:find("take base", 1, true))
    end)

    it("steps onto a modify/delete file with ]f", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "f.txt")
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("a.txt", merge.current().path)
    end)

    for _, deleter in ipairs({ "theirs", "ours" }) do
        local keeper = deleter == "theirs" and "ours" or "theirs"

        it(("keeps a symlink %s deleted as a link"):format(deleter), function()
            local root = conflict_repo_symlink_modify_delete({ "f.txt" }, deleter)
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, "a.lnk")
            assert.are.equal("symlink", s.whole)
            assert.are.equal(deleter, s.deleted)
            assert.are.equal(
                "symlink → target.txt",
                notice(vim.api.nvim_win_get_buf(input(s, keeper).win))
            )
            fire(s.result_buf, "differ: take " .. keeper)
            assert.matches("^120000 ", git_ok(root, "ls-files", "-s", "--", "a.lnk"))
            assert.are.equal("target.txt", vim.uv.fs_readlink(root .. "/a.lnk"))
            assert.are.same({ "target" }, vim.fn.readfile(root .. "/target.txt"))
        end)

        it(("deletes a symlink %s deleted on taking that side"):format(deleter), function()
            local root = conflict_repo_symlink_modify_delete({ "f.txt" }, deleter)
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, "a.lnk")
            confirming(1, function()
                fire(s.result_buf, "differ: take " .. deleter)
            end)
            assert.are.equal("", git_ok(root, "ls-files", "-s", "--", "a.lnk"))
            assert.is_nil(vim.uv.fs_lstat(root .. "/a.lnk"))
            assert.are.equal("a.lnk deletion staged", notice(s.result_buf))
        end)
    end

    it("steps onto a modify/delete symlink with ]f", function()
        local root = conflict_repo_symlink_modify_delete({ "f.txt" }, "theirs")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "f.txt")
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("a.lnk", merge.current().path)
    end)

    it("keeps the file on taking the side that modified it, staying put", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        _G.notifs = {}
        fire(s.result_buf, "differ: take ours")
        assert.are.equal(s, merge.current())
        assert.are.equal("", status(root, "a.txt")) -- ours is HEAD's version
        assert.are.equal("OURS", vim.fn.readfile(root .. "/a.txt")[1])
        assert.is_true(s.resolved)
        vim.g.statusline_winid = s.result_win
        assert.are.equal("RESULT · file 1/2 · staged · 1 file left", plain(merge.winbar()))
    end)

    it("keeps a delete/modify file on taking theirs", function()
        local root = conflict_repo_modify_delete({ "f.txt" }, "ours")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        fire(s.result_buf, "differ: take theirs")
        assert.are.equal("A  a.txt", status(root, "a.txt"))
        assert.are.equal("THEIRS", vim.fn.readfile(root .. "/a.txt")[1])
    end)

    it("deletes the file on taking the deleting side, once confirmed", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        local real = s.result_buf
        local prompt = confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.are.equal("Delete a.txt?", prompt)
        assert.are.equal(s, merge.current())
        assert.are.equal("D  a.txt", status(root, "a.txt"))
        assert.are.equal(0, vim.fn.filereadable(root .. "/a.txt"))
        -- the result window holds an empty scratch buffer, the real one is unloaded
        assert.are_not.equal(real, s.result_buf)
        assert.are.equal(s.result_buf, vim.api.nvim_win_get_buf(s.result_win))
        assert.is_false(vim.api.nvim_buf_is_loaded(real))
        assert.are.equal("a.txt deletion staged", notice(s.result_buf))
        assert.is_false(vim.wo[s.result_win].number)
        vim.g.statusline_winid = s.result_win
        assert.are.equal("RESULT · file 1/2 · deleted · 1 file left", plain(merge.winbar()))
    end)

    it("hands a deleted file's buffer back without its window options", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/a.txt") -- a window outside the session keeps the real buffer
        local s = open_at(root, "a.txt")
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        merge.close()
        git_ok(root, "checkout", "HEAD", "--", "a.txt")
        vim.cmd("new")
        vim.cmd.edit(root .. "/a.txt")
        assert_undressed()
    end)

    it("deletes a delete/modify file on taking ours", function()
        local root = conflict_repo_modify_delete({ "f.txt" }, "ours")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        confirming(1, function()
            fire(s.result_buf, "differ: take ours")
        end)
        assert.are.equal("", status(root, "a.txt"))
        assert.are.equal(0, vim.fn.filereadable(root .. "/a.txt"))
    end)

    it("doesn't stage a write of the deleted file from a window outside the session", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/a.txt")
        local s = open_at(root, "a.txt")
        local real = s.result_buf
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.is_true(vim.api.nvim_buf_is_loaded(real))
        vim.api.nvim_buf_call(real, function()
            vim.cmd("silent write")
        end)
        assert.are.equal("", vim.trim(git_ok(root, "ls-files", "--stage", "--", "a.txt")))
    end)

    it("opens the continue picker from the deleted file's buffer", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        local select = vim.ui.select
        local prompt
        vim.ui.select = function(_, opts)
            prompt = opts.prompt
        end
        fire(s.result_buf, "differ: continue, skip or abort the operation")
        vim.ui.select = select
        assert.are.equal("1 conflicted file left", prompt)
    end)

    it("opens the continue picker from an input pane", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        local ours = vim.api.nvim_win_get_buf(input(s, "ours").win)
        local select = vim.ui.select
        local prompt
        vim.ui.select = function(_, opts)
            prompt = opts.prompt
        end
        fire(ours, "differ: continue, skip or abort the operation")
        vim.ui.select = select
        assert.are.equal("2 conflicted files left", prompt)
    end)

    it("says there's nothing to write on a :w after the delete", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        vim.api.nvim_set_current_win(s.result_win)
        _G.notifs = {}
        vim.cmd("write")
        assert.are.equal("differ: a.txt deletion staged: nothing to write", _G.notifs[1].msg)
        assert.are.equal(0, vim.fn.filereadable(root .. "/a.txt"))
    end)

    it("leaves the file alone when the delete isn't confirmed", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        confirming(2, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.are.equal("UD a.txt", status(root, "a.txt"))
        assert.is_false(s.resolved)
    end)

    it("leaves the file conflicted when git rm fails", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        local real = s.result_buf
        local git_mod = require("differ.git")
        local remove = git_mod.remove
        git_mod.remove = function()
            return false
        end
        local ok, err = pcall(confirming, 1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        git_mod.remove = remove
        assert(ok, err)
        assert.are.equal("UD a.txt", status(root, "a.txt"))
        assert.is_false(s.resolved)
        assert.are.equal(real, s.result_buf)
    end)

    it("says why when keeping the file can't write it", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        vim.fn.setfperm(root .. "/a.txt", "r--r--r--")
        _G.notifs = {}
        fire(s.result_buf, "differ: take ours")
        assert.are.equal(vim.log.levels.ERROR, _G.notifs[#_G.notifs].level)
        assert.are.equal("UD a.txt", status(root, "a.txt"))
        assert.is_false(s.resolved)
    end)

    it("deletes nothing when the merge tool closed while the prompt was up", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        _G.notifs = {}
        confirming(1, function()
            local confirm = vim.fn.confirm
            vim.fn.confirm = function(msg)
                merge.close()
                return confirm(msg)
            end
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.are.same({}, _G.notifs)
        assert.are.equal("UD a.txt", status(root, "a.txt"))
        assert.are.equal(1, vim.fn.filereadable(root .. "/a.txt"))
    end)

    it("refuses to delete over unsaved edits", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        vim.api.nvim_buf_set_lines(s.result_buf, 0, -1, false, { "edited" })
        _G.notifs = {}
        local prompt = confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.is_nil(prompt)
        assert.are.equal("UD a.txt", status(root, "a.txt"))
        assert.are.equal("differ: unsaved changes: drop them with :e! to delete", _G.notifs[1].msg)
    end)

    it("stays open after a delete while the git-dir watcher catches up", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        after_git_change(s, function()
            confirming(1, function()
                fire(s.result_buf, "differ: take theirs")
            end)
        end)
        assert.are.equal(s, merge.current())
    end)

    it("says base, both and none don't apply", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        for _, desc in ipairs({
            "differ: take base",
            "differ: take both",
            "differ: drop the conflict",
        }) do
            _G.notifs = {}
            fire(s.result_buf, desc)
            assert.are.equal(
                "differ: a modify/delete conflict is kept or deleted: take ours or theirs",
                _G.notifs[1].msg
            )
        end
        assert.are.equal("UD a.txt", status(root, "a.txt"))
    end)

    it("steps past an untouched modify/delete file without keeping it", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("f.txt", merge.current().path)
        assert.are.equal("UD a.txt", status(root, "a.txt"))
    end)

    it("keeps an edited modify/delete file when stepping past it", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        vim.api.nvim_buf_set_lines(s.result_buf, 0, -1, false, { "edited" })
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("f.txt", merge.current().path)
        assert.are.equal("M  a.txt", status(root, "a.txt"))
    end)

    it("steps on from a deleted file with ]f", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("f.txt", merge.current().path)
        assert.are.same({}, _G.notifs)
    end)

    for _, case in ipairs({ { "delete", "theirs", "deleted" }, { "keep", "ours", "staged" } }) do
        it("shows done in the winbar after a " .. case[1] .. " of the last conflict", function()
            local root = conflict_repo_modify_delete({ "f.txt" })
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, "f.txt")
            take_ours_and_settle(s)
            fire(s.result_buf, "differ: next conflicted file")
            local a = merge.current()
            assert.are.equal("a.txt", a.path)
            confirming(1, function()
                fire(a.result_buf, "differ: take " .. case[2])
            end)
            vim.g.statusline_winid = a.result_win
            local bar = "RESULT · file 1/2 · %s · all conflicts resolved · gC to continue"
            assert.are.equal(bar:format(case[3]), plain(merge.winbar()))
        end)
    end

    it("says a resolved modify/delete file is already resolved", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        fire(s.result_buf, "differ: take ours")
        _G.notifs = {}
        fire(s.result_buf, "differ: take theirs")
        assert.are.equal("differ: a.txt is already resolved", _G.notifs[1].msg)
        assert.are.equal(1, vim.fn.filereadable(root .. "/a.txt"))
    end)
end)

describe(":Differ mergetool added by one side, deleted by both", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    -- AU a-ours.txt and UA a-theirs.txt: the side the file was added on, and the other
    local ADDED = {
        { path = "a-ours.txt", adder = "ours", other = "theirs", state = "added by us" },
        { path = "a-theirs.txt", adder = "theirs", other = "ours", state = "added by them" },
    }
    local LABELS = { ours = "OURS (HEAD)", theirs = "THEIRS (feature)" }

    for _, case in ipairs(ADDED) do
        it(("opens a file %s, labelled and the other pane empty"):format(case.state), function()
            local root = conflict_repo_renamed({ "f.txt" })
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, case.path)
            assert.are.equal(case.other, s.deleted)
            assert.are.same({ "renamed" }, vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false))
            local other = input(s, case.other)
            assert.are.equal("not in " .. case.other, notice(vim.api.nvim_win_get_buf(other.win)))
            vim.g.statusline_winid = input(s, case.adder).win
            assert.are.equal(LABELS[case.adder] .. " · added", merge.winbar())
            vim.g.statusline_winid = other.win
            assert.are.equal(LABELS[case.other], merge.winbar())
            vim.g.statusline_winid = s.result_win
            assert.matches(" · " .. case.state .. " · 4 files left$", plain(merge.winbar()))
        end)

        it(("keeps a file %s on taking %s"):format(case.state, case.adder), function()
            local root = conflict_repo_renamed({ "f.txt" })
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, case.path)
            fire(s.result_buf, "differ: take " .. case.adder)
            assert.matches("^100644 %x+ 0\t", git_ok(root, "ls-files", "-s", "--", case.path))
            assert.are.same({ "renamed" }, vim.fn.readfile(root .. "/" .. case.path))
            assert.is_true(s.resolved)
        end)

        it(("deletes a file %s on taking %s"):format(case.state, case.other), function()
            local root = conflict_repo_renamed({ "f.txt" })
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, case.path)
            local prompt = confirming(1, function()
                fire(s.result_buf, "differ: take " .. case.other)
            end)
            assert.are.equal(("Delete %s?"):format(case.path), prompt)
            assert.are.equal("", git_ok(root, "ls-files", "-s", "--", case.path))
            assert.are.equal(0, vim.fn.filereadable(root .. "/" .. case.path))
            assert.are.equal(case.path .. " deletion staged", notice(s.result_buf))
        end)

        it(("keeps a symlink %s as a link"):format(case.state), function()
            local root = conflict_repo_renamed({ "f.txt" }, true)
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, case.path)
            assert.are.equal("symlink", s.whole)
            assert.are.equal(case.other, s.deleted)
            assert.are.equal(
                "symlink → target.txt",
                notice(vim.api.nvim_win_get_buf(input(s, case.adder).win))
            )
            fire(s.result_buf, "differ: take " .. case.adder)
            assert.matches("^120000 %x+ 0\t", git_ok(root, "ls-files", "-s", "--", case.path))
            assert.are.equal("target.txt", vim.uv.fs_readlink(root .. "/" .. case.path))
        end)
    end

    it("says base, both and none don't apply to a file one side added", function()
        local root = conflict_repo_renamed({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a-ours.txt")
        for _, desc in ipairs({
            "differ: take base",
            "differ: take both",
            "differ: drop the conflict",
        }) do
            _G.notifs = {}
            fire(s.result_buf, desc)
            assert.are.equal(
                "differ: a file added by one side is kept or deleted: take ours or theirs",
                _G.notifs[1].msg
            )
        end
        assert.are.equal("AU a-ours.txt", status(root, "a-ours.txt"))
    end)

    it("opens a file deleted by both, every pane a notice", function()
        local root = conflict_repo_renamed({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        assert.are.equal("both", s.deleted)
        assert.are.equal("deleted in ours", notice(vim.api.nvim_win_get_buf(input(s, "ours").win)))
        assert.are.equal(
            "deleted in theirs",
            notice(vim.api.nvim_win_get_buf(input(s, "theirs").win))
        )
        assert.are.equal("deleted by both: take ours or theirs to delete it", notice(s.result_buf))
        assert.are.equal("acwrite", vim.bo[s.result_buf].buftype)
        assert.are.equal(0, vim.fn.filereadable(root .. "/a.txt"))
        vim.g.statusline_winid = input(s, "ours").win
        assert.are.equal("OURS (HEAD) · deleted", merge.winbar())
        vim.g.statusline_winid = input(s, "theirs").win
        assert.are.equal("THEIRS (feature) · deleted", merge.winbar())
        vim.g.statusline_winid = s.result_win
        assert.matches(" · deleted by both · 4 files left$", plain(merge.winbar()))
        local txt = help_text(s)
        assert.is_truthy(txt:find("<leader>co%s+delete the file"))
        assert.is_truthy(txt:find("<leader>ct%s+delete the file"))
    end)

    for _, side in ipairs({ "ours", "theirs" }) do
        it(("stages the removal of a file deleted by both on taking %s"):format(side), function()
            local root = conflict_repo_renamed({ "f.txt" })
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, "a.txt")
            local prompt = confirming(1, function()
                fire(s.result_buf, "differ: take " .. side)
            end)
            assert.are.equal("Delete a.txt?", prompt)
            assert.are.equal(s, merge.current())
            assert.are.equal("", git_ok(root, "ls-files", "-s", "--", "a.txt"))
            assert.is_false(vim.tbl_contains(require("differ.git").conflicted(root), "a.txt"))
            assert.are.equal("a.txt deletion staged", notice(s.result_buf))
        end)
    end

    it("says why base, both and none don't apply to a file deleted by both", function()
        local root = conflict_repo_renamed({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        for _, desc in ipairs({
            "differ: take base",
            "differ: take both",
            "differ: drop the conflict",
        }) do
            _G.notifs = {}
            fire(s.result_buf, desc)
            assert.are.equal(
                "differ: a.txt was deleted by both: take ours or theirs to delete it",
                _G.notifs[1].msg
            )
        end
        assert.are.equal("DD a.txt", status(root, "a.txt"))
    end)

    it("writes nothing on :w over a file deleted by both", function()
        local root = conflict_repo_renamed({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        vim.api.nvim_set_current_win(s.result_win)
        _G.notifs = {}
        vim.cmd("silent write")
        assert.are.equal("differ: a.txt was deleted by both: nothing to write", _G.notifs[1].msg)
        assert.are.equal(0, vim.fn.filereadable(root .. "/a.txt"))
        assert.are.equal("DD a.txt", status(root, "a.txt"))
    end)

    it("steps through every path a rename on both sides leaves with ]f", function()
        local root = conflict_repo_renamed({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "f.txt")
        local seen = {}
        for _ = 1, 3 do
            fire(merge.current().result_buf, "differ: next conflicted file")
            seen[#seen + 1] = merge.current().path
        end
        assert.are.same({ "a-ours.txt", "a-theirs.txt", "a.txt" }, seen)
        assert.are_not.equal(s, merge.current())
    end)
end)

describe(":Differ mergetool binary", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    local function bytes(path)
        local fd = assert(io.open(path, "rb"))
        local data = fd:read("*a")
        fd:close()
        return data
    end

    local function oid(root, spec)
        return vim.trim(git_ok(root, "rev-parse", spec))
    end

    it("opens a binary conflict with notice panes, never the file's bytes", function()
        local root = conflict_repo_binary()
        vim.cmd.edit(root .. "/f.txt")
        local ours, theirs = oid(root, ":2:a.bin"), oid(root, ":3:a.bin")
        local s = open_at(root, "a.bin")
        assert.are.equal("binary", s.whole)
        assert.are.equal("acwrite", vim.bo[s.result_buf].buftype)
        assert.are.same({ "" }, vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false))
        assert.are.equal("binary file: take ours or theirs", notice(s.result_buf))
        local ours_buf = vim.api.nvim_win_get_buf(input(s, "ours").win)
        local theirs_buf = vim.api.nvim_win_get_buf(input(s, "theirs").win)
        assert.are.equal("binary · 5 B · " .. ours:sub(1, 7), notice(ours_buf))
        assert.are.equal("binary · 7 B · " .. theirs:sub(1, 7), notice(theirs_buf))
        assert.are.same({ "" }, vim.api.nvim_buf_get_lines(ours_buf, 0, -1, false))
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · binary · not staged · 2 files left",
            plain(merge.winbar())
        )
    end)

    it("names theirs from the merge head, having no markers to name it", function()
        local root = conflict_repo_binary()
        vim.cmd.edit(root .. "/f.txt")
        vim.g.statusline_winid = input(open_at(root, "a.bin"), "theirs").win
        assert.are.equal("THEIRS (feature)", merge.winbar())
    end)

    it("names theirs as the commit a rebase is replaying", function()
        local root = conflict_repo_binary()
        git_ok(root, "merge", "--abort")
        git_ok(root, "checkout", "-q", "feature")
        git(root, "rebase", "main")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.bin")
        vim.g.statusline_winid = input(s, "theirs").win
        assert.are.equal("THEIRS (feature)", merge.winbar())
        vim.g.statusline_winid = input(s, "ours").win
        assert.are.equal("OURS (HEAD)", merge.winbar())
    end)

    for _, case in ipairs({ { "ours", "ours\0" }, { "theirs", "theirs\0" } }) do
        it("stages " .. case[1] .. "'s blob on taking " .. case[1] .. ", staying put", function()
            local root = conflict_repo_binary()
            vim.cmd.edit(root .. "/f.txt")
            local want = oid(root, (":%d:a.bin"):format(case[1] == "ours" and 2 or 3))
            local s = open_at(root, "a.bin")
            after_git_change(s, function()
                fire(s.result_buf, "differ: take " .. case[1])
            end)
            assert.are.equal(s, merge.current())
            assert.are.equal(want, oid(root, ":0:a.bin"))
            assert.are.equal(case[2], bytes(root .. "/a.bin"))
            assert.is_true(s.resolved)
            assert.are.equal(("took %s, staged"):format(case[1]), notice(s.result_buf))
            vim.g.statusline_winid = s.result_win
            assert.are.equal("RESULT · file 1/2 · staged · 1 file left", plain(merge.winbar()))
        end)
    end

    it("says base, both and none don't apply", function()
        local root = conflict_repo_binary()
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.bin")
        for _, desc in ipairs({
            "differ: take base",
            "differ: take both",
            "differ: drop the conflict",
        }) do
            _G.notifs = {}
            fire(s.result_buf, desc)
            assert.are.equal(
                "differ: a.bin is a binary file: take ours or theirs",
                _G.notifs[1].msg
            )
        end
        assert.are.equal("UU a.bin", status(root, "a.bin"))
    end)

    it("says a taken binary file is already resolved", function()
        local root = conflict_repo_binary()
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.bin")
        fire(s.result_buf, "differ: take ours")
        _G.notifs = {}
        fire(s.result_buf, "differ: take theirs")
        assert.are.equal("differ: a.bin is already resolved", _G.notifs[1].msg)
        assert.are.equal("ours\0", bytes(root .. "/a.bin"))
    end)

    it("writes nothing on :w", function()
        local root = conflict_repo_binary()
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.bin")
        vim.api.nvim_set_current_win(s.result_win)
        _G.notifs = {}
        vim.cmd("silent write")
        assert.are.equal("differ: a.bin is a binary file: nothing to write", _G.notifs[1].msg)
        assert.are.equal("UU a.bin", status(root, "a.bin"))
        assert.are.equal("ours\0", bytes(root .. "/a.bin"))
    end)

    it("steps onto a binary file with ]f, and past it untaken", function()
        local root = conflict_repo_binary()
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "f.txt")
        fire(s.result_buf, "differ: next conflicted file")
        local b = merge.current()
        assert.are.equal("a.bin", b.path)
        fire(b.result_buf, "differ: next conflicted file")
        assert.are.equal("f.txt", merge.current().path)
        assert.are.equal("UU a.bin", status(root, "a.bin"))
    end)

    it("fires the done notify when a take resolves the last conflict", function()
        local root = conflict_repo_binary()
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "f.txt")
        take_ours_and_settle(s)
        fire(s.result_buf, "differ: next conflicted file")
        local b = merge.current()
        assert.are.equal("a.bin", b.path)
        _G.notifs = {}
        local select = vim.ui.select
        local prompt
        vim.ui.select = function(_, opts)
            prompt = opts.prompt
        end
        fire(b.result_buf, "differ: continue, skip or abort the operation")
        vim.ui.select = select
        assert.are.equal("1 conflicted file left", prompt)
        fire(b.result_buf, "differ: take theirs")
        assert.is_true(b.resolved)
    end)

    it("lists only the take keys in g?", function()
        local root = conflict_repo_binary()
        vim.cmd.edit(root .. "/f.txt")
        local txt = help_text(open_at(root, "a.bin"))
        assert.is_truthy(txt:find("<leader>co%s+take ours"))
        assert.is_truthy(txt:find("<leader>ct%s+take theirs"))
        assert.is_nil(txt:find("take base", 1, true))
        assert.is_nil(txt:find(":w", 1, true))
    end)

    it("takes a side of a binary add/add, its base pane empty", function()
        local root = conflict_repo_binary("add")
        vim.cmd.edit(root .. "/f.txt")
        merge.open({ path = root .. "/a.bin", layout = "diff4" })
        local s = assert(merge.current())
        local base = input(s, "base")
        assert.is_nil(notice(vim.api.nvim_win_get_buf(base.win)))
        vim.g.statusline_winid = base.win
        assert.are.equal("BASE · no common ancestor", merge.winbar())
        fire(s.result_buf, "differ: take theirs")
        assert.are.equal("theirs\0", bytes(root .. "/a.bin"))
        assert.is_true(s.resolved)
    end)

    it("keeps a binary modify/delete file byte for byte", function()
        local root = conflict_repo_binary("delete")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.bin")
        assert.are.equal("theirs", s.deleted)
        assert.are.equal("acwrite", vim.bo[s.result_buf].buftype)
        assert.are.equal(
            "deleted in theirs",
            notice(vim.api.nvim_win_get_buf(input(s, "theirs").win))
        )
        fire(s.result_buf, "differ: take ours")
        assert.are.equal("", status(root, "a.bin"))
        assert.are.equal("ours\0", bytes(root .. "/a.bin"))
        assert.are.equal("took ours, staged", notice(s.result_buf))
    end)

    it("deletes a binary modify/delete file on taking the deleting side", function()
        local root = conflict_repo_binary("delete")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.bin")
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.are.equal("D  a.bin", status(root, "a.bin"))
        assert.are.equal("a.bin deletion staged", notice(s.result_buf))
    end)
end)

describe(":Differ mergetool symlink", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    it("opens a symlink conflict with each side's target, never following the link", function()
        local root = conflict_repo_symlink({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.lnk")
        assert.are.equal("symlink", s.whole)
        assert.are.equal("acwrite", vim.bo[s.result_buf].buftype)
        assert.are.equal("symlink: take ours or theirs", notice(s.result_buf))
        assert.are.equal(
            "symlink → ours-target",
            notice(vim.api.nvim_win_get_buf(input(s, "ours").win))
        )
        assert.are.equal(
            "symlink → theirs-target",
            notice(vim.api.nvim_win_get_buf(input(s, "theirs").win))
        )
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · symlink · not staged · 2 files left",
            plain(merge.winbar())
        )
    end)

    for _, side in ipairs({ "ours", "theirs" }) do
        it(("stages %s's link on taking it"):format(side), function()
            local root = conflict_repo_symlink({ "f.txt" })
            vim.cmd.edit(root .. "/f.txt")
            local s = open_at(root, "a.lnk")
            fire(s.result_buf, "differ: take " .. side)
            local entry = git_ok(root, "ls-files", "-s", "--", "a.lnk")
            assert.matches("^120000 %x+ 0\t", entry)
            assert.are.equal(side .. "-target", vim.uv.fs_readlink(root .. "/a.lnk"))
            assert.are.equal("took " .. side .. ", staged", notice(s.result_buf))
            assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
        end)
    end

    it("refuses take base, naming the kind", function()
        local root = conflict_repo_symlink({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.lnk")
        _G.notifs = {}
        fire(s.result_buf, "differ: take base")
        assert.are.equal("differ: a.lnk is a symlink: take ours or theirs", _G.notifs[1].msg)
        assert.are.same({ "a.lnk", "f.txt" }, require("differ.git").conflicted(root))
    end)
end)

describe(":Differ mergetool submodule", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    -- a repo where merging `feature` conflicts on the checked-out submodule sub, its
    -- commits diverged ("ours work" vs "theirs work", so neither fast-forwards), sorted
    -- after a content conflict in f.txt. `deleted` deletes sub on feature instead
    ---@param deleted boolean|nil
    local conflict_repo_checked_out_submodule = fixture.cached(function(deleted)
        local upstream = vim.fn.tempname()
        vim.fn.mkdir(upstream, "p")
        git_ok(upstream, "init", "-q")
        write(upstream .. "/x.txt", "base\n")
        git_ok(upstream, "add", "x.txt")
        git_ok(upstream, "commit", "-q", "-m", "base work")
        for _, side in ipairs({ "ours", "theirs" }) do
            git_ok(upstream, "checkout", "-q", "-b", side, "main")
            write(upstream .. "/x.txt", side .. "\n")
            git_ok(upstream, "commit", "-q", "-am", side .. " work")
        end
        git_ok(upstream, "checkout", "-q", "main") -- the commit the submodule add clones at
        local root = vim.fn.tempname()
        vim.fn.mkdir(root, "p")
        git_ok(root, "init", "-q")
        write(root .. "/f.txt", "a\nb\nc\n")
        git_ok(root, "-c", "protocol.file.allow=always", "submodule", "add", "-q", upstream, "sub")
        git_ok(root, "add", ".")
        git_ok(root, "commit", "-q", "-m", "base")
        git_ok(root, "checkout", "-q", "-b", "feature")
        if deleted then
            git_ok(root, "rm", "-q", "sub")
        else
            git_ok(root .. "/sub", "checkout", "-q", "theirs")
        end
        write(root .. "/f.txt", "a\nTHEIRS\nc\n")
        git_ok(root, "commit", "-q", "-am", "theirs")
        git_ok(root, "checkout", "-q", "main")
        if deleted then
            git_ok(root, "submodule", "update", "-q")
        end
        git_ok(root .. "/sub", "checkout", "-q", "ours")
        write(root .. "/f.txt", "a\nOURS\nc\n")
        git_ok(root, "commit", "-q", "-am", "ours")
        git(root, "merge", "feature")
        return root
    end)

    local function oid(root, spec)
        return vim.trim(git_ok(root, "rev-parse", spec))
    end

    it("opens a submodule conflict with each side's commit and subject", function()
        local root = conflict_repo_checked_out_submodule()
        vim.cmd.edit(root .. "/f.txt")
        local ours, theirs = oid(root .. "/sub", "ours"), oid(root .. "/sub", "theirs")
        local s = open_at(root, "sub")
        assert.are.equal("submodule", s.whole)
        assert.are.equal("acwrite", vim.bo[s.result_buf].buftype)
        assert.are.equal("submodule: take ours or theirs", notice(s.result_buf))
        assert.are.equal(
            ("commit %s · ours work"):format(ours:sub(1, 7)),
            notice(vim.api.nvim_win_get_buf(input(s, "ours").win))
        )
        assert.are.equal(
            ("commit %s · theirs work"):format(theirs:sub(1, 7)),
            notice(vim.api.nvim_win_get_buf(input(s, "theirs").win))
        )
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 2/2 · submodule · not staged · 2 files left",
            plain(merge.winbar())
        )
    end)

    for _, side in ipairs({ "ours", "theirs" }) do
        it(("checks out and stages %s's commit on taking it"):format(side), function()
            local root = conflict_repo_checked_out_submodule()
            vim.cmd.edit(root .. "/f.txt")
            local want = oid(root .. "/sub", side)
            local s = open_at(root, "sub")
            after_git_change(s, function()
                fire(s.result_buf, "differ: take " .. side)
            end)
            assert.are.equal(s, merge.current())
            assert.are.equal(want, oid(root .. "/sub", "HEAD"))
            local entry = git_ok(root, "ls-files", "-s", "--", "sub")
            assert.matches("^160000 " .. want .. " 0\t", entry)
            assert.is_true(s.resolved)
            assert.are.equal("took " .. side .. ", staged", notice(s.result_buf))
            assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
        end)
    end

    it("refuses with git's message when the checkout would lose local changes", function()
        local root = conflict_repo_checked_out_submodule()
        vim.cmd.edit(root .. "/f.txt")
        write(root .. "/sub/x.txt", "local\n")
        local s = open_at(root, "sub")
        _G.notifs = {}
        fire(s.result_buf, "differ: take theirs")
        local last = _G.notifs[#_G.notifs]
        assert.matches("^differ: checkout in sub failed: .*local changes", last.msg)
        assert.are.equal(vim.log.levels.ERROR, last.level)
        assert.is_false(s.resolved)
        assert.are.equal(oid(root .. "/sub", "ours"), oid(root .. "/sub", "HEAD"))
        assert.are.same({ "f.txt", "sub" }, require("differ.git").conflicted(root))
    end)

    it("shows the commit id alone and stages it when the submodule isn't checked out", function()
        local root = conflict_repo_submodule({ "f.txt" })
        vim.cmd.edit(root .. "/f.txt")
        local head = oid(root, "HEAD")
        local s = open_at(root, "a-sub")
        local ours = oid(root, ":2:a-sub")
        assert.are.equal(
            "commit " .. ours:sub(1, 7),
            notice(vim.api.nvim_win_get_buf(input(s, "ours").win))
        )
        fire(s.result_buf, "differ: take ours")
        assert.matches("^160000 " .. ours .. " 0\t", git_ok(root, "ls-files", "-s", "--", "a-sub"))
        -- the commit is in the superproject too, which a checkout there would land on
        assert.are.equal(head, oid(root, "HEAD"))
        assert.is_true(s.resolved)
        assert.are.equal(
            "took ours, staged: git submodule update --init checks it out",
            notice(s.result_buf)
        )
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
    end)

    it("refuses the take on a submodule that isn't checked out with no operation", function()
        local root = conflict_repo_submodule({ "f.txt" })
        vim.fn.delete(root .. "/.git/MERGE_HEAD") -- the unmerged index a stash pop leaves
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a-sub")
        _G.notifs = {}
        fire(s.result_buf, "differ: take ours")
        assert.are.equal(
            "differ: a-sub isn't checked out, and with no operation in progress nothing would keep the take",
            _G.notifs[#_G.notifs].msg
        )
        assert.is_false(s.resolved)
        assert.are.same({ "a-sub", "f.txt" }, require("differ.git").conflicted(root))
    end)

    it("keeps a submodule theirs deleted by checking out ours", function()
        local root = conflict_repo_checked_out_submodule(true)
        vim.cmd.edit(root .. "/f.txt")
        local want = oid(root .. "/sub", "ours")
        local s = open_at(root, "sub")
        assert.are.equal("theirs", s.deleted)
        assert.are.equal(
            "deleted in theirs",
            notice(vim.api.nvim_win_get_buf(input(s, "theirs").win))
        )
        fire(s.result_buf, "differ: take ours")
        assert.matches("^160000 " .. want .. " 0\t", git_ok(root, "ls-files", "-s", "--", "sub"))
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
    end)

    it("deletes a submodule theirs deleted with git rm", function()
        local root = conflict_repo_checked_out_submodule(true)
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "sub")
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.are.equal("", git_ok(root, "ls-files", "-s", "--", "sub"))
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
    end)
end)

describe(":Differ mergetool file set not to merge", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    -- a repo where merging `feature` conflicts on a.txt, which `-merge` keeps git from
    -- line-merging, sorted before a content conflict in f.txt
    local conflict_repo_no_merge = fixture.cached(function()
        local root = vim.fn.tempname()
        vim.fn.mkdir(root, "p")
        git_ok(root, "init", "-q")
        write(root .. "/.gitattributes", "a.txt -merge\n")
        write(root .. "/a.txt", "a\nb\n")
        write(root .. "/f.txt", "a\nb\nc\n")
        git_ok(root, "add", ".")
        git_ok(root, "commit", "-q", "-m", "base")
        git_ok(root, "checkout", "-q", "-b", "feature")
        write(root .. "/a.txt", "a\nTHEIRS\n")
        write(root .. "/f.txt", "a\nTHEIRS\nc\n")
        git_ok(root, "commit", "-q", "-am", "theirs")
        git_ok(root, "checkout", "-q", "main")
        write(root .. "/a.txt", "a\nOURS\n")
        write(root .. "/f.txt", "a\nOURS\nc\n")
        git_ok(root, "commit", "-q", "-am", "ours")
        git(root, "merge", "feature")
        return root
    end)

    it("opens it whole with type and size, and stages theirs whole on taking it", function()
        local root = conflict_repo_no_merge()
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        assert.are.equal("text", s.whole)
        assert.are.equal("file git won't merge: take ours or theirs", notice(s.result_buf))
        local theirs = vim.trim(git_ok(root, "rev-parse", ":3:a.txt"))
        assert.are.equal(
            "text · 9 B · " .. theirs:sub(1, 7),
            notice(vim.api.nvim_win_get_buf(input(s, "theirs").win))
        )
        fire(s.result_buf, "differ: take theirs")
        assert.are.same({ "a", "THEIRS" }, vim.fn.readfile(root .. "/a.txt"))
        assert.are.equal("M  a.txt", status(root, "a.txt"))
        assert.matches("^100644 " .. theirs .. " 0", git_ok(root, "ls-files", "-s", "--", "a.txt"))
    end)
end)

describe(":Differ mergetool every conflicted path", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    -- a repo where merging `feature` renames a.txt on both sides (a-ours.txt AU, a-theirs.txt
    -- UA, a.txt DD) and conflicts on b.bin (binary), c.lnk (symlink) and f.txt (text), with
    -- clean.txt unchanged
    local conflict_repo_mixed = fixture.cached(function()
        local root = vim.fn.tempname()
        local function side(name)
            write(root .. "/b.bin", name .. "\0")
            vim.fn.delete(root .. "/c.lnk")
            vim.uv.fs_symlink(name .. "-target", root .. "/c.lnk")
            write(root .. "/f.txt", "a\n" .. name .. "\nc\n")
        end
        vim.fn.mkdir(root, "p")
        git_ok(root, "init", "-q")
        write(root .. "/a.txt", "renamed\n")
        write(root .. "/clean.txt", "clean\n")
        side("base")
        git_ok(root, "add", ".")
        git_ok(root, "commit", "-q", "-m", "base")
        git_ok(root, "checkout", "-q", "-b", "feature")
        git_ok(root, "mv", "a.txt", "a-theirs.txt")
        side("theirs")
        git_ok(root, "add", ".")
        git_ok(root, "commit", "-q", "-m", "theirs")
        git_ok(root, "checkout", "-q", "main")
        git_ok(root, "mv", "a.txt", "a-ours.txt")
        side("ours")
        git_ok(root, "add", ".")
        git_ok(root, "commit", "-q", "-m", "ours")
        git(root, "merge", "feature")
        return root
    end)

    ---@param direction "next"|"previous"
    ---@param times integer
    ---@return string[]
    local function step(direction, times)
        local seen = {}
        for _ = 1, times do
            fire(merge.current().result_buf, ("differ: %s conflicted file"):format(direction))
            seen[#seen + 1] = merge.current().path
        end
        return seen
    end

    it("steps through every kind with ]f and back with [f", function()
        local root = conflict_repo_mixed()
        assert.are.same(
            { "a-ours.txt", "a-theirs.txt", "a.txt", "b.bin", "c.lnk", "f.txt" },
            require("differ.git").conflicted(root)
        )
        vim.cmd.edit(root .. "/clean.txt")
        open_at(root, "f.txt")
        assert.are.same(
            { "a-ours.txt", "a-theirs.txt", "a.txt", "b.bin", "c.lnk" },
            step("next", 5)
        )
        assert.are.same(
            { "b.bin", "a.txt", "a-theirs.txt", "a-ours.txt", "f.txt" },
            step("previous", 5)
        )
    end)

    it("offers every conflicted path in the picker, and opens the one picked", function()
        local root = conflict_repo_mixed()
        vim.cmd.edit(root .. "/clean.txt")
        local select = vim.ui.select
        local items
        vim.ui.select = function(choices, _, on_choice)
            items = choices
            on_choice("a.txt")
        end
        local ok, err = pcall(merge.open, {})
        vim.ui.select = select
        assert(ok, err)
        assert.are.same({ "a-ours.txt", "a-theirs.txt", "a.txt", "b.bin", "c.lnk", "f.txt" }, items)
        assert.are.equal("a.txt", merge.current().path)
        assert.are.equal("both", merge.current().deleted)
    end)

    it("opens a file with no markers left as it is, and stages it on a settle", function()
        local root = conflict_repo_two()
        write(root .. "/f.txt", "a\nBOTH\nc\n")
        vim.cmd.edit(root .. "/g.txt")
        local s = open_at(root, "f.txt")
        assert.are.equal(0, s.total)
        assert.is_nil(s.whole)
        assert.are.same(
            { "a", "BOTH", "c" },
            vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        )
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        assert.are.same({ "f.txt", "g.txt" }, require("differ.git").conflicted(root))
        assert.is_true(merge.settle())
        assert.are.same({ "g.txt" }, require("differ.git").conflicted(root))
        assert.are.equal("M  f.txt", status(root, "f.txt"))
    end)

    ---@param root string
    ---@return string[]
    local function unmerged(root)
        return vim.split(vim.trim(git_ok(root, "diff", "--name-only", "--diff-filter=U")), "\n")
    end

    it("stages a file that arrived with no markers when ]f steps past it", function()
        local root = conflict_repo_two()
        write(root .. "/f.txt", "a\nBOTH\nc\n")
        vim.cmd.edit(root .. "/g.txt")
        local s = open_at(root, "f.txt")
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("g.txt", merge.current().path)
        assert.are.same({}, _G.notifs)
        assert.are.same({ "g.txt" }, unmerged(root))
        assert.are.equal("M  f.txt", status(root, "f.txt"))
    end)

    it("names a file that arrived with no markers on open and in the winbar", function()
        local root = conflict_repo_two()
        write(root .. "/f.txt", "a\nBOTH\nc\n")
        vim.cmd.edit(root .. "/g.txt")
        _G.notifs = {}
        local s = open_at(root, "f.txt")
        assert.are.equal(
            "differ: f.txt has no conflicts left (rerere or a change outside differ): "
                .. "check it, then ]f to stage",
            _G.notifs[#_G.notifs].msg
        )
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · resolved before opening · ]f to stage · 2 files left",
            plain(merge.winbar())
        )
    end)

    it("doesn't count a file that arrived with no markers in the continue picker", function()
        local root = conflict_repo_two()
        write(root .. "/f.txt", "a\nBOTH\nc\n")
        vim.cmd.edit(root .. "/g.txt")
        local s = open_at(root, "f.txt")
        local select = vim.ui.select
        local prompt
        vim.ui.select = function(_, opts)
            prompt = opts.prompt
        end
        fire(s.result_buf, "differ: continue, skip or abort the operation")
        vim.ui.select = select
        assert.are.equal("1 conflicted file left", prompt)
    end)

    it("stages a file that arrived with no markers on :Differ continue", function()
        local root = conflict_repo_two()
        git_ok(root, "add", "g.txt")
        write(root .. "/f.txt", "a\nBOTH\nc\n")
        vim.cmd.edit(root .. "/f.txt")
        open_at(root, "f.txt")
        local select = vim.ui.select
        vim.ui.select = function(items, _, on_choice)
            on_choice(items[1])
        end
        require("differ.command").dispatch({ "continue" })
        vim.ui.select = select
        assert.is_true(vim.wait(5000, function()
            return not require("differ.merge.continue").running() and not merge.current()
        end))
        assert.is_nil(require("differ.git").operation(root))
        assert.is_nil(merge.current())
        assert.are.same({}, require("differ.git").conflicted(root))
        assert.are.equal("BOTH", vim.trim(git_ok(root, "show", "HEAD:f.txt"):match("\n(.-)\n")))
    end)

    it("resolves a file that arrived with no markers on a settle, with no operation", function()
        local root = operation_repo("stash")
        write(root .. "/f.txt", "a\nBOTH\nc\n")
        vim.cmd.edit(root .. "/f.txt")
        open_at(root, "f.txt")
        _G.notifs = {}
        require("differ.command").dispatch({ "continue" })
        assert.are.equal("differ: conflicts resolved", _G.notifs[#_G.notifs].msg)
        assert.are.same({}, require("differ.git").conflicted(root))
    end)

    -- run `fn` with model.build refusing `relpath`, the way it refuses a path with no stages
    local function unbuildable(relpath, fn)
        local model = require("differ.merge.model")
        local build = model.build
        model.build = function(root, path, head)
            if path == relpath then
                return nil, path .. " has no conflict stages"
            end
            return build(root, path, head)
        end
        local ok, err = pcall(fn)
        model.build = build
        assert(ok, err)
    end

    it("steps over a file that won't build onto the next, warning", function()
        local root = conflict_repo_mixed()
        vim.cmd.edit(root .. "/clean.txt")
        local s = open_at(root, "f.txt")
        _G.notifs = {}
        unbuildable("a-ours.txt", function()
            fire(s.result_buf, "differ: next conflicted file")
        end)
        assert.are.equal("a-theirs.txt", merge.current().path)
        local msgs = vim.tbl_map(function(n)
            return n.msg
        end, _G.notifs)
        assert.is_true(vim.tbl_contains(msgs, "differ: a-ours.txt has no conflict stages"))
    end)

    it(
        "opens the first conflicted file that builds after an operation, warning for the rest",
        function()
            local root = conflict_repo_two()
            _G.notifs = {}
            unbuildable("f.txt", function()
                merge.after_operation(root)
            end)
            assert.are.equal("g.txt", merge.current().path)
            assert.are.equal("differ: f.txt has no conflict stages", _G.notifs[1].msg)
        end
    )

    it("steps onto a file that isn't in the working tree", function()
        local root = conflict_repo_mixed()
        vim.fn.delete(root .. "/a-ours.txt")
        vim.cmd.edit(root .. "/clean.txt")
        local s = open_at(root, "f.txt")
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("a-ours.txt", merge.current().path)
        assert.is_true(merge.current().gone)
    end)

    it("stays put on ]f, saying why, when no other file builds", function()
        local root = conflict_repo_two()
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "f.txt")
        _G.notifs = {}
        unbuildable("g.txt", function()
            fire(s.result_buf, "differ: next conflicted file")
        end)
        assert.are.equal(s, merge.current())
        assert.are.equal("differ: g.txt has no conflict stages", _G.notifs[1].msg)
    end)
end)

describe(":Differ mergetool on a text file missing from the worktree", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    -- f.txt conflicted and deleted from disk, with g.txt still conflicted so the session
    -- outlives a take
    local function gone_repo()
        local root = conflict_repo_two()
        vim.fn.delete(root .. "/f.txt")
        vim.cmd.edit(root .. "/g.txt")
        return root
    end

    local function lines_of(buf)
        return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end

    local function pane(s, side)
        for _, inp in ipairs(s.inputs) do
            if inp.side == side then
                return vim.api.nvim_win_get_buf(inp.win)
            end
        end
    end

    local function stage0(root, path)
        return git_ok(root, "ls-files", "-s", "--", path):match("^%d+ %x+ (%d)")
    end

    it("opens with each side's text and a result notice naming the keys", function()
        local root = gone_repo()
        local s = open_at(root, "f.txt")
        assert.is_true(s.gone)
        assert.are.same({ "a", "OURS", "c" }, lines_of(pane(s, "ours")))
        assert.are.same({ "a", "THEIRS", "c" }, lines_of(pane(s, "theirs")))
        assert.are.equal(
            "not in the working tree: take a side, both for conflict markers, none to delete",
            notice(s.result_buf)
        )
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · not in the working tree · not staged · 2 files left",
            plain(merge.winbar())
        )
        local txt = help_text(s)
        assert.matches("write it with conflict markers", txt)
        assert.matches("delete the file", txt)
    end)

    -- ours is HEAD's content, so taking it stages no change
    local takes = {
        { "ours", "OURS", "" },
        { "theirs", "THEIRS", "M  f.txt" },
        { "base", "b", "M  f.txt" },
    }
    for _, case in ipairs(takes) do
        local side, line, xy = case[1], case[2], case[3]
        it("take " .. side .. " restores that stage and stages it", function()
            local root = gone_repo()
            local s = open_at(root, "f.txt")
            fire(s.result_buf, "differ: take " .. side)
            assert.are.same({ "a", line, "c" }, vim.fn.readfile(root .. "/f.txt"))
            assert.are.equal("0", stage0(root, "f.txt"))
            assert.are.equal(xy, status(root, "f.txt"))
            assert.is_true(s.resolved)
            assert.are.same({ "g.txt" }, require("differ.git").conflicted(root))
        end)
    end

    it("take both writes the markers back and reopens it as a marker conflict", function()
        local root = gone_repo()
        local s = open_at(root, "f.txt")
        fire(s.result_buf, "differ: take both")
        local reopened = merge.current()
        assert.are_not.equal(s, reopened)
        assert.is_nil(reopened.gone)
        assert.are.equal("f.txt", reopened.path)
        assert.are.equal(1, reopened.total)
        assert.is_true(has_marker(reopened.result_buf))
        assert.are.equal("", vim.bo[reopened.result_buf].buftype)
        assert.matches("/f%.txt$", vim.api.nvim_buf_get_name(reopened.result_buf))
        assert.are.same({ "f.txt", "g.txt" }, require("differ.git").conflicted(root))
    end)

    it("take none deletes it once confirmed", function()
        local root = gone_repo()
        local s = open_at(root, "f.txt")
        local prompt = confirming(1, function()
            fire(s.result_buf, "differ: drop the conflict")
        end)
        assert.are.equal("Delete f.txt?", prompt)
        assert.are.equal("D  f.txt", status(root, "f.txt"))
        assert.is_true(s.removed)
        assert.are.equal("f.txt deletion staged", notice(s.result_buf))
    end)

    it("refuses take base on a file added by both", function()
        local root = conflict_repo_add_add()
        vim.fn.delete(root .. "/f.txt")
        vim.cmd.edit(root .. "/seed.txt")
        local s = open_at(root, "f.txt")
        _G.notifs = {}
        fire(s.result_buf, "differ: take base")
        assert.are.equal(
            "differ: f.txt was added by both: no base version to take",
            _G.notifs[1].msg
        )
        assert.is_false(s.resolved)
        assert.are.same({ "f.txt" }, require("differ.git").conflicted(root))
    end)

    it("keeps a modify/delete file by restoring the surviving side", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.fn.delete(root .. "/a.txt")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        assert.are.same({ "OURS" }, lines_of(pane(s, "ours")))
        assert.are.equal(
            "not in the working tree: take ours to keep it or theirs to delete it",
            notice(s.result_buf)
        )
        fire(s.result_buf, "differ: take ours")
        assert.are.same({ "OURS" }, vim.fn.readfile(root .. "/a.txt"))
        assert.are.equal("0", stage0(root, "a.txt"))
        assert.are.equal("", status(root, "a.txt"))
    end)

    it("deletes a modify/delete file once confirmed", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        vim.fn.delete(root .. "/a.txt")
        vim.cmd.edit(root .. "/f.txt")
        local s = open_at(root, "a.txt")
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.are.equal("D  a.txt", status(root, "a.txt"))
    end)
end)

describe(":Differ mergetool with no operation", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    -- a stash pop over a conflicting commit. `files` maps a path to its { base, ours, stash }
    -- contents, false where that side has no file
    ---@param files table<string, (string|false)[]>
    local stash_repo = fixture.cached(function(files)
        local root = vim.fn.tempname()
        local function put(side)
            for path, sides in pairs(files) do
                if sides[side] then
                    write(root .. "/" .. path, sides[side])
                else
                    vim.fn.delete(root .. "/" .. path)
                end
            end
        end
        vim.fn.mkdir(root, "p")
        git_ok(root, "init", "-q")
        put(1)
        git_ok(root, "add", "-A")
        git_ok(root, "commit", "-q", "-m", "base")
        git_ok(root, "checkout", "-q", "-b", "upstream")
        put(2)
        git_ok(root, "add", "-A")
        git_ok(root, "commit", "-q", "-m", "ours")
        git_ok(root, "checkout", "-q", "-")
        put(3)
        git_ok(root, "stash", "-q")
        git_ok(root, "checkout", "-q", "upstream")
        git(root, "stash", "pop")
        return root
    end)

    -- the two-letter porcelain status, untrimmed so " M" and "M " differ
    local function xy(root, path)
        return git_ok(root, "status", "--porcelain", "--", path):sub(1, 2)
    end

    local function open_at(root, relpath)
        vim.cmd.edit(root .. "/" .. relpath)
        merge.open({ path = root .. "/" .. relpath })
        return assert(merge.current())
    end

    local function conflicted(root, path)
        return vim.tbl_contains(require("differ.git").conflicted(root), path)
    end

    -- the stash pop's f.txt deleted from disk: ours is THEIRS, theirs is STASHED
    local function open_gone(root)
        vim.fn.delete(root .. "/f.txt")
        vim.cmd.edit(root .. "/g.txt")
        merge.open({ path = root .. "/f.txt" })
        return assert(merge.current())
    end

    for _, case in ipairs({ { "theirs", "STASHED" }, { "base", "b" } }) do
        local side, line = case[1], case[2]
        it("leaves take " .. side .. " of a file missing from disk in the worktree", function()
            local root = stash_repo_two()
            local s = open_gone(root)
            fire(s.result_buf, "differ: take " .. side)
            assert.are.same({ "a", line, "c" }, vim.fn.readfile(root .. "/f.txt"))
            assert.are.equal(" M", xy(root, "f.txt"))
            assert.is_false(conflicted(root, "f.txt"))
        end)
    end

    it("leaves deleting a file missing from disk as an unstaged deletion", function()
        local root = stash_repo_two()
        local s = open_gone(root)
        confirming(1, function()
            fire(s.result_buf, "differ: drop the conflict")
        end)
        assert.are.equal(0, vim.fn.filereadable(root .. "/f.txt"))
        assert.are.equal(" D", xy(root, "f.txt"))
        assert.is_false(conflicted(root, "f.txt"))
    end)

    it("leaves a settled resolution unstaged, and a later write and settle too", function()
        local root = stash_repo_two()
        local s = open_at(root, "f.txt")
        assert.is_nil(s.operation)
        fire(s.result_buf, "differ: take theirs")
        vim.api.nvim_set_current_win(s.result_win)
        vim.cmd("silent write")
        assert.is_true(conflicted(root, "f.txt"))
        assert.is_true(merge.settle())
        assert.are.equal(" M", xy(root, "f.txt"))
        assert.is_false(conflicted(root, "f.txt"))
        assert.is_true(s.resolved)
        vim.api.nvim_buf_set_lines(s.result_buf, 0, 1, false, { "edited" })
        vim.cmd("silent write")
        assert.is_true(merge.settle())
        assert.are.equal(" M", xy(root, "f.txt"))
        assert.are.equal("edited", vim.fn.readfile(root .. "/f.txt")[1])
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("g.txt", merge.current().path)
    end)

    it("shows the files left and says resolved in the winbar", function()
        local root = stash_repo_two()
        local s = open_at(root, "f.txt")
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · conflict 1/1 · 2 files left",
            plain(merge.winbar())
        )
        fire(s.result_buf, "differ: take theirs")
        assert.are.equal(
            "RESULT · file 1/2 · all resolved · ]f to mark resolved · 2 files left",
            plain(merge.winbar())
        )
        merge.settle()
        assert.is_truthy(merge.winbar():find("%#differMergeStaged#resolved%*", 1, true))
        assert.are.equal("RESULT · file 1/2 · resolved · 1 file left", plain(merge.winbar()))
        fire(s.result_buf, "differ: next conflicted file")
        local g = merge.current()
        vim.g.statusline_winid = g.result_win
        assert.are.equal("RESULT · file 2/2 · conflict 1/1 · 1 file left", plain(merge.winbar()))
        fire(g.result_buf, "differ: take theirs")
        merge.settle()
        assert.are.equal(
            "RESULT · file 2/2 · resolved · all conflicts resolved",
            plain(merge.winbar())
        )
    end)

    it("says ]f marks resolved for a file that arrived with no markers", function()
        local root = stash_repo_two()
        write(root .. "/f.txt", "a\nSTASH\nc\n")
        vim.cmd.edit(root .. "/g.txt")
        _G.notifs = {}
        local s = open_at(root, "f.txt")
        assert.are.equal(
            "differ: f.txt has no conflicts left (rerere or a change outside differ): "
                .. "check it, then ]f to mark resolved",
            _G.notifs[#_G.notifs].msg
        )
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · resolved before opening · ]f to mark resolved · 2 files left",
            plain(merge.winbar())
        )
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("g.txt", merge.current().path)
        assert.are.same({}, _G.notifs)
        assert.is_false(conflicted(root, "f.txt"))
    end)

    it("says not resolved for a settled result a declined marker holds", function()
        local root = stash_repo_two()
        local s = open_at(root, "f.txt")
        local lines = vim.tbl_filter(function(l)
            return not l:match("^<<<<<<<") and not l:match("^>>>>>>>")
        end, vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false))
        vim.api.nvim_buf_set_lines(s.result_buf, 0, -1, false, lines)
        _G.notifs = {}
        local prompt = confirming(2, function()
            merge.settle()
        end)
        assert.are.equal("Line 3 looks like a conflict marker. Keep it as content?", prompt)
        assert.matches("incomplete conflict at line 3; not resolved", _G.notifs[1].msg)
        assert.is_true(conflicted(root, "f.txt"))
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · incomplete conflict at line 3 · not resolved · 2 files left",
            plain(merge.winbar())
        )
    end)

    it("says not resolved for an untaken binary", function()
        local root = stash_repo({
            ["a.bin"] = { "base\0", "ours\0", "stash\0" },
            ["f.txt"] = { "a\n", "b\n", "c\n" },
        })
        local s = open_at(root, "a.bin")
        vim.g.statusline_winid = s.result_win
        assert.are.equal(
            "RESULT · file 1/2 · binary · not resolved · 2 files left",
            plain(merge.winbar())
        )
        fire(s.result_buf, "differ: take theirs")
        assert.are.equal("RESULT · file 1/2 · resolved · 1 file left", plain(merge.winbar()))
    end)

    it("still stages a settled resolution mid-merge", function()
        local root = operation_repo("merge")
        local s = open_at(root, "f.txt")
        fire(s.result_buf, "differ: take theirs")
        merge.settle()
        assert.are.equal("M ", xy(root, "f.txt"))
    end)

    it("leaves a binary take unstaged", function()
        local root = stash_repo({
            ["a.bin"] = { "base\0", "ours\0", "stash\0" },
            ["f.txt"] = { "a\n", "a\n", "a\n" },
        })
        local s = open_at(root, "a.bin")
        assert.are.equal("binary", s.whole)
        fire(s.result_buf, "differ: take theirs")
        assert.are.equal(" M", xy(root, "a.bin"))
        assert.is_false(conflicted(root, "a.bin"))
        assert.are.equal("took theirs", notice(s.result_buf))
    end)

    it("leaves a delete unstaged", function()
        local root = stash_repo({ ["a.txt"] = { "a\n", "OURS\n", false } })
        local s = open_at(root, "a.txt")
        assert.are.equal("theirs", s.deleted)
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.are.equal(" D", xy(root, "a.txt"))
        assert.is_false(conflicted(root, "a.txt"))
        assert.are.equal("a.txt deleted", notice(s.result_buf))
    end)

    it("leaves a kept file HEAD deleted untracked", function()
        local root = stash_repo({ ["a.txt"] = { "a\n", false, "STASH\n" } })
        local s = open_at(root, "a.txt")
        assert.are.equal("ours", s.deleted)
        fire(s.result_buf, "differ: take theirs")
        assert.are.equal("??", xy(root, "a.txt"))
        assert.is_false(conflicted(root, "a.txt"))
        assert.are.equal("STASH", vim.fn.readfile(root .. "/a.txt")[1])
    end)
end)

describe(":Differ mergetool under an auto-save", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
        pcall(vim.api.nvim_del_augroup_by_name, "differ.test.autosave")
    end)

    -- an auto-save in the ticket's shape. `nested`, or its write fires no BufWritePost
    local function autosave(buf)
        local aug = vim.api.nvim_create_augroup("differ.test.autosave", { clear = true })
        vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave" }, {
            group = aug,
            buffer = buf,
            nested = true,
            callback = function(ev)
                vim.api.nvim_buf_call(ev.buf, function()
                    vim.cmd("silent! write")
                end)
            end,
        })
    end

    -- delete the result's first line matching `pattern`, or replace it with `text`, then fire
    -- the TextChanged the edit would
    local function edit(s, pattern, text)
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        local i = assert(vim.iter(ipairs(lines)):find(function(_, l)
            return l:match(pattern) ~= nil
        end))
        vim.api.nvim_buf_set_lines(s.result_buf, i - 1, i, false, text and { text } or {})
        vim.api.nvim_exec_autocmds("TextChanged", { buffer = s.result_buf })
    end

    -- vim.fn.confirm answering `answers.choice`, counting the prompts in `answers.asked`
    local function answering(choice)
        local answers = { choice = choice, asked = 0 }
        local orig = vim.fn.confirm
        vim.fn.confirm = function()
            answers.asked = answers.asked + 1
            return answers.choice
        end
        answers.restore = function()
            vim.fn.confirm = orig
        end
        return answers
    end

    local function conflicted(root, path)
        return vim.tbl_contains(require("differ.git").conflicted(root), path)
    end

    local function xy(root, path)
        return git_ok(root, "status", "--porcelain", "--", path):sub(1, 2)
    end

    local function open_at(root, relpath)
        vim.cmd.edit(root .. "/" .. relpath)
        merge.open({ path = root .. "/" .. relpath })
        return assert(merge.current(), vim.inspect(_G.notifs))
    end

    -- the hand resolution: drop ours and every marker, then keep editing theirs
    local function resolve_by_hand(s)
        edit(s, "^<<<<<<<")
        edit(s, "^OURS$")
        edit(s, "^=======")
        edit(s, "^>>>>>>>")
        edit(s, "^THEIRS$", "THEIRS, edited")
    end

    it("stages a hand resolution mid-merge on ]f, not on an auto-save", function()
        local root = operation_repo("merge")
        local s = open_at(root, "f.txt")
        autosave(s.result_buf)
        _G.notifs = {}
        resolve_by_hand(s)
        assert.is_true(conflicted(root, "f.txt"))
        assert.is_false(s.resolved)
        assert.are.same({}, _G.notifs)
        fire(s.result_buf, "differ: next conflicted file")
        assert.are.equal("M ", xy(root, "f.txt"))
        assert.are.equal("a\nTHEIRS, edited\nc\n", git_ok(root, "show", ":f.txt"))
    end)

    it("resolves a hand resolution with no operation on ]f, not on an auto-save", function()
        local root = operation_repo("stash")
        local s = open_at(root, "f.txt")
        assert.is_nil(s.operation)
        autosave(s.result_buf)
        _G.notifs = {}
        edit(s, "^<<<<<<<")
        edit(s, "^THEIRS$")
        edit(s, "^=======")
        edit(s, "^>>>>>>>")
        edit(s, "^STASHED$", "STASHED, edited")
        assert.is_true(conflicted(root, "f.txt"))
        assert.is_false(s.resolved)
        assert.are.same({}, _G.notifs)
        fire(s.result_buf, "differ: next conflicted file")
        assert.is_false(conflicted(root, "f.txt"))
        assert.are.equal(" M", xy(root, "f.txt"))
        assert.are.equal("STASHED, edited", vim.fn.readfile(root .. "/f.txt")[2])
    end)

    it("asks about a marker-shaped line once on ]f, not on each auto-save", function()
        local root = operation_repo("merge")
        local s = open_at(root, "f.txt")
        autosave(s.result_buf)
        local answers = answering(2)
        local ok, err = pcall(function()
            edit(s, "^<<<<<<<")
            edit(s, "^OURS$")
            edit(s, "^>>>>>>>") -- only ======= left
            edit(s, "^THEIRS$", "THEIRS, edited")
            edit(s, "^c$", "c, edited")
            assert.are.equal(0, answers.asked)
            answers.choice = 1
            fire(s.result_buf, "differ: next conflicted file")
        end)
        answers.restore()
        assert(ok, err)
        assert.are.equal(1, answers.asked)
        assert.are.equal("M ", xy(root, "f.txt"))
    end)

    it("leaves a hand resolution conflicted on :Differ close, saying so", function()
        local root = operation_repo("merge")
        local s = open_at(root, "f.txt")
        autosave(s.result_buf)
        resolve_by_hand(s)
        _G.notifs = {}
        require("differ.command").dispatch({ "close" })
        assert.is_nil(merge.current())
        assert.are.equal(
            "differ: f.txt left unstaged: reopen it in the merge tool to stage",
            _G.notifs[#_G.notifs].msg
        )
        assert.is_true(conflicted(root, "f.txt"))
        assert.are.equal("THEIRS, edited", vim.fn.readfile(root .. "/f.txt")[2])
    end)

    it("holds a conflict whose <<<<<<< went first by its other markers, unasked", function()
        local root = operation_repo("merge")
        local s = open_at(root, "f.txt")
        local answers = answering(1)
        local ok, err = pcall(function()
            edit(s, "^<<<<<<<")
            vim.api.nvim_set_current_win(s.result_win)
            vim.cmd("silent write")
        end)
        answers.restore()
        assert(ok, err)
        local lines = vim.api.nvim_buf_get_lines(s.result_buf, 0, -1, false)
        assert.are.equal(2, #s.orphans)
        assert.are.same(
            { "=======", ">>>>>>> feature" },
            { lines[s.orphans[1]], lines[s.orphans[2]] }
        )
        assert.are.equal(0, answers.asked)
        assert.is_true(conflicted(root, "f.txt"))
    end)
end)

describe(":Differ mergetool navigate-away", function()
    after_each(function()
        if merge.current() then
            merge.close()
        end
    end)

    -- open the merge tool on `relpath` from `elsewhere.txt`'s tab
    local function open_from_elsewhere(root, relpath)
        write(root .. "/elsewhere.txt", "x\n")
        vim.cmd.edit(root .. "/elsewhere.txt")
        local origin = vim.api.nvim_get_current_tabpage()
        local ntabs = #vim.api.nvim_list_tabpages()
        local s = open_at(root, relpath)
        assert.are_not.equal(origin, vim.api.nvim_get_current_tabpage())
        return s, origin, ntabs
    end

    -- :edit `name` in `win`, then wait for the session to end
    local function edit_in(win, path)
        vim.api.nvim_set_current_win(win)
        vim.cmd.edit(path)
        vim.wait(500, function()
            return merge.current() == nil
        end)
    end

    local function assert_carried_out(origin, ntabs, name)
        assert.is_nil(merge.current())
        assert.are.equal(ntabs, #vim.api.nvim_list_tabpages())
        assert.are.equal(origin, vim.api.nvim_get_current_tabpage())
        assert.are.equal(name, vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t"))
        assert_undressed()
    end

    it("carries the file out when navigated into the result window", function()
        local root = conflict_repo()
        local s, origin, ntabs = open_from_elsewhere(root, "f.txt")
        write(root .. "/other.txt", "y\n")
        edit_in(s.result_win, root .. "/other.txt")
        assert_carried_out(origin, ntabs, "other.txt")
    end)

    it("carries the file out when navigated into an input pane", function()
        local root = conflict_repo()
        local s, origin, ntabs = open_from_elsewhere(root, "f.txt")
        write(root .. "/other.txt", "y\n")
        edit_in(s.inputs[1].win, root .. "/other.txt")
        assert_carried_out(origin, ntabs, "other.txt")
    end)

    it("warns and keeps the buffer hidden when the result has unsaved edits", function()
        local root = conflict_repo()
        local s, origin, ntabs = open_from_elsewhere(root, "f.txt")
        local result = s.result_buf
        vim.api.nvim_buf_set_lines(result, 0, 1, false, { "edited" })
        write(root .. "/other.txt", "y\n")
        _G.notifs = {}
        edit_in(s.result_win, root .. "/other.txt")
        assert_carried_out(origin, ntabs, "other.txt")
        assert.are.equal("differ: f.txt has unsaved merge edits", _G.notifs[#_G.notifs].msg)
        assert.are.equal(vim.log.levels.WARN, _G.notifs[#_G.notifs].level)
        assert.is_true(vim.api.nvim_buf_is_loaded(result))
        assert.is_true(vim.bo[result].modified)
        assert.are.same({}, vim.fn.win_findbuf(result))
        vim.api.nvim_buf_delete(result, { force = true })
    end)

    for _, case in ipairs({
        { "a :q on the result window", "quit" },
        { "a :tabclose", "tabclose" },
    }) do
        it("says nothing of unsaved edits on " .. case[1], function()
            local root = conflict_repo()
            local s = open_from_elsewhere(root, "f.txt")
            local result = s.result_buf
            vim.api.nvim_buf_set_lines(result, 0, 1, false, { "edited" })
            _G.notifs = {}
            vim.api.nvim_set_current_win(s.result_win)
            vim.cmd(case[2])
            vim.wait(500, function()
                return merge.current() == nil
            end)
            assert.is_nil(merge.current())
            for _, n in ipairs(_G.notifs) do
                assert.is_nil(n.msg:find("unsaved merge edits", 1, true))
            end
            vim.api.nvim_buf_delete(result, { force = true })
        end)
    end

    it("says nothing of unsaved edits on a file step", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        local s = open_from_elsewhere(root, "f.txt")
        vim.api.nvim_buf_set_lines(s.result_buf, 0, 1, false, { "edited" })
        _G.notifs = {}
        fire(s.result_buf, "differ: next conflicted file")
        vim.wait(50)
        assert.are.equal("a.txt", merge.current().path)
        for _, n in ipairs(_G.notifs) do
            assert.is_nil(n.msg:find("unsaved merge edits", 1, true))
        end
    end)

    it("carries the file out of the result window after a delete", function()
        local root = conflict_repo_modify_delete({ "f.txt" })
        local s, origin, ntabs = open_from_elsewhere(root, "a.txt")
        confirming(1, function()
            fire(s.result_buf, "differ: take theirs")
        end)
        assert.are.equal("a.txt deletion staged", notice(s.result_buf))
        write(root .. "/other.txt", "y\n")
        edit_in(s.result_win, root .. "/other.txt")
        assert_carried_out(origin, ntabs, "other.txt")
    end)
end)
