<!-- panvimdoc-ignore-start -->

<div align="center">

# differ.nvim

**Your whole diff and review loop in one Neovim plugin: local diffs, file history, staging, PR review, and merge conflicts, all with the same UX.**

[![CI](https://img.shields.io/github/actions/workflow/status/undont/differ.nvim/ci.yml?branch=main&style=flat&logo=githubactions&logoColor=white&label=CI)](https://github.com/undont/differ.nvim/actions)
[![Release](https://img.shields.io/github/v/release/undont/differ.nvim?style=flat&logo=github&logoColor=white&label=Release&color=6366F1)](https://github.com/undont/differ.nvim/releases/latest)
[![Licence](https://img.shields.io/github/license/undont/differ.nvim?style=flat&label=licence&color=6366F1)](LICENCE)
[![Lua](https://img.shields.io/badge/Lua-5.1-2C2D72?style=flat&logo=lua&logoColor=white)](https://www.lua.org)
[![Go](https://img.shields.io/badge/Go-1.26+-00ADD8?style=flat&logo=go&logoColor=white)](https://go.dev)
[![Neovim](https://img.shields.io/badge/Neovim-0.12+-57A143?style=flat&logo=neovim&logoColor=white)](https://neovim.io)

[Installation](#installation) · [Configuration](#configuration) · [Usage](#usage) · [Recipes](RECIPES.md)

</div>

![differ demo](.demo/demo.gif)

<!-- panvimdoc-ignore-end -->

## Why this exists

You can already get most of the functionality from combining some existing plugins (I was using diffview + octo.nvim with custom keymaps), but for me, it just never felt like a cohesive experience. I wanted to see how feasible it would be to build everything together, and what the result *could* feel like.

Everything runs through one renderer, so staging a hunk and replying to a review comment behave like the same tool; that covers local diffs against any revspec, file history for a single file or a branch range, hunk and file-level staging, PR review with inline threads and all of the lifecycle of a PR around it, and a 3-way (or 4-way if you choose) merge tool that resolves into the working-tree file. All of these views get data from the same diff engine (using `vim.text.diff()`).

The default view is a stacked dual-rail layout: one scroll surface with old and new lines interleaved per hunk. Side-by-side layout is available in the config or with a toggle in-session. Word-level highlighting and Treesitter syntax are on by default, and every surface is real buffer lines rather than virtual text, so search, yank and motions work as normal.

The GitHub side runs in a separate process rather than the editor, so opening a PR or posting a review doesn't block on the API, and results are cached between calls.

## Requirements

- Neovim 0.12+ and git
- `termguicolors` on (usually already the case; without it the highlights render uncoloured)
- For PR review: an authenticated `gh`, or a token in `GH_TOKEN` / `GITHUB_TOKEN`
- A Treesitter parser for the languages you diff (optional)

`:checkhealth differ` reports which of these are satisfied.

## Installation

PR review runs through a Go sidecar. differ downloads a prebuilt binary on the first PR command, checks it, and caches it under `stdpath("data")/differ/sidecar/`. Go and make are only needed to build it from source, below.

An install hook is optional: it only moves the download from the first PR command to install time. Nix-managed plugins need nothing extra, since the download never writes to the plugin directory.

### [lazy.nvim](https://github.com/folke/lazy.nvim)

```lua
{
  "undont/differ.nvim",
  build = function()
    require("differ.sidecar").install()
  end,
  config = function()
    require("differ").setup()
  end,
}
```

`setup()` is only needed to change defaults and register highlight groups eagerly.

### vim.pack

Neovim 0.12+. `vim.pack` has no inline build key, so an early download goes in a `PackChanged` hook, registered before `vim.pack.add` so it also runs on first install:

```lua
vim.api.nvim_create_autocmd("PackChanged", {
  callback = function(ev)
    if ev.data.spec.name == "differ.nvim" and (ev.data.kind == "install" or ev.data.kind == "update") then
      vim.cmd("packadd! differ.nvim")
      require("differ.sidecar").install()
    end
  end,
})

vim.pack.add({ "https://github.com/undont/differ.nvim" })
require("differ").setup()
```

You can also pin a release with `{ src = "https://github.com/undont/differ.nvim", version = "v0.1.1" }`, or follow a range with `version = vim.version.range("0.1")`.

### [mini.deps](https://github.com/nvim-mini/mini.nvim/blob/main/readmes/mini-deps.md)

mini.deps splits the build hook in two: `post_install` fires on the initial clone and `post_checkout` on every update. Wire both for an early download; `packadd!` puts differ on the runtimepath:

```lua
local install = function()
  vim.cmd("packadd! differ.nvim")
  require("differ.sidecar").install()
end

MiniDeps.add({
  source = "undont/differ.nvim",
  hooks = { post_install = install, post_checkout = install },
})
require("differ").setup()
```

### Build from source

Point your plugin manager's build hook at `make go-build` (needs Go and make); for lazy, `build = "make go-build"`. differ uses the built binary over the download, and the hook rebuilds it on every update.

For a binary built anywhere else, such as with `go install`, set `sidecar_bin` to its path; differ doesn't search `PATH` for a binary.

## Configuration

`setup()` merges over these defaults:

```lua
require("differ").setup({
  base = nil,                    -- base branch for `base`/`log base`; nil auto-detects origin/HEAD
  relative_dates = false,        -- "3 days ago" instead of YYYY-MM-DD wherever a date shows
  command_alias = nil,           -- extra :command(s) routing to :Differ, e.g. "D" or { "D", "Df" }

  panel = {                      -- can also be overridden with :Differ panel <position> in-session
    position = "right",          -- "bottom" | "top" | "left" | "right"
    height = 9,                  -- only applies to top/bottom
    width = 35,                  -- only applies to left/right
    listing = "tree",            -- "tree" | "name" (tree/flat list)
    icons = true,                -- (requires nvim-web-devicons)
    progress = true,             -- list position meter in the panel winbar
  },

  layout = "stacked",            -- "stacked" | "split" (can be toggled with :Differ layout in-session)
  context = "full",              -- "full" = whole file, no folds | integer = lines of context, folds start closed
  wrap = nil,                    -- true/false forces soft-wrap on or off in the diff view; nil uses your 'wrap'
  diff_counter = true,           -- hunk counter in the diff window's winbar
  cursorline_tint = true,        -- add/delete tint on the cursor line; only drawn when 'cursorline' is on

  deep_diff = {                  -- word-level diffing
    enabled = true,
    granularity = "word",        -- "word" | "char"
    similarity_threshold = 0.5,  -- line-pairing cutoff for word-level diffing
  },

  history = {                    -- log/history sidebar default placement/size
    position = "bottom",         -- "bottom" | "top" | "left" | "right"
    height = 10,                 -- only applies to top/bottom
    width = 40,                  -- only applies to left/right
  },

  merge = {                      -- no override in-session
    layout = "default",          -- "default" (ours | theirs) | "diff4" (adds base)
  },

  comments = {                   -- in pr review threads
    display = "peek",            -- "expanded" | "peek" | "markers"
                                 -- "expanded" doesn't collapse any, all stay open
                                 -- "peek" has boxes below the line, opening on the cursor's row
                                 -- "markers" gives eol markers with a float, which split
                                 -- always does anyway
  },

  sidecar_bin = nil,             -- path to a sidecar binary, over the bundled and downloaded ones

  keymaps = {
    next_hunk = "]c",
    prev_hunk = "[c",
    next_file = "]f",
    prev_file = "[f",
    first_file = "gg",
    last_file = "G",
    next_section = "]]",         -- sections in the panel, commits in log
    prev_section = "[[",
    scroll_down = false,         -- quarter-page scroll (off by default)
    scroll_up = false,           -- enable if you want easy page scrolling
    select = { "<CR>", "o" },
    help = "g?",
    close = "dc",                -- end the session
    toggle_panel = "dd",         -- hide/show the file panel
    commit = "gC",               -- commit, or continue the operation in progress

    -- diffs
    toggle_layout = "dl",        -- flip between stacked / split
    toggle_local = "dw",         -- diff/panel: a partly staged file's changes since staging, and back
    commit_preview = "ds",       -- panel/diff: only the staged changes, each as HEAD↔index, and back
    more_context = "d=",
    less_context = "d-",
    stage = "s",                 -- stage/unstage[all] work on hunks/files (diff buffer/panel)
    unstage = "u",
    stage_all = "S",
    unstage_all = "U",
    discard = "X",               -- revert works on hunks/files (diff buffer/panel)
    edit_file = "df",            -- open window to edit current file
    goto_file = "de",            -- open the real file and close the session; in a pr it opens
                                 -- the real file in a new tab
    toggle_listing = "i",        -- tree/flat list
    close_node = "c",
    close_all = "C",
    open_all = "O",
    refresh = "R",               -- refreshes the panel (as a safety net, it shouldn't go stale)
    toggle_fold = "za",
    details = "K",               -- in the log panel to see a commit's details

    -- mergetool
    next_conflict = "]x",        -- step between conflicts
    prev_conflict = "[x",
    next_marker = "]n",          -- step between conflict markers
    prev_marker = "[n",
    choose_ours = "<leader>co",
    choose_theirs = "<leader>ct",
    choose_base = "<leader>cb",
    choose_all = "<leader>ca",   -- take both (ours then theirs)
    choose_none = "<leader>cx",  -- drop the conflict region

    -- pr
    toggle_viewed = "<Tab>",
    next_unviewed = "]u",
    prev_unviewed = "[u",
    next_thread = "]t",
    prev_thread = "[t",
    comment = "ga",              -- comment on the line (normal) or selection (visual)
    reply = "gp",                -- reply to the thread under the cursor
    delete_comment = "gx",       -- delete the latest comment of the thread
    toggle_thread = "gc",        -- collapse/expand the thread under the cursor
    resolve_thread = "gr",       -- resolve/unresolve the thread under the cursor
    overview = "go",             -- back to the PR overview home
    review_submit = "gS",        -- submit the pending review
    review_discard = "gD",       -- discard the pending review and its drafts
  },
})
```

differ's windows use your `wrap`, `linebreak` and `breakindent`, except where the layout depends on them: the file panel, history list and thread peek never wrap, and the commit details float and PR overview always do. The comment window wraps at words by default; a markdown ftplugin can change that.

The highlight groups differ defines are listed in [recipes](RECIPES.md#highlight-groups) (`:h differ-recipes-highlight-groups`); all carry `default = true`, so a `:highlight` of your own wins.

## Usage

`:Differ [revspec]` opens the file panel over the changed files for a resolved source, landing on the file you ran it from at its closest modified hunk, or on the first file in the list when your current file isn't one of them. I modelled this on git's grammar:

| Command | Diffs |
|---|---|
| `:Differ` | `HEAD` vs worktree (all uncommitted) |
| `:Differ <rev>` | `<rev>` vs worktree |
| `:Differ <a>..<b>` | `<a>` vs `<b>` (two-dot) |
| `:Differ <a>...<b>` | merge-base(`<a>`, `<b>`) vs `<b>` |
| `:Differ <a>...` | merge-base vs worktree (branch total) |
| `:Differ <a> <b>` | `<a>` vs `<b>` |
| `:Differ base` | branch total vs the base branch; `base` auto-detects `origin/HEAD` |
| `:Differ log [path]` | history of one file, commit by commit; no argument takes the current buffer |
| `:Differ log <range>` | branch-range history, driving commit then file |
| `:Differ log base` | branch-range history of `<base>...HEAD` |

Sources with worktree on the new side (`:Differ`, `:Differ <rev>`, `:Differ <a>...`) also list untracked files. `git diff` can't see them whatever refs you pass it, so differ unions in `git ls-files --others --exclude-standard` to bring them in with the other changes.

### Which repo a command acts on

Commands act on the repo of the file under the cursor. When the cursor isn't in a file (the panel, a terminal, an empty buffer), they fall back to the differ session in the current tab, then the working directory. A file outside any repo, or a PR with no local clone, refuses with a message instead of falling back.

### Staging

Every changed path takes only one row. Its diff spans `HEAD` to the worktree, with the lines already in the index shaded, and each row can either be `Conflicts`, `Staged`, `Unstaged`, `Partial` (not fully staged file) or `Untracked`. In the diff, `s` and `u` stage and unstage a hunk respectively, with repeated presses walking through/back your hunks; `X` discards a hunk on both sides (effectively hard resetting the hunk). Similarly in the panel, `s` and `u` stage and unstage entire rows/files (works on sections, directories and individual rows). `S` and `U` are available in both contexts as stage/unstage-all.

In visual mode, `s`, `u` and `X` stage, unstage and discard only the selected lines, untracked and newly added files included. In split-view, a selection takes whole rows, so a modified line moves with both its halves. In stacked-view, the old and new lines are rows of their own, so you can take one side alone. Deleted, binary and mode-change files, submodules, symlinks, type changes and renames with no edits have no lines to select, so they only act whole.

Certain changes can't be displayed in that span, e.g. a change staged and then put back on disk, or a staged and then further modified hunk. Those hunks carry a `!` in the gutter and the winbar says how many exist in the current file. `dw` opens the local view of what changed since staging, where they show as hunks of their own. `ds` opens a view of **only** the files with staged changes, each diffed against the index, i.e. what is about to be committed, where `u` takes one back out.

A hunk on a file's last line whose final newline differs between the two sides carries a `¬` in the gutter on the side that ends without one, since the two lines otherwise read the same.

### Runtime controls

| Command | Effect |
|---|---|
| `:Differ layout [stacked\|split]` | Set layout; no argument toggles between |
| `:Differ panel [left\|right\|top\|bottom]` | Reposition the live panel or history sidebar |
| `:Differ context full` | Show the whole file, no folds (the default) |
| `:Differ context <n>` | Fold unchanged lines more than `<n>` away from a hunk |
| `:Differ context +` / `-` | Widen / narrow the threshold by one |

`context` decides where a native fold forms once an unchanged run exceeds it either side of a hunk; every line is in the buffer either way, so search, yank and motions are unaffected. With a number for `context`, folds start closed, so setting one in `setup()` opens every session folded. A fold you open (`zo` / `za`) stays open for the rest of the session, including when you come back to its file. `d-` narrows out of whole-file by landing on a threshold of 10, which collapses the file, and steps down from there; `d=` has nothing wider to reach, so it does nothing.

Set `command_alias` in `setup()` to register a shorter name for the same command, e.g. `command_alias = "D"` gives `:D HEAD~1`, `:D log`. If you lazy-load on `cmd`, list the alias there too (`cmd = { "Differ", "D" }`); see [troubleshooting](TROUBLESHOOTING.md#command_alias-and-lazy-loading) (`:h differ-troubleshooting-command_alias-and-lazy-loading`) for why.

### PR review

`:Differ pr [<n>]` opens a pull request and lands on the overview, its home page; no argument lists the repo's PRs and picks from them. `owner/repo#<n>` targets another repo, which is how you reach a fork. From the overview, `e` enters the files and `r` enters and starts a review; `<CR>` on a thread jumps straight to that comment's file and line. The page writes back too, without leaving it: `ga` comments on the PR, `gc` shows or hides a thread's replies, and `gp`/`gq` answer what's under the cursor. The cursor decides where the answer goes — into the code thread it sits in, or a new PR comment anywhere else, which is all GitHub offers off a thread — and the key decides whether it opens with a quote: `gp` doesn't, `gq` quotes the comment, and visual-mode `gq` quotes just the selection. The review keymaps (`ga` comment, `gp` reply, `gr` resolve, `<Tab>` viewed) are live once you're in the diff.

| Command | Effect |
|---|---|
| `:Differ pr [<n>]` | Open a PR on its overview; no argument picks from the repo's open PRs |
| `:Differ pr <owner>/<repo>#<n>` | Open a PR in another repo, e.g. a fork |
| `:Differ pr list [filter]` | List pull requests. The filter is `open` (the default), `mine`, or `review_requested` |
| `:Differ pr view [<n>]` | Enter the diff read-only, without starting a review |
| `:Differ pr overview` | Back to the overview from anywhere in the session (same as the `go` keymap) |
| `:Differ pr checks` | The CI checks view for the open PR |

Review drafts are a separate group. A review accumulates comments locally and posts them in one submission:

| Command | Effect |
|---|---|
| `:Differ pr review [<n>]` | Start (or resume) a review; a number opens that PR and starts one |
| `:Differ pr review resume` | Resume the pending review on the active session |
| `:Differ pr review submit` | Submit the pending review and its drafts. The `gS` key |
| `:Differ pr review discard` | Discard the pending review and its drafts. The `gD` key |

The lifecycle verbs act on the active session's PR:

| Command | Effect |
|---|---|
| `:Differ pr merge [method]` | Merge the PR; the method is `squash`, `merge`, or `rebase` |
| `:Differ pr checkout` | Check the PR branch out locally |
| `:Differ pr ready` / `draft` | Flip the PR between ready-for-review and draft |
| `:Differ pr close` / `reopen` | Close or reopen the PR |
| `:Differ pr browser` | Open the PR on github.com |
| `:Differ pr url` | Yank the PR's URL to the system clipboard |

### Session and sidecar commands

| Command | Effect |
|---|---|
| `:Differ gofile` | Open the real file at the cursor's mapped line and end the session. The `de` key |
| `:Differ edit` | Edit the real file in a transient split at the cursor's mapped line, keeping the session; `:w` re-sources the diff. The `df` key |
| `:Differ mergetool [path]` | Open the merge tool on a conflicted file; `]f`/`[f` step between conflicted files, staging each once no conflicts remain |
| `:Differ continue` | Continue, skip or abort the merge, rebase, cherry-pick, revert or `am` in progress. Git runs in a floating terminal, and each commit message it asks for opens there, except the stopped commit's on a plain `continue` |
| `:Differ sidecar` | Smoke-check the Go sidecar: start it, round-trip a handshake, and report the binary and protocol version |
| `:Differ sidecar stop` | Stop the supervised sidecar; the next PR command starts a fresh one |
| `:Differ cache clear` | Flush the sidecar's in-process caches (file blobs and PR review threads) |

`:checkhealth differ` reports the requirements, your `setup()` options, the resolved sidecar and its handshake, and a GitHub token if one is available. [Troubleshooting](TROUBLESHOOTING.md) (`:h differ-troubleshooting.txt`) covers what to do when one of them is wrong.

### Vim sessions

Restoring a vim session (`:mksession`, or a plugin built on it) brings differ's tabs back where they were: local diffs, history and pull requests, each on the file you had selected. They reopen with the arguments you gave them, so `base` or `HEAD~3` resolves afresh. A pull request loads when you enter its tab, displaying an error if it can't. The cursor comes back at the line you were on, or the nearest change. Scroll and folds aren't kept, a panel you moved after opening returns to where it opened, and a merge tool tab is closed instead of restored.

### Lua API

```lua
-- Same as :Differ, for binding keys:
require("differ").open("main...")

-- Render any old/new text pair directly:
require("differ").diff({
  path = "lua/foo.lua",
  old_text = old,
  new_text = new,
  old_rev = "HEAD",
  new_rev = "WORKTREE",
})

-- Open (or toggle) the file panel over a rev spec; opts are runtime, not
-- setup config: position, listing ("tree"|"name"), height, width:
require("differ").panel({ rev = "main...", position = "left" })

-- Single-file history (opts.path defaults to the current buffer):
require("differ").file_history({ path = "lua/foo.lua" })

-- Branch-range history, driving commit -> file -> diff:
require("differ").range_history({ range = "origin/HEAD...HEAD" })

-- Open the PR frontend, jumping straight to a PR number:
require("differ").pr_open({ number = 42 })

-- Hunk nav with a fallback for the first/last hunk (or an in-history
-- commit boundary), e.g. to step to the next/previous file:
require("differ").goto_hunk("next", {
  fallback = function(direction)
    return require("differ").active_view():step_file(direction)
  end,
})
```

Launchers for the entry points differ leaves unbound, and a lualine drop-in for the diff buffers' private filetype, are in [recipes](RECIPES.md) (`:h differ-recipes.txt`).
