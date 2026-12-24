-- a git read that fails is reported or refused, never taken as an empty answer
local git_src = require("differ.git")
local exec = require("differ.git.exec")
local content = require("differ.git.content")
local helpers = require("test.nvim.git.helpers")
local git = helpers.git
local write = helpers.write
local fresh_repo = helpers.fresh_repo
local failing_git = helpers.failing_git

-- a repo with no commits, its first file staged
local function no_commits_repo()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    git(root, "init", "-q")
    write(root .. "/a.txt", "one\ntwo\n")
    git(root, "add", "a.txt")
    return root
end

-- run `fn` with `root` moved away, putting it back after
local function moved_away(root, fn)
    local gone = root .. ".gone"
    assert(vim.uv.fs_rename(root, gone))
    local ok, err = pcall(fn)
    assert(vim.uv.fs_rename(gone, root))
    assert(ok, err)
end

local function entry_for(root, path)
    for _, sec in ipairs(git_src.status_sections(root)) do
        for _, e in ipairs(sec.entries) do
            if e.path == path then
                return e
            end
        end
    end
end

describe("exec.git_or_empty", function()
    it("returns stdout, or empty when git fails", function()
        local root = fresh_repo()
        assert.are.equal("a.lua\n", exec.git_or_empty({ "ls-files" }, root, "spec"))
        assert.are.equal("", exec.git_or_empty({ "rev-parse", "nope" }, root, "spec"))
    end)

    it("needs a why", function()
        local root = fresh_repo()
        local ok, err = pcall(exec.git_or_empty, { "ls-files" }, root, "")
        assert.is_false(ok)
        assert.is_truthy(tostring(err):find("git_or_empty needs a why", 1, true))
    end)
end)

describe("exec.git_succeeds", function()
    it("answers with git's exit code", function()
        local root = fresh_repo()
        assert.is_true(exec.git_succeeds({ "rev-parse", "--verify", "--quiet", "HEAD" }, root))
        assert.is_false(exec.git_succeeds({ "rev-parse", "--verify", "--quiet", "nope" }, root))
    end)

    it("fails on any other exit", function()
        local root = fresh_repo()
        local gone = root .. ".gone"
        assert(vim.uv.fs_rename(root, gone))
        vim.fn.mkdir(root, "p")
        local ok, err = exec.git_succeeds({ "rev-parse", "--verify", "--quiet", "HEAD" }, root)
        vim.fn.delete(root, "d")
        assert(vim.uv.fs_rename(gone, root))
        assert.is_nil(ok)
        assert.is_truthy(err:find("not a git repository", 1, true))
    end)
end)

describe("failed reads", function()
    it("lists a repo with no commits without an error", function()
        local root = no_commits_repo()
        write(root .. "/b.txt", "new\n")
        _G.notifs = {}
        local sections, err = git_src.status_sections(root)
        assert.is_nil(err)
        local listed = {}
        for _, sec in ipairs(sections) do
            for _, e in ipairs(sec.entries) do
                listed[#listed + 1] = e.path
            end
        end
        table.sort(listed)
        assert.are.same({ "a.txt", "b.txt" }, listed)
        assert.are.same({}, _G.notifs)
    end)

    it("discards an untracked file in a repo with no commits", function()
        local root = no_commits_repo()
        write(root .. "/b.txt", "new\n")
        local keys = require("differ.ui.help").keys("panel")
        assert.is_true(git_src.discard(keys, root, entry_for(root, "b.txt")))
        assert.is_nil(vim.uv.fs_stat(root .. "/b.txt"))
    end)

    it("refuses a discard when it can't tell whether the path is a submodule", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "edited\n")
        local entry = entry_for(root, "a.lua")
        _G.notifs = {}
        local keys = require("differ.ui.help").keys("panel")
        local raw = function(args)
            return vim.tbl_contains(args, "--raw")
        end
        failing_git(raw, "fatal: stub", function()
            assert.is_false(git_src.discard(keys, root, entry))
        end)
        local msg = _G.notifs[#_G.notifs].msg
        assert.is_truthy(msg:find("couldn't tell whether a.lua is a submodule", 1, true))
        assert.are.equal("edited\n", helpers.worktree(root, "a.lua"))
    end)

    it("reports a conflict's stages it can't read", function()
        local root = fresh_repo()
        moved_away(root, function()
            local model, err = require("differ.merge.model").build(root, "a.lua", nil)
            assert.is_nil(model)
            assert.is_truthy(err:find("couldn't read a.lua's conflict stages", 1, true))
        end)
    end)

    it("keeps a row in the review walk while its status can't be read", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        vim.cmd.edit(root .. "/a.lua")
        local p = helpers.open_panel()
        local entry = entry_for(root, "a.lua")
        moved_away(root, function()
            p.review.accept(entry, false)
            assert.is_false(p.review.accepted(entry, false))
        end)
        p:close()
    end)

    it("reports the local changes it can't list", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        vim.cmd.edit(root .. "/a.lua")
        local p = helpers.open_panel()
        assert.are.same({ ["a.lua"] = true }, p.review.local_paths())
        _G.notifs = {}
        moved_away(root, function()
            assert.are.same({}, p.review.local_paths())
        end)
        local msg = _G.notifs[#_G.notifs].msg
        assert.is_truthy(msg:find("couldn't list the local changes", 1, true))
        p:close()
    end)

    it("reports commit details it can't read", function()
        local root = fresh_repo()
        _G.notifs = {}
        assert.is_nil(git_src.commit_details(root, "0123456789abcdef"))
        local last = _G.notifs[#_G.notifs]
        assert.is_truthy(last.msg:find("couldn't read 0123456's details", 1, true))
        assert.are.equal(vim.log.levels.ERROR, last.level)
    end)

    it("reads no branch in a repo with no commits, quietly", function()
        local root = no_commits_repo()
        _G.notifs = {}
        assert.is_nil(git_src.head_branch(root))
        assert.are.same({}, _G.notifs)
    end)

    it("reports a take whose conflict stages it can't read", function()
        local root = fresh_repo()
        _G.notifs = {}
        moved_away(root, function()
            require("differ.merge.whole").take({ root = root, path = "a.lua" }, "ours")
        end)
        local msg = _G.notifs[#_G.notifs].msg
        assert.is_truthy(
            msg:find("take ours failed: couldn't read a.lua's conflict stages", 1, true)
        )
    end)

    it("counts staged content it can't read as unheld", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        git(root, "add", "a.lua")
        local whole_file = require("differ.git.staging.whole_file")
        local ctx = { root = root }
        local entry = entry_for(root, "a.lua")
        assert.is_false(whole_file.live_mode_hidden(ctx, entry))
        assert.is_false(whole_file.unheld_entry(ctx, entry))
        moved_away(root, function()
            assert.is_true(whole_file.live_mode_hidden(ctx, entry))
            assert.is_true(whole_file.unheld_entry(ctx, entry))
        end)
    end)

    it("moves the view off a discarded file onto a row it can't read", function()
        local root = vim.fn.tempname()
        vim.fn.mkdir(root, "p")
        git(root, "init", "-q")
        write(root .. "/staged.txt", "one\n")
        local sub = root .. "/sub"
        vim.fn.mkdir(sub, "p")
        git(sub, "init", "-q")
        git(sub, "commit", "-q", "--allow-empty", "-m", "one")
        git(root, "add", "staged.txt", "sub")
        write(root .. "/untracked.txt", "new\n")
        vim.cmd.edit(root .. "/staged.txt")
        git_src.panel({})
        local p = assert(require("differ.panel").current())
        vim.api.nvim_win_set_cursor(p.winid, { helpers.file_line(p, "untracked.txt"), 0 })
        p:select(true)
        assert.are.equal("untracked.txt", helpers.view_in_origin(p).model.path)
        local sub_raw = function(args)
            return vim.tbl_contains(args, "--raw") and args[#args] == "sub"
        end
        failing_git(sub_raw, "fatal: stub", function()
            helpers.confirming(1, function()
                p:discard()
            end)
            helpers.settle(p)
        end)
        assert.is_nil(vim.uv.fs_stat(root .. "/untracked.txt"))
        local v = helpers.view_in_origin(p)
        p:close()
        assert.are.equal("sub", v.model.path)
        assert.are.equal("Couldn't read sub's change: fatal: stub", v.model.notice)
    end)

    it("refuses whole-file staging when the index can't be read", function()
        local root = fresh_repo()
        git(root, "rm", "-q", "a.lua")
        local ctx = {
            root = root,
            keys = require("differ.ui.help").keys("diff"),
            refresh = function() end,
            retarget = function() end,
        }
        local entry = entry_for(root, "a.lua")
        local model = git_src.model({ old = content.HEAD, new = content.INDEX }, root, entry)
        local staging = require("differ.git.staging.frozen").for_index(ctx, entry, model, false)
        _G.notifs = {}
        moved_away(root, function()
            assert.is_false(staging.apply(model, nil, false))
        end)
        local msg = _G.notifs[#_G.notifs].msg
        assert.is_truthy(msg:find("couldn't read the index", 1, true))
    end)

    it("refuses a staged-file discard when its status can't be read", function()
        local root = fresh_repo()
        git(root, "rm", "-q", "a.lua")
        local ctx = {
            root = root,
            keys = require("differ.ui.help").keys("diff"),
            refresh = function() end,
            retarget = function() end,
        }
        local entry = entry_for(root, "a.lua")
        local model = git_src.model({ old = content.HEAD, new = content.INDEX }, root, entry)
        local staging = require("differ.git.staging.frozen").for_index(ctx, entry, model, false)
        assert.is_function(staging.revert)
        _G.notifs = {}
        moved_away(root, function()
            assert.is_false(staging.revert(model))
        end)
        local msg = _G.notifs[#_G.notifs].msg
        assert.is_truthy(msg:find("discard skipped: couldn't read a.lua's status", 1, true))
        assert.are.equal("", git(root, "ls-files", "a.lua"))
    end)

    it("refuses a discard when the status can't be read", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        local keys = require("differ.ui.help").keys("panel")
        local entry = entry_for(root, "a.lua")
        _G.notifs = {}
        moved_away(root, function()
            assert.is_false(git_src.discard(keys, root, entry))
        end)
        local msg = _G.notifs[#_G.notifs].msg
        assert.is_truthy(msg:find("discard skipped: couldn't read a.lua's status", 1, true))
        assert.are.equal("local x = 2\nreturn x\n", helpers.worktree(root, "a.lua"))
    end)

    it("keeps the view on its file when the change list can't be read", function()
        local root = helpers.partly_staged_repo()
        local p, v = helpers.open_panel()
        v:toggle_local()
        local shown = helpers.view_in_origin(p)
        assert.are.equal("LOCAL", shown.staging.badge)
        _G.notifs = {}
        moved_away(root, function()
            shown:toggle_local()
        end)
        local last = _G.notifs[#_G.notifs]
        local v2 = helpers.view_in_origin(p)
        p:close()
        assert.are.equal("a.lua", v2.model.path)
        assert.are.equal("LOCAL", v2.staging.badge)
        assert.is_truthy(last.msg:find("couldn't list changes: ", 1, true))
        assert.are.equal(vim.log.levels.ERROR, last.level)
    end)

    it("stays out of the commit preview when the change list can't be read", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "staged\n")
        git(root, "add", "a.lua")
        vim.cmd.edit(root .. "/a.lua")
        local p, v = helpers.open_panel()
        _G.notifs = {}
        moved_away(root, function()
            v:toggle_commit_preview()
        end)
        local last = _G.notifs[#_G.notifs]
        helpers.view_in_origin(p):toggle_commit_preview()
        local title = p.sections[1].title
        p:close()
        assert.is_truthy(last.msg:find("couldn't list changes: ", 1, true))
        assert.are.equal(vim.log.levels.ERROR, last.level)
        assert.are.equal("Staged changes", title)
    end)

    it("returns the err of a conflict listing it can't read", function()
        local root = fresh_repo()
        moved_away(root, function()
            local paths, err = git_src.conflicted(root)
            assert.is_nil(paths)
            assert.is_not_nil(err)
        end)
    end)

    it("opens no range-history file whose commit's parent it can't read", function()
        local root = fresh_repo()
        for _, text in ipairs({ "two\n", "three\n" }) do
            write(root .. "/a.lua", text)
            git(root, "commit", "-q", "-am", text)
        end
        vim.cmd.edit(root .. "/a.lua")
        git_src.range_history({ range = "HEAD~2..HEAD" })
        local h = require("differ.history").current()
        h:_set_expanded(2, true)
        h:render()
        _G.notifs = {}
        moved_away(root, function()
            h:_open_file(2, 1)
        end)
        local last = _G.notifs[#_G.notifs]
        h:close()
        assert.is_truthy(last.msg:find("couldn't read [%x]+'s parent: "))
        assert.are.equal(vim.log.levels.ERROR, last.level)
    end)

    it("returns the err of an untracked listing it can't read", function()
        local root = fresh_repo()
        moved_away(root, function()
            local paths, err = git_src.untracked(root)
            assert.are.same({}, paths)
            assert.is_not_nil(err)
        end)
    end)

    it("reports a range-history commit whose files it can't list", function()
        local root = fresh_repo()
        for _, text in ipairs({ "two\n", "three\n" }) do
            write(root .. "/a.lua", text)
            git(root, "commit", "-q", "-am", text)
        end
        vim.cmd.edit(root .. "/a.lua")
        git_src.range_history({ range = "HEAD~2..HEAD" })
        local h = require("differ.history").current()
        _G.notifs = {}
        moved_away(root, function()
            vim.api.nvim_win_set_cursor(h.winid, { h:_commit_line(2), 0 })
            h:toggle_fold()
        end)
        local last = _G.notifs[#_G.notifs]
        local expanded = h:_is_expanded(2)
        h:close()
        assert.is_true(expanded)
        assert.is_truthy(last.msg:find("couldn't list [%x]+'s files: "))
        assert.are.equal(vim.log.levels.ERROR, last.level)
    end)

    -- a `diff --raw` read with exactly these args after `diff --raw`
    local function raw_read(...)
        local want = { ... }
        return function(args)
            local at = vim.fn.index(args, "--raw")
            return at >= 0 and vim.deep_equal(vim.list_slice(args, at + 2), want)
        end
    end

    it("refuses S when the worktree's mode can't be read", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        vim.cmd.edit(root .. "/a.lua")
        local p, v = helpers.open_panel()
        _G.notifs = {}
        failing_git(raw_read("--", "a.lua"), "fatal: stub", function()
            v:stage_all()
        end)
        local last = _G.notifs[#_G.notifs]
        p:close()
        assert.are.equal(helpers.V1, helpers.indexed(root, "a.lua"))
        assert.are.equal("differ: couldn't read a.lua's mode: fatal: stub", last.msg)
        assert.are.equal(vim.log.levels.ERROR, last.level)
    end)

    it("refuses U when the index's mode can't be read", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        git(root, "add", "a.lua")
        vim.cmd.edit(root .. "/a.lua")
        local p, v = helpers.open_panel()
        _G.notifs = {}
        failing_git(raw_read("--cached", "--", "a.lua"), "fatal: stub", function()
            helpers.confirming(1, function()
                v:unstage_all()
            end)
        end)
        local last = _G.notifs[#_G.notifs]
        p:close()
        assert.are.equal("local x = 2\nreturn x\n", helpers.indexed(root, "a.lua"))
        assert.are.equal("differ: couldn't read a.lua's mode: fatal: stub", last.msg)
        assert.are.equal(vim.log.levels.ERROR, last.level)
    end)

    it("refuses X on a whole-file row it can't tell from a submodule", function()
        local root = fresh_repo()
        write(root .. "/a.bin", "\0one\n")
        git(root, "add", "a.bin")
        git(root, "commit", "-q", "-m", "bin")
        write(root .. "/a.bin", "\0two\n")
        vim.cmd.edit(root .. "/a.lua")
        local p, v
        failing_git(raw_read("HEAD", "--", "a.bin"), "fatal: stub", function()
            p, v = helpers.open_panel()
        end)
        _G.notifs = {}
        local prompt = helpers.confirming(1, function()
            v:revert_hunk()
        end)
        local last = _G.notifs[#_G.notifs]
        p:close()
        assert.are.equal("a.bin", v.model.path)
        assert.is_nil(prompt)
        assert.are.equal(
            "differ: couldn't tell whether a.bin is a submodule: fatal: stub",
            last.msg
        )
        assert.are.equal(vim.log.levels.WARN, last.level)
        local fd = assert(io.open(root .. "/a.bin", "rb"))
        assert.are.equal("\0two\n", fd:read("*a"))
        fd:close()
    end)

    it("reports a base branch it can't resolve", function()
        local root = fresh_repo()
        vim.cmd.edit(root .. "/a.lua")
        _G.notifs = {}
        local base
        failing_git(
            function(args)
                return vim.tbl_contains(args, "--verify")
            end,
            "fatal: stub",
            function()
                base = git_src.resolve_base()
            end
        )
        local last = _G.notifs[#_G.notifs]
        assert.is_nil(base)
        assert.are.equal("differ: couldn't resolve a base branch: fatal: stub", last.msg)
        assert.are.equal(vim.log.levels.ERROR, last.level)
    end)
end)

describe("content.read", function()
    it("reads a path absent at a rev as nil, with no error", function()
        local root = fresh_repo()
        write(root .. "/b.txt", "new\n")
        git(root, "add", "b.txt")
        local text, err = content.read(content.HEAD, root, "b.txt")
        assert.is_nil(text)
        assert.is_nil(err)
    end)

    it("reads HEAD in a repo with no commits as absent", function()
        local root = no_commits_repo()
        local text, err = content.read(content.HEAD, root, "a.txt")
        assert.is_nil(text)
        assert.is_nil(err)
    end)

    it("reads a path absent from the index as nil, with no error", function()
        local root = fresh_repo()
        write(root .. "/b.txt", "new\n")
        local text, err = content.read(content.INDEX, root, "b.txt")
        assert.is_nil(text)
        assert.is_nil(err)
    end)

    it("reads a gitlink in the index as absent", function()
        local root = fresh_repo()
        local sha = string.rep("1", 40) -- a submodule's commit, not in this repo
        git(root, "update-index", "--add", "--cacheinfo", "160000," .. sha .. ",sub")
        local text, err = content.read(content.INDEX, root, "sub")
        assert.is_nil(text)
        assert.is_nil(err)
    end)

    it("fails a read with git's error when the root moved away", function()
        local root = fresh_repo()
        moved_away(root, function()
            for _, ref in ipairs({ content.HEAD, content.INDEX }) do
                local text, err = content.read(ref, root, "a.lua")
                assert.is_nil(text)
                assert.is_truthy(err and err ~= "", ref.label)
            end
        end)
    end)

    it("fails an index read when the index is unreadable", function()
        local root = fresh_repo()
        local index = root .. "/.git/index"
        vim.fn.setfperm(index, "---------")
        local text, err = content.read(content.INDEX, root, "a.lua")
        vim.fn.setfperm(index, "rw-r--r--")
        assert.is_nil(text)
        assert.is_truthy(err:find("index", 1, true))
    end)

    it("fails a worktree read when the file is unreadable", function()
        local root = fresh_repo()
        local abs = root .. "/a.lua"
        vim.fn.setfperm(abs, "---------")
        local text, err = content.read(content.WORKTREE, root, "a.lua")
        vim.fn.setfperm(abs, "rw-r--r--")
        assert.is_nil(text)
        assert.is_truthy(err and err ~= "")
    end)

    it("leaves three_models empty when a side fails, and reads an absent side as empty", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        write(root .. "/b.txt", "new\n")
        git(root, "add", "b.txt")
        assert.is_not_nil((content.three_models(root, entry_for(root, "b.txt"))))
        local abs = root .. "/a.lua"
        vim.fn.setfperm(abs, "---------")
        local head_work = content.three_models(root, entry_for(root, "a.lua"))
        vim.fn.setfperm(abs, "rw-r--r--")
        assert.is_nil(head_work)
    end)
end)

describe("ops on a side that can't be read", function()
    local twelve = helpers.twelve

    -- run `fn` with `path` (a.lua by default) unreadable on disk, putting its
    -- permissions back after
    local function unreadable_file(root, fn, path)
        local abs = root .. "/" .. (path or "a.lua")
        vim.fn.setfperm(abs, "---------")
        local ok, err = pcall(fn)
        vim.fn.setfperm(abs, "rw-r--r--")
        assert(ok, err)
    end

    local function on_hunk(v, n)
        local col = v.columns[#v.columns]
        vim.api.nvim_set_current_win(col.winid)
        vim.api.nvim_win_set_cursor(col.winid, { helpers.hunk_line(v, n), 0 })
    end

    local function refused_on_worktree(last, path)
        local lead = ("differ: couldn't read %s in the worktree: "):format(path or "a.lua")
        assert.are.equal(lead, last.msg:sub(1, #lead))
        assert.are.equal(vim.log.levels.ERROR, last.level)
    end

    it("refuses s in HEAD<->worktree, naming the worktree", function()
        local root = helpers.partly_staged_repo()
        local p, v = helpers.open_panel()
        on_hunk(v, 3) -- 12x, the unstaged one
        _G.notifs = {}
        unreadable_file(root, function()
            v:stage_hunk()
        end)
        local last = _G.notifs[#_G.notifs]
        local shown = helpers.view_in_origin(p)
        p:close()
        refused_on_worktree(last)
        assert.are.equal(twelve({ "1x", [6] = "6x" }), helpers.indexed(root, "a.lua"))
        assert.are.equal("WORKTREE", shown.model.new_rev)
    end)

    it("counts U as dropping staged content when a side can't be read", function()
        local root = helpers.partly_staged_repo()
        local hides_staged = require("differ.git.staging.diff_view").hides_staged
        local ctx = { root = root }
        local entry = entry_for(root, "a.lua")
        assert.is_false(hides_staged(ctx, entry))
        unreadable_file(root, function()
            assert.is_true(hides_staged(ctx, entry))
        end)
    end)

    it("refuses X in the commit preview, writing nothing", function()
        local root = helpers.staged_then(twelve({ "1x", [12] = "12x" }))
        local p = helpers.open_panel()
        p.extra_keymaps[1].fn()
        local v = helpers.view_in_origin(p)
        on_hunk(v, 1)
        local opened = v.staging
        _G.notifs = {}
        unreadable_file(root, function()
            helpers.confirming(1, function()
                v:revert_hunk()
            end)
        end)
        local last = _G.notifs[#_G.notifs]
        local rev_after, staging_after = v.model.new_rev, v.staging
        p:close()
        refused_on_worktree(last)
        assert.are.equal(twelve({ "1x" }), helpers.indexed(root, "a.lua"))
        assert.are.equal(twelve({ "1x", [12] = "12x" }), helpers.worktree(root, "a.lua"))
        assert.are.equal("INDEX", rev_after)
        assert.are.equal(opened, staging_after)
    end)

    it("refuses u on lines in the commit preview, and counts the hunk as unheld", function()
        local root = helpers.staged_then(twelve({ "1x", [12] = "12x" }))
        local p = helpers.open_panel()
        p.extra_keymaps[1].fn()
        local v = helpers.view_in_origin(p)
        local selection = require("differ.model.stage").hunk_selection(v.model.hunks[1])
        assert.is_false(v.staging.unheld(v.model, 1))
        _G.notifs = {}
        local ok, unheld
        unreadable_file(root, function()
            unheld = v.staging.unheld(v.model, 1)
            ok = v.staging.apply_lines(v.model, selection, true)
        end)
        local last = _G.notifs[#_G.notifs]
        local rev_after = v.model.new_rev
        p:close()
        assert.is_true(unheld)
        assert.is_false(ok)
        refused_on_worktree(last)
        assert.are.equal(twelve({ "1x" }), helpers.indexed(root, "a.lua"))
        assert.are.equal("INDEX", rev_after)
    end)

    -- 1x staged and then put back to 1 in the worktree: the local hunk undoing it is `!`
    it("refuses u on a ! hunk in the local view, writing nothing", function()
        local root = helpers.staged_then(twelve({ [12] = "12x" }))
        local p, v = helpers.open_panel()
        v:toggle_local()
        on_hunk(v, 1)
        assert.are.same({ 1 }, v.staging.hidden_in)
        local opened = v.staging
        _G.notifs = {}
        unreadable_file(root, function()
            helpers.confirming(1, function()
                v:unstage_hunk()
            end)
        end)
        local last = _G.notifs[#_G.notifs]
        local rev_after, staging_after = v.model.old_rev, v.staging
        p:close()
        refused_on_worktree(last)
        assert.are.equal(twelve({ "1x" }), helpers.indexed(root, "a.lua"))
        assert.are.equal("INDEX", rev_after)
        assert.are.equal(opened, staging_after)
    end)

    it("opens a file it can't read on a notice naming the side, not as an add", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        local model
        unreadable_file(root, function()
            model = git_src.model(
                { old = content.HEAD, new = content.WORKTREE },
                root,
                { path = "a.lua" }
            )
        end)
        assert.are.equal(0, #model.hunks)
        assert.are.equal("", model.old_text)
        local lead = "couldn't read a.lua in the worktree: "
        assert.are.equal(lead, model.notice:sub(1, #lead))
    end)

    it("names HEAD in the notice when the root moved away", function()
        local root = fresh_repo()
        local model
        moved_away(root, function()
            model = git_src.model(
                { old = content.HEAD, new = content.INDEX },
                root,
                { path = "a.lua" }
            )
        end)
        assert.are.equal(0, #model.hunks)
        local lead = "couldn't read a.lua at HEAD: "
        assert.are.equal(lead, model.notice:sub(1, #lead))
    end)

    it("keeps the notice when the panel opens a file it can't read", function()
        local root = fresh_repo()
        write(root .. "/a.lua", "local x = 2\nreturn x\n")
        vim.cmd.edit(root .. "/a.lua")
        local p, v
        unreadable_file(root, function()
            p, v = helpers.open_panel()
        end)
        local notice, path = v.model.notice, v.model.path
        p:close()
        assert.are.equal("a.lua", path)
        local lead = "couldn't read a.lua in the worktree: "
        assert.are.equal(lead, (notice or ""):sub(1, #lead))
    end)

    it("refuses X on lines in the local view, naming the worktree", function()
        local root = helpers.staged_then(twelve({ "1x", [12] = "12x" }))
        local p, v = helpers.open_panel()
        v:toggle_local()
        on_hunk(v, 1)
        _G.notifs = {}
        unreadable_file(root, function()
            helpers.confirming(1, function()
                v:revert_lines()
            end)
        end)
        local last = _G.notifs[#_G.notifs]
        local rev_after = v.model.old_rev
        p:close()
        refused_on_worktree(last)
        assert.are.equal(twelve({ "1x" }), helpers.indexed(root, "a.lua"))
        assert.are.equal(twelve({ "1x", [12] = "12x" }), helpers.worktree(root, "a.lua"))
        assert.are.equal("INDEX", rev_after)
    end)

    it("refuses X on lines in the local view when the index can't be read", function()
        local root = helpers.staged_then(twelve({ "1x", [12] = "12x" }))
        local p, v = helpers.open_panel()
        v:toggle_local()
        on_hunk(v, 1)
        _G.notifs = {}
        local index = root .. "/.git/index"
        vim.fn.setfperm(index, "---------")
        local ok, err = pcall(helpers.confirming, 1, function()
            v:revert_lines()
        end)
        vim.fn.setfperm(index, "rw-r--r--")
        assert(ok, err)
        local last = _G.notifs[#_G.notifs]
        p:close()
        local lead = "differ: couldn't read a.lua from the index: "
        assert.are.equal(lead, last.msg:sub(1, #lead))
        assert.are.equal(vim.log.levels.ERROR, last.level)
        assert.are.equal(twelve({ "1x", [12] = "12x" }), helpers.worktree(root, "a.lua"))
    end)

    it("refuses s and X on an untracked file it can't read, naming the worktree", function()
        local root = fresh_repo()
        write(root .. "/b.txt", "one\ntwo\n")
        vim.cmd.edit(root .. "/b.txt")
        local p, v = helpers.open_panel()
        assert.are.equal("b.txt", v.model.path)
        on_hunk(v, 1)
        local said = {}
        unreadable_file(root, function()
            _G.notifs = {}
            v:stage_lines()
            said[1] = _G.notifs[#_G.notifs]
            _G.notifs = {}
            helpers.confirming(1, function()
                v:revert_lines()
            end)
            said[2] = _G.notifs[#_G.notifs]
        end, "b.txt")
        p:close()
        refused_on_worktree(said[1], "b.txt")
        refused_on_worktree(said[2], "b.txt")
        assert.are.equal("", git(root, "ls-files", "b.txt"))
        assert.are.equal("one\ntwo\n", helpers.worktree(root, "b.txt"))
    end)
end)

describe("merge model", function()
    it("reports a conflicted file it can't read", function()
        local root = fresh_repo()
        git(root, "checkout", "-q", "-b", "other")
        write(root .. "/a.lua", "theirs\n")
        git(root, "commit", "-q", "-am", "theirs")
        git(root, "checkout", "-q", "-")
        write(root .. "/a.lua", "ours\n")
        git(root, "commit", "-q", "-am", "ours")
        vim.system({ "git", "merge", "-q", "other" }, { cwd = root }):wait()
        local abs = root .. "/a.lua"
        vim.fn.setfperm(abs, "---------")
        local model, err = require("differ.merge.model").build(root, "a.lua", nil)
        vim.fn.setfperm(abs, "rw-r--r--")
        assert.is_nil(model)
        local lead = "couldn't read a.lua in the worktree: "
        assert.are.equal(lead, (err or ""):sub(1, #lead))
    end)
end)
