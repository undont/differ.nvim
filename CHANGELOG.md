# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- The file panel highlights the name of the file open in the diff (`differPanelOpen`)

### Changed

- `file K/N` in the panel winbar counts from the open file, not the panel cursor

### Fixed

- `]c`, `[c`, `]f` and `[f` started from the panel cursor, so they could skip files or report no next hunk; they now start from the open file, as do `]u` and `[u` in a pull request
- `]c` and `]f` stopped on a file that had nothing left to show; they now go on to the next one
- Reverting a whole file opened the file nearest the panel cursor; it now opens the one next to the reverted file
- In a pull request, stepping forward could mark the file under the panel cursor as viewed; it now marks the file you were reading
- In a pull request, moving the panel cursor while a file loaded left its diff unshown, and a refresh after new commits could switch files; both now keep to the open file

## [0.2.58] — 2026-12-31

### Removed

- The `wrap` option. The diff view now follows your own `wrap`; delete the line from `setup()`, or differ warns about an unknown option

### Fixed

- The diff view and the merge tool set their own `wrap` over yours; both now use your setting
- In the split layout, changing `wrap`, `linebreak` or `breakindent` in one column left the other as it was, so rows stopped lining up; both columns now change together
- Closing the merge tool reset a `:setlocal wrap` you had on the result file; it's now kept
- Window options from a markdown ftplugin, such as `spell`, had no effect in the comment window; they now apply there

## [0.2.57] — 2026-12-29

### Fixed

- Restoring a vim session (`:mksession`, `nvim -S`, or a session plugin) left an empty tab where each differ tab was; local diffs, history and pull requests now reopen there, on the file and line you were on or the nearest change
- Loading a vim session while differ was open could close one of the loaded tabs; they now all stay

## [0.2.56] — 2026-12-24

### Changed

- `K` in the history panel now shows the whole commit: subject, author and email, full date, hash, merge parents, refs, message, and every changed file with its counts. Long lines wrap, and a commit too tall for the float scrolls, with the cursor's line and the total in the border
- New highlight group `differHistoryHeading`, for the subject and the totals in that float
- `g?` no longer closes the commit details float; `q` and `<Esc>` do

### Fixed

- In a range history, a commit whose files couldn't be listed stayed empty for the rest of the session; expanding it again now retries

## [0.2.55] — 2026-12-23

### Changed

- Diff backgrounds are now set green and red tones for light or dark text, instead of a blend of the theme's git colours, so comments and other dim text are easier to read on changed words

### Fixed

- On a transparent light theme, the merge tool and PR comment threads drew near-black blocks behind dark text; they are now light
- With no colourscheme set, changing `background` mid-session left differ's colours as they were; they now follow it

## [0.2.54] — 2026-12-22

### Fixed

- A file differ couldn't read (no read permission, or git failing to read it) showed as added or deleted, and line `X` compared against empty text; the view now opens on a notice naming the file and git's error, and writes that need the file refuse
- On a file with no read permission, `de` warned it was "not on disk", `:Differ log` opened a range history instead of the file's, and `:Differ` didn't open on it; each now treats it as the file it is

## [0.2.53] — 2026-12-15

### Fixed

- An untracked nested git repo showed as a folder with a nameless row that opened on "Empty file"; it is now one row with a git icon, opening on "Untracked git repository"
- `s` and `S` staged an untracked nested git repo as a bare gitlink, and `X` failed with a "discard failed" error; they now refuse it and act on the rest of a selection

## [0.2.52] — 2026-12-13

### Fixed

- On nvim 0.12, staging with `showcmdloc=statusline` left `~@<fd>` in a `%S` statusline; it now clears once the key finishes

## [0.2.51] — 2026-12-13

### Fixed

- Under a global `statuscolumn`, the file panel, history and PR overview drew a blank gutter; they now sit flush

## [0.2.50] — 2026-12-11

### Fixed

- In a repo with no commits, `U` failed with git's `HEAD` error; it now unstages everything
- In a repo with no commits, rows showed no `+N -M` counts and the help-line total was 0; they now count the staged additions
- In a repo with no commits, `X` refused a staged file with git's `HEAD` error; it now discards it, and refuses only a submodule, as it does in a repo with commits
- A staged empty file opened on a "Mode changed" notice, or on git's `HEAD` error in a repo with no commits; it now opens on "Empty file"
- In a sha256 repo, history listed no files for the root commit and reported an error; it now lists them

## [0.2.49] — 2026-12-11

### Fixed

- When git couldn't read the repo (moved away, an unreadable index), differ often took the failure as an empty answer and showed a wrong result with no error; it now reports git's error explicitly, or refuses the action
- `X`, `s`, `u`, `S` and `U` could act on a guess when the file's status, the index or a mode couldn't be read; they now refuse with git's error and write nothing
- In a repo with no commits, `X` on a newly staged submodule half-ran and failed; it's now refused
- Continuing a merge or rebase ran even when the conflicted files couldn't be listed, and the merge tool could report "conflicts resolved" and close; it now reports the error and refuses
- After a discard or a failed read, the diff view could stay on a deleted file or jump to another one; it now opens on git's error, or stays where it was
- `ds` said "nothing staged to preview", and history showed a blank message or an empty commit, when the read behind them failed; they now report the error properly

## [0.2.48] — 2026-12-09

### Fixed

- Opening a PR without calling `setup()` crashed; every view now uses the default options when `setup()` was never called

## [0.2.47] — 2026-12-09

### Changed

- PR review no longer needs Go or make: the first PR command downloads a prebuilt sidecar and caches it under `stdpath("data")`. Install hooks can call `require("differ.sidecar").install()` to download early, and an existing `make go-build` hook keeps working
- The sidecar is no longer looked up on `PATH`; set `sidecar_bin` to use one from `go install`

## [0.2.46] — 2026-12-07

### Fixed

- Marking a file viewed, commenting on a PR's conversation or changing its state made an extra GitHub request every time; each now makes one, roughly halving how long they take

## [0.2.45] — 2026-12-07

### Fixed

- Opening another file from the history log, the merge tool, the PR overview, a session's blank pane or a differ float opened it inside the session tab; it now ends the session and carries the file out to the tab you launched from
- A file split open in a session tab (`:split`, `<C-w>f`, a quickfix jump) now carries out too, keeping its cursor and reopening the quickfix or location list beside it; git's own editor files (`COMMIT_EDITMSG`, `git-rebase-todo`) stay in the session
- Opening a session from a quickfix or location list window put a stray copy of the list in the session tab; the session now opens with just its own windows

## [0.2.44] — 2026-11-28

### Changed

- Every command now picks its repo through one shared helper, with no change in behaviour

### Fixed

- Commands could act on the working directory's repo instead of the one on screen, e.g. from the panel, a PR tab or a file outside any repo; they now use the file under the cursor, else the differ session in the current tab, else the working directory, and refuse for a file outside any repo or a PR with no local clone

## [0.2.43] — 2026-11-26

### Fixed

- `:Differ edit` overwrote a buffer-local `g?` the file already had and deleted it on close, along with one set during the edit, or the merge tool's own when both had the file open; all are now kept

## [0.2.42] — 2026-11-25

### Fixed

- `]c` / `[c` from the file panel or the history panel moved focus into the diff when they crossed into another file; focus now stays in the panel

## [0.2.41] — 2026-11-23

### Added

- Visual `s`, `u` and `X` work wherever the hunk keys do: in the local view (`dw`), the commit preview (`ds`), and on added and untracked files

### Fixed

- Visual `X` turned an added symlink into an empty file, and on an untracked symlink asked then did nothing; symlinks now act whole, and a file that can't take lines says why
- In the main diff, `u` on an added file whose staged mode the disk has undone dropped the mode without asking; it now asks first
- In a partly staged file whose changes are too large to place line by line, a selection refused with an unrelated reason; it now says so and points at `dw`

## [0.2.40] — 2026-11-20

### Changed

- `de` from a history or commit diff opens the file at that line's place on disk now, not at its line number in the commit

### Fixed

- In the commit preview and the pr review, `de` and `df` opened the file off by however many lines unstaged or local edits added or removed above the cursor, and `df` from the commit preview opened at line 1; both now land on the cursor's line in the file on disk

## [0.2.39] — 2026-11-19

### Fixed

- In the merge tool, an auto-save staged a hand-resolved file mid-edit and could ask about marker-like lines on every keystroke; a write now only saves, and `]f`/`[f`, continue and `gC` stage the file once no conflicts remain

## [0.2.38] — 2026-11-18

### Fixed

- `u` unstaged a staged mode change (`chmod +x`, staged, then undone on disk) without asking, and `s` staged a deletion over one the same way; both now ask first, as they do for staged content

## [0.2.37] — 2026-11-18

### Changed

- The abort confirm in `:Differ continue` no longer says resolutions so far are lost

### Fixed

- In the commit preview, `u` on an added file asked before unstaging even when the file on disk still had every staged line; it now asks only when unstaging would lose staged lines
- In the merge tool, taking a side in a conflict with edited markers asked to replace your edits even when every line came from a side; it now asks only when the conflict holds a line from no side

## [0.2.36] — 2026-11-17

### Fixed

- In the local view, `s` typed straight after `u` on an added file warned that the index changed outside differ; it now puts the add back

## [0.2.35] — 2026-11-17

### Added

- The merge tool opens every conflicted path, resolving each from a take key: binary, symlink, submodule and `-merge` files, files added by one side or deleted by both, and files missing from the working tree. `]f` / `[f` and the picker step through all of them

### Changed

- Stepping past a file that arrived with no conflicts left (rerere, `git checkout --ours`) no longer stages it, and `:Differ continue` names it; the winbar now says `:w` stages a resolved file

## [0.2.34] — 2026-11-13

### Fixed

- With no operation in progress (a stash pop or apply, `checkout -m`), the merge tool staged each file it resolved, so later edits landed unstaged on top; it now leaves the resolution unstaged and says "resolved" instead of "staged"
- A resolved file dropped out of the merge tool's `]f` / `[f` with nothing saying so; the winbar now shows the conflicted files left on every file

## [0.2.33] — 2026-11-12

### Changed

- Internal names for the diff view, local view and commit preview are now consistent; no outward facing change in behaviour

### Fixed

- The merge tool opened a conflicted symlink that one side deleted and the other changed, editing whatever the link pointed to; it now refuses it like any other symlink conflict

## [0.2.32] — 2026-11-10

### Fixed

- Where staged content the diff can't show could belong to more than one hunk, or to none, the view drew `!` on at most one of them and the rest as confidently staged or unstaged; every hunk it could belong to now carries a `!`

## [0.2.31] — 2026-11-07

### Fixed

- Visual `s`, `u` and `X` refused some correct changes on files with repeated lines (blank lines, `end`); they now make them

## [0.2.30] — 2026-11-05

### Fixed

- When `s` or `u` refused a hunk and the walk then wrapped or stopped on a file with local changes, the walk's own notice replaced the refusal; the refusal now stays on screen

## [0.2.29] — 2026-11-05

### Fixed

- Every commit, rebase or merge message differ opened through git's editor left a dead nvim socket behind, so the nvim socket directory kept growing and tools that list nvim sockets slowed down; the editor now removes its socket on exit

## [0.2.28] — 2026-11-05

### Changed

- The panel no longer freezes nvim to refresh after git changes outside differ (the file watcher, returning to nvim, closing a terminal) or on `R`; it refreshes in the background

### Fixed

- An open panel no longer re-runs `git status` in a loop while idle, and no longer takes `.git/index.lock` or rewrites the index to refresh, which could make your own `git commit` or `rebase` fail on `index.lock`
- `s`, `S`, `u` and `U` now ask first when they'd drop staged content that changed outside differ since the panel last refreshed

## [0.2.27] — 2026-11-04

### Changed

- Opening the panel, staging and unstaging hunks, moving between files and reloading run between a half and a third as many git commands as before, so each responds sooner
- differ now needs git 2.17 or newer

## [0.2.26] — 2026-11-02

### Fixed

- In `:Differ base` and other revision-pair panels, a file renamed without content changes in a commit opened as an `INDEX` view with the whole file as one added hunk; it now opens on the rename notice

## [0.2.25] — 2026-11-02

### Fixed

- In the merge tool's OURS, THEIRS and BASE panes, the `▌` gutter sign also showed on the line after each conflict; it now marks only the conflict's own lines

## [0.2.24] — 2026-11-02

### Changed

- In the merge tool, a conflict with a broken marker stays unresolved until a take-this or until all its markers are deleted: it keeps its place in the winbar count, and take-this replaces it with the side you pick, asking first if you've edited inside it
- In the merge tool, the winbar's `conflict n/N` counts only the conflicts still unresolved, so resolving out of order no longer misnumbers the ones left; the `k unresolved` count is gone, and off a conflict it reads `N conflicts`

### Fixed

- In the merge tool, a conflict with a broken marker lost its tint in the OURS and THEIRS panes and dropped out of the count after reopening the file; both now survive the reopen
- In the merge tool, a `=======` line from ours or theirs outside a conflict (e.g. a markdown setext underline) read as an incomplete conflict and blocked staging; it's now treated as content, and `:w` asks before staging a leftover bare `=======` or `|||||||` line

## [0.2.23] — 2026-11-01

### Fixed

- In the merge tool, `gC` and `:Differ continue` on conflicts left by `git stash pop` or `checkout -m` said "no merge, rebase, cherry-pick, revert or am in progress" and staged nothing; they now stage the result and say how many conflicted files are left, or close into the worktree panel once all are resolved

## [0.2.22] — 2026-11-01

### Fixed

- In the merge tool, deleting one marker of a conflict (e.g. its `=======`) dropped the conflict, and `:w` staged the file with its other markers still in it; it now shows as an incomplete conflict that `]x` stops on, and the file isn't staged until it's resolved
- In the merge tool, a conflict retyped by hand after reopening its file had no tint in the OURS and THEIRS panes and a wrong count in the winbar; both now follow it

## [0.2.21] — 2026-10-31

### Fixed

- Visual `s`, `u` and `X` refused with "can't be staged on their own here" on many selections the hunk keys could act on; they now act wherever the hunk keys do
- Hunk and visual `s`, `u` and `X` could write a line twice or drop one when the index held a staged copy of a line the view can't show; they now refuse and point to `dw`
- Visual `s`, `u` and `X` on part of a last line and its newline change could drop, duplicate or reorder lines; they now refuse and say which rows to add
- After a hunk `s` or `u` refused, the walk's "nothing left to stage" replaced the refusal; the refusal now stays on screen

## [0.2.20] — 2026-10-29

### Fixed

- A file whose only changes are ones its clean filter strips listed as modified but opened on `no changes for <path>`; it now opens on a `No change after the clean filter` notice
- When the first file `:Differ` tried to open had already changed outside differ, the session window kept the buffer `:Differ` was run from; it now moves on to the next file, or shows a blank diff window

## [0.2.19] — 2026-10-29

### Fixed

- In the merge tool, `gC` did nothing from the OURS or THEIRS pane, or after deleting a modify/delete file; it now opens the continue picker from every pane

## [0.2.18] — 2026-10-29

### Added

- In split layout, the two columns keep the cursor row, folds and scroll position in step, and both show the cursor line

### Fixed

- In split layout, scrolling the mouse wheel over the unfocused column could leave the columns out of line; they now scroll together

## [0.2.17] — 2026-10-28

### Fixed

- Opening a diff from the panel or file history while a window was open in another tab could move focus to that tab; it now stays in the session's tab
- Opening the merge tool with ui2 enabled closed ui2's windows and raised `Invalid window id`; floats now stay open

## [0.2.16] — 2026-10-27

### Fixed

- Visual `s`, `u` and `X` on a hunk whose sides differ in length refused when the index already held part of it; they now keep the index's order and stage, unstage or revert the selected lines

## [0.2.15] — 2026-10-26

### Fixed

- A continue that committed the resolution and then stopped on a pick that came out empty reported `git rebase --continue failed`; it now names the empty commit and how to drop it, and a stop at an `edit` or `break` says so
- After such a stop the merge tool stayed on the committed file and `:Differ` said "no changes to show"; the panel now opens at any stop with nothing to diff, so `gC` can continue
- git's output in a failed continue's notice was hard-wrapped at the float's width; it now shows git's own lines
- A change listing that failed mid-session read as "no changes left"; it now reports git's error

## [0.2.14] — 2026-10-23

### Changed

- `scroll_down` and `scroll_up` are unbound by default, so `f` and `b` keep their native motions; set them to get quarter-page scrolling back

### Fixed

- A `g?` help row for a pair of keys with one side disabled named both actions; it now names only the bound one

## [0.2.13] — 2026-10-23

### Changed

- `stage`, `unstage`, `toggle_local` and `commit_preview` can no longer be disabled with `false`; `:checkhealth` warns and the key falls back to the top-level mapping or the default

### Fixed

- Notices and refusals named the default keys even when `keymaps` remapped them; they now name the key bound on the diff or panel they show on

## [0.2.12] — 2026-10-22

### Fixed

- Panel `X` asked to confirm and then refused a kept staged deletion or a submodule; it now refuses before asking, and on a directory or section row it skips those files, naming them, and discards the rest

## [0.2.11] — 2026-10-22

### Fixed

- Hunk `s` and `u` could drop staged changes in a file with staged content the diff can't show (a `!` hunk), and `s`, `u` and `X` refused some hunks among repeated lines; they now write the lines the view shows, or refuse

## [0.2.10] — 2026-10-21

### Fixed

- `s`, `u` and `X` on a hunk could misplace lines in the index or file around repeated lines; they now refuse instead

## [0.2.9] — 2026-10-21

### Changed

- Staging's internals are restructured into one module per view, with no change in behaviour or messages

## [0.2.8] — 2026-10-20

### Added

- `X` in visual mode reverts only the selected lines of the diff, including in `dw` and on untracked files

### Fixed

- Visual `s` and `u` refused lines in a file with a staged change the diff can't show elsewhere; they now act on them
- Visual `s` and `u` could reorder the index around repeated lines; they now refuse instead

## [0.2.7] — 2026-10-19

### Fixed

- In split layout, `s`, `u`, `X` and `]c`/`[c` skipped a pure insertion from the old column and a pure deletion from the new one
- A visual selection didn't show on split filler rows

## [0.2.6] — 2026-10-19

### Added

- `s` and `u` in visual mode stage and unstage only the selected lines of the diff

## [0.2.5] — 2026-10-18

### Added

- `:Differ continue` finishes the merge, rebase, cherry-pick, revert or `am` in progress without leaving nvim: continue, edit the message in a buffer, skip or abort
- The merge tool keeps or deletes a file changed on one side and deleted on the other
- The merge tool resolves a binary conflict by taking ours or theirs
- `gC` in the panel, diff view and merge tool opens the continue menu: skip or abort while conflicts are left, continue once they're resolved
- The local panel names the operation in progress and how to continue it

### Changed

- The merge tool no longer jumps to the next file on save: `]f`/`[f` step between conflicted files and the winbar shows progress

### Fixed

- The merge tool reported a file staged when `git add` failed, and moved on
- Inline diagnostic plugins showed LSP errors over the merge result's conflict markers
- The merge tool stopped at a conflict it couldn't open instead of moving to the next one
- The panel footer kept showing the old `HEAD` after a commit
- A file reopened after the merge tool closed kept its empty winbar row, hidden sign column and scrollbind
- A buffer-local keymap on the merged file was lost after the merge tool closed

## [0.2.4] — 2026-10-10

### Added

- In the merge tool, `g?`, `]x` and `[x` also work from the ours, theirs and base panes

## [0.2.3] — 2026-10-09

### Fixed

- A file whose `.gitattributes` sets a clean filter, `ident` or `working-tree-encoding` showed changes `git diff` doesn't, and staging its hunks could stage different content from `git add`. Its worktree side now reads as git would store it

## [0.2.2] — 2026-10-09

### Fixed

- `X` on a staged rename overwrote a file recreated at the old path with its `HEAD` content. It now undoes the rename and leaves that file as it is

## [0.2.1] — 2026-10-09

### Added

- The diff view highlights code embedded in another language with that language's parser, not only the file's own grammar

## [0.2.0] — 2026-10-09

### Added

- `dw` in the diff or the panel shows a partly staged file's changes since staging, works as a toggle
- `ds` in the panel or the diff previews the commit: only the staged changes, each diffed against `HEAD`, also works as a toggle
- `s` and `u` act on a hunk the index holds only part of, and the diff winbar tallies staged and partial hunks
- `X` in the diff reverts a file whose only change is its mode, and a binary file

### Changed

- A file changed in both the index and the worktree lists once now, under a new `Partial` section, and its diff shows the whole change with the staged lines shaded
- Staged content that can't be shown in the standard diff is marked `!`, openable by `dw`
- `X` on a hunk discards it from the index and the file together, instead of asking you to unstage it first
- `s` and `u` walk the change set once and end with what is left, and `s` stops on a file whose remaining change only `dw` shows until you finish it there or leave it with `]f`
- `s`, `S`, `u` and `U` ask before dropping staged content that neither `HEAD` nor the file on disk holds
- Prompts and notices say plainly what an action loses, or why it did nothing and where to do it instead
- `X` in the panel on a staged edit whose file was then deleted brings it back as staged, instead of resetting it to `HEAD`

### Fixed

- A change to a file's final newline showed only a notice. It now shows as a hunk on the last line, with a `¬` in the gutter on whichever side ends without one
- A file whose name holds glob characters, or starts with a digit and a colon, could stage or diff the wrong content, and a symlink diffed the content it points at
- Staging a renamed file from the panel reported "stage failed" although the rename was staged
- Discarding a staged rename or add whose file had been deleted from disk failed
- A file swapped for a symlink refused every staging key in the diff
- `s` in the panel on a staged deletion reported "stage failed"
- `X` in the panel on a submodule asked to discard it and then did nothing. It now says why
- A sidecar that failed to start or kept crashing reported the error twice
- Submitting a review after the PR head moved showed two warnings
- `gh` errors that already said to run `gh auth login` repeated the advice
- Git errors in notices ended with a blank line

## [0.1.45] — 2026-09-12

### Added

- `context` accepts `"full"` in config, matching `:Differ context full`, and it is now the default (`math.huge` still works)
- A fold you open in the diff view stays open for the rest of the session, including when you come back to its file

### Fixed

- A finite `context` built its folds open, so nothing collapsed until `zM`, and every file switch reopened them. Diff view folds now start closed
- `:Differ context` and `:Differ layout` reported "no diff view here" from the file panel. They now act on the diff the panel drives
- An invalid `context` in config was accepted silently. It now warns and falls back to `"full"`

## [0.1.44] — 2026-09-11

### Fixed

- The diff drew its cursor line over the text even with `cursorlineopt=number`, and the panel, history and PR checks lists lost their cursor row under that setting. The diff now follows `cursorlineopt`, and the lists always highlight the row

## [0.1.43] — 2026-09-08

### Added

- The PR overview can now be commented on without leaving it. `ga` posts a comment on the pull request, and `gp`/`gq` answer what's under the cursor: into that code thread, or as a new PR comment where GitHub offers no threading. `gq` opens with the comment quoted, and in visual mode quotes just the selection
- `gc` on the PR overview shows or hides a thread's replies, which were previously only reachable by entering the review

### Fixed

- Long lines on the PR overview broke mid-word. They now wrap at a word, and a wrapped comment body stays inside its thread box
- A thread's footer counted replies that were already on screen, reading as though more were hidden. The count now appears only when the replies are collapsed
- `gc` in the PR diff opted a thread out of peeking for the rest of the session, with no way back to the cursor-driven default. It now dismisses or shows the thread for as long as the cursor stays on it, in the split layout too; `comments.display = "expanded"` keeps its toggle, having no peek to return to

## [0.1.42] — 2026-09-07

### Changed

- The PR overview's `g?` cheatsheet now correctly says that `r` starts a draft review, whilst `e` only enters the review

### Fixed

- The diff drew a cursor line even with `cursorline` off and the PR overview drew none with it on; both now respect the user's config. Opening the PR checks float used to switch `cursorline` on for the rest of the session, it now doesn't

## [0.1.41] — 2026-09-06

### Fixed

- A renamed file in a PR review showed every line as new, which wasn't very useful. It now diffs against the file's old path, showing only what actually changed

## [0.1.40] — 2026-09-06

### Added

- `:checkhealth differ` warns when `status.renames` and `diff.renames` disagree, which is what leaves the file panel listing a rename as an add and a delete where a rev-pair diff lists it as a rename

### Fixed

- `s` and `u` refused to act on a renamed or copied file, so the review walk stopped dead at the first one and a staged rename showed its hunks unmarked. A rename now stages like anything else: hunk by hunk where it carries content edits, and as a whole where it does not, moving its old and new path together
- `u` on a renamed file's panel row unstaged only its new path, leaving the old path's deletion staged behind. The panel row and the diff window now cover the same paths
- Staging a whole-file change back after unstaging it also staged the file's unstaged changes, which its diff never showed, without saying so. It now warns when that happens
- A git change made outside differ could swap the open diff onto the file's other pair without a word, leaving the staging keys acting on something other than what was being reviewed. The swap is now reported
- The `s` and `u` review walk stepped over a rename with no lines to show, so it announced the review finished with that rename still staged, and `gg`, `G`, `]]`, `[[` and the initial open all started past one. Nothing skips them now
- `X` on a renamed file always refused with "changed since the prompt". It now undoes the rename, restoring the old path and dropping the new one, and says which path it will restore before you confirm

## [0.1.39] — 2026-09-05

### Added

- `:h differ-recipes` and `:h differ-troubleshooting`: launchers, the statusline drop-in and the highlight groups in one, diagnosis and the plugin-interaction edge cases in the other
- `:h differ` carries the installation section, including the two hooks mini.deps needs to rebuild the sidecar on update

### Fixed

- After the PR head moved mid-review, a file could keep showing its pre-push contents for the rest of the session. It now refetches at the refreshed head
- Stepping to another file while a slow one was still loading could snap the diff back to the file you left. The late file now loads quietly in the background

## [0.1.38] — 2026-09-01

### Added

- `panel.icons = false` turns off filetype devicons in the file panel

### Changed

- `comments.inline` and `comments.collapsed` were documented but unread, and as two booleans they could be set to a combination that meant nothing. they are replaced by `comments.display`, one of `expanded`, `peek` (the default, and what the plugin has always done) or `markers` for eol markers with a float, as split layout always does

## [0.1.37] — 2026-08-31

### Added

- `]n` and `[n` step from one conflict marker to the next in the merge tool. `]x` and `[x` still step conflict to conflict
- `:Differ pr list` completes the filters it has always accepted: `open`, `mine`, `review_requested`

### Changed

- With conflicts in the tree, `:Differ` and `:Differ HEAD` open the merge tool instead of a diff of files with conflict markers in them. Every other source still opens its diff, and says once that there is a merge waiting

### Fixed

- `<Esc>` no longer cancels the compose window, where double-tapping out of insert mode discarded a half-written comment or review summary. `q` and `:q` still cancel
- Opening the merge tool over a live diff session took `g?` off the file you had open with `df`, leaving that window without its cheatsheet. It comes back when you return to the window

## [0.1.36] — 2026-08-29

### Fixed

- A comment anchored to a line outside the diff was dropped without a word when it went into a review draft, and reported as an internal error otherwise. Both now tell you the line could not be resolved
- A GitHub rate limit always said to retry shortly. It now names the wait when GitHub gives one

## [0.1.35] — 2026-08-28

### Fixed

- A sidecar that crashed on the way up was never retried, so pull request review stayed broken for the rest of the session. It now restarts, and `:checkhealth differ` names the crash instead of reporting a timeout
- With your keyring locked, the sidecar sat waiting on `gh auth token` and never answered, which read as a failed build. It now gives up and tells you the keyring is the problem
- A request over the 16MB limit killed the sidecar and took whatever was queued behind it, which then never got a reply. The oversized request is now rejected on its own

## [0.1.34] — 2026-08-22

### Fixed

- A comment someone else posted whilst a pull request was open would never appear. The thread list was only refreshed when you commented yourself; it is now re-read as you move between files
- The overview's `checks:` line kept reporting whatever CI was doing when you first opened the page, so it still read `pending` after a green build and disagreed with `:Differ pr checks`. It is now read fresh on every open
- A long review kept every file version it had read for the life of the session, with `:Differ cache clear` the only way to release them. That cache is now capped at 64MB, and drops what you read longest ago
- With GitHub unreachable, every `]f` asked for the thread list again and repeated the same error. A failed read now waits before retrying, and reports once rather than per file
- Replying to a thread was rejected whenever anyone had pushed since you opened the pull request, discarding the reply and reloading the diff. A reply is anchored to the thread rather than to a line, so it no longer takes that check

## [0.1.33] — 2026-08-21

### Fixed

- Closing the merge tool left its colouring, its conflict keymaps and its hooks on the worktree file you had been resolving, and opening that file again silently raised your `timeoutlen`. The file now comes back untouched
- `:tabclose` on the merge tab, or closing its result window, left the session running against a window that no longer existed, so the next take-ours failed with `E5108`. Either now ends the session
- Closing a diff left `g?` bound on the real file you had opened with `df`, along with autocommands that outlived the session
- Without a call to `setup()`, the merge tool's panes all rendered in the same colour, and the PR overview, file panel and history panel rendered uncoloured. Any surface that needs the highlight groups now registers them

## [0.1.32] — 2026-08-19

### Fixed

- A change git lists that has no lines to show (a `chmod +x`, an empty new file, a trailing-newline-only edit, a rename, a moved submodule pointer) put a row in the panel that did nothing when you opened it, and reported "no changes" again on every try. Those rows now open a diff naming the reason
- `s` and `u` were advertised on files that stage as a unit, then stepped to another file instead of staging it. A binary file, the zero-hunk changes above, and a new file opened from a split's left column now all stage where the keys say they will
- A mistyped revspec reported "no changes for this source" while git actually emitted `fatal: bad revision`. `:Differ` and both `:Differ log` forms now report based on what git said
- The panel read every untracked file from disk on every build and refresh, and one containing a carriage return also left a loose object in `.git/objects` each time. Those counts are now read once and reused until the file's timestamp or size moves
- `:Differ pr checkout` froze nvim for as long as a slow remote took, and hung for good on a credential prompt. The fetch is now bounded and prompts are off, and git failing to start at all reports a message rather than a Lua error

## [0.1.31] — 2026-08-15

### Added

- `:checkhealth differ` reports the Neovim floor, git, the options you passed to `setup()`, the sidecar binary and its handshake, whether a GitHub token is available, and anything the sidecar has logged

### Fixed

- A sidecar that crashed reported only an exit code, discarding the Go logs and panic stack. Its last output now comes with the error, and `:checkhealth differ` keeps it
- An option that didn't name a real key, or carried a value outside a closed set like `panel.position = "middle"`, was accepted in silence. Those are now reported, and the value falls back to its default correctly

## [0.1.30] — 2026-08-12

### Added

- differ warns once when `termguicolors` is off, which is what leaves the diff rendering uncoloured
- The README documents `:Differ sidecar`, `:Differ cache clear`, `:Differ mergetool`, `:Differ gofile` and `:Differ edit`, including how to open the merge tool, and the `details` keymap default

### Fixed

- Installing asked for an exact Go patch release, so the build hook pulled down a second toolchain on machines that already had Go 1.26, and failed outright under a distro-packaged Go or `GOTOOLCHAIN=local`
- A sidecar protocol mismatch told you to run `:Differ build`, which is not a command. It now names `make go-build`

## [0.1.29] — 2026-08-11

- `gx` on a thread with more than 100 comments deleted the wrong one, which could be another author's published comment rather than your own draft. It now asks GitHub for the thread's newest comment instead of taking the last one it had read
- `gx` and `gp` on a line carrying more than one thread silently acted on the oldest, so you could delete from or reply to a thread you weren't reading. They now ask which one

## [0.1.28] — 2026-08-11

### Fixed

- Reverting a hunk with `X` could destroy a different hunk, or a hunk in another file, when anything changed the repo while the confirm prompt was up
- Discarding a file with `X` on the panel could delete it while leaving its staged copy in the index, if something staged it while the confirm prompt was up
- `:Differ pr owner/repo#n` from an unrelated checkout treated your own files as the pull request's: `df`/`de` opened and saved them under its name, and `:Differ pr checkout` fetched into your repo. Both now need the current directory to be a clone of that repo

## [0.1.27] — 2026-08-11

### Fixed

- The merge tool could splice a different conflict's ancestor into the file. Take-base looked the ancestor up by position in a map that reset whenever the number of conflict regions changed, which happens when you hand-resolve one or undo a resolve: the text landed silently, `:w` staged it, and it was committable with no warning. Only under git's default `merge.conflictStyle`, where differ has to recover the ancestor itself
- The merge tool wrote a doubled carriage return on CRLF files. Take-base's ancestor came from the raw stage blob, so its lines kept the CR the buffer had already stripped, and saving added a second one. The base pane rendered the stray `^M` too

## [0.1.26] — 2026-08-10

### Changed

- Neovim 0.12 is the minimum, documented and enforced at startup. Every diff uses `vim.text.diff`, which 0.10 and 0.11 don't have

### Fixed

- Review actions taken from the overview page (submit, discard, post, delete, resolve) reached GitHub but were ignored by the session, leaving a stale draft id, invisible comments, and conflicts reported nowhere
- `:Differ pr review` and `resume` dropped the draft when they answered before the diff had loaded, so `ga` posted live comments while the title said draft
- Switching pull requests mid-request mixed the two: a prefetch, a viewed toggle or a state transition could land on the wrong session
- Opening two pull requests in quick succession landed on whichever answered last, not the one asked for last
- A comment posted against whatever file the diff showed at submit time rather than the one it was written on, and closing the diff mid-compose raised an error
- A comment posted while the thread list was still loading stayed invisible for the rest of the session
- Outdated review threads stacked on line 1 and read as `path:0`; they now sit where they were written, marked outdated
- Thread, file and timeline pagination could loop until the token hit a rate limit; a sidecar request that never answers now fails after a minute
- Closing a diff with `:q` skipped teardown, leaking a buffer, its parsed diff and an autocmd each time
- `:Differ pr review resume` failed: the query behind it asked GitHub for a field that doesn't exist on a review comment, so it failed with an internal error, and opening a PR didn't adopt an existing draft either
- Opening a PR and going straight to the files bounced you back to the overview a moment later: the page's own render was still in flight and took the window back, closing the diff it found there

## [0.1.25] — 2026-08-10

### Fixed

- A failed GitHub request says what GitHub said. The status was mapped before the response body was read, leaving the branch that reads GitHub's own message unreachable: a rejected comment reported `422 Unprocessable Entity` where GitHub had named the line it was not part of, and an expired token reported `401 Unauthorized` rather than `Bad credentials`
- A secondary rate limit is reported as a rate limit rather than as a permissions problem. GitHub signals one with a 403 carrying only a message, no rate-limit headers and usually no `Retry-After`, so it read as a denied scope and sent you looking for a permission you already had. It is now recognised by that message, which the fix above is what makes readable
- A failing GitHub request no longer leaks its connection. The body was left unclosed on every non-2xx path, so each failure opened a fresh connection instead of reusing the pooled one. It bit hardest where failures arrive in bulk: a wall of 403s at a rate limit, or a repeated 401 on an expired token

## [0.1.24] — 2026-08-10

### Fixed

- A pull request's head branch name can no longer run commands on checkout. `:Differ pr checkout` handed it to `git fetch` as a positional argument, and git reads one beginning with `-` as an option rather than as a ref: a branch named `--upload-pack=<command>` had its value run through a shell. Branch names are now checked against git's own ref-name rules before any git call. A `--` separator is not the fix here, since it would turn the `checkout` that follows into a pathspec restore
- Staging a hunk at the end of a file with no trailing newline no longer corrupts the index. The `\ No newline at end of file` marker attaches to a line, and a zero-context hunk has none on the side that owns the terminator, so it was dropped: appending to such a file staged its last two lines merged into one, and `git apply` reported success. The hunk is widened by the line that owns the terminator, the way git's own diff does it, and deleting a file's tail is the mirror. Any file without a final newline was affected, which editors and generated files produce routinely
- `:Differ pr checkout` works on a pull request from a fork. A cross-repo PR's head branch lives on the contributor's own repository and never reaches `origin`, so fetching it by name failed outright with `couldn't find remote ref`. It falls back to `refs/pull/<number>/head`, the ref `origin` does publish for such a PR, and lands on a local branch named for the head ref. An existing local branch of that name is checked out as it stands rather than moved, so nothing on it is lost

## [0.1.23] — 2026-08-10

### Added

- `s` and `u` stage and unstage a deleted file from the diff view, by the same wholesale `git add` staging a new file already used; only the panel could do it before. `X` still restores the file rather than removing it

### Changed

- `s` and `u` walk the review by what is left to do rather than by position: on through the file, back round to whatever sits behind the cursor, then the next file holding anything on that side, cycling past the ends of the list and skipping files with nothing to do. Entering a file partway down used to strand every hunk above the cursor, with `s` reporting `no more hunks to stage` while plenty still was. `S` and `U` take the same walk

### Fixed

- Staging a hunk with an earlier one left unstaged puts it where it belongs. Only one side of a one-hunk patch's `@@` header was shifted onto the index, and git falls back to the other when the first has no lines to match on: a staged insertion landed at a worktree line number, and every later hunk in the file then failed against an index it no longer matched. Unstaging or reverting a pure deletion is the mirror, and applied cleanly in the wrong place rather than failing
- `:Differ` opens the unstaged side of a file changed on both sides. An `MM` file lists under Staged and Unstaged at once and the Staged row renders first, so opening from the file landed on the `HEAD`↔index diff and read the cursor's worktree line as an index line: it was context there, and the view snapped to whichever hunk happened to be nearest. It now takes the unstaged row, the only pair those line numbers belong to, and holds the exact line and column you were on
- The file panel keeps its cursor on its own file across a list rebuild. Rows were restored by line number, so an entry leaving the list above the cursor slid a neighbour into its place and silently moved the selection to a different file: `]f`/`[f` then stepped from the wrong one and the winbar counted it. Rows are anchored by identity now, following a file that moves between sections, and `i` no longer scatters the cursor when it reflows the list either
- Staging a file's last unstaged hunk moves the diff onto its staged side. The view stayed frozen on an index↔worktree pair that git no longer had anything in, until you navigated away and back; it follows the file across now, carrying the line you staged from rather than dropping you on the first hunk. Unstaging the last staged hunk still stays put, since that is what lets `s` re-stage it in place. Where a file's whole change is a single hunk this leaves you on the staged pair, so `X` there reverts the index and worktree together instead of refusing
- A staging op git refuses says so, rather than passing for one that worked. Staging, unstaging and `X`'s discard threw git's exit status away, so nothing distinguished a refused `git add` from a successful one: staging a new or deleted file from the diff marked the hunk and painted it staged over a change git never took. Discarding a staged add also stops short of deleting the file when the unstage before it fails, which used to leave the index holding an add for a file no longer on disk
- `s` and `u` carry on past a file that went clean under the session rather than stopping on it. Opening a file that was committed or checked out elsewhere refreshes the list and says so instead of showing a diff, but the walk counted that as having moved: it announced there was nothing left to stage while other files still held hunks, and `u` reached for the last hunk of a view that had not changed. The selection is dropped when its own file leaves the change set too, which is what made the next `s` report wrapping round a list it had not reached the end of

## [0.1.22] — 2026-08-07

### Changed

- The word-level diff is faster on large hunks and long lines. Lines are tokenised once per pass rather than once per comparison, and the tokens shared at the head and tail of a pair are matched without reaching the LCS grid. A 1000-line rewrite renders in under a second where it took eleven, and a 50KB minified line in hundredths of one where it took ten

### Fixed

- A diff of a generated file no longer exhausts memory. Both word-diff grids stop at a million cells and fall back to whole-line highlighting; hand-written code never approaches that, but a regenerated JSON or CSV fixture can ask for billions
- `de` opens the file you asked for. The buffer lookup treated its path as a file-pattern rather than a literal, so `a[1].lua` would open `a1.lua`, silently, and only after the session had been torn down. The same lookup refreshes a buffer after a revert, where it checked the wrong one and left stale content on screen. Paths now match by name, symlinks included
- `:Differ sidecar stop` stops the sidecar. The binary traps `SIGTERM` only to cancel a context that its blocking read of stdin never observes, so the signal left the process running until nvim exited; it is now shut down by closing stdin. Stopping and immediately reissuing a request no longer strands a process either
- The cursor keeps its column when a diff opens, and when the worktree watcher re-sources it after a `:w`. It landed on the right line but at the start of it. The column is carried only where the landing is exact, since snapping to the nearest hunk moves you to a different line

## [0.1.21] — 2026-08-05

### Added

- `X` reverts the hunk under the cursor in the diff, the hunk-level counterpart to the panel's file-level discard. It confirms first, since unlike `s`/`u` it destroys the change rather than moving it between the index and the worktree: an unstaged hunk is dropped from the worktree, a staged one from the index and worktree together. Where a file's whole content is one hunk the confirm names the consequence instead of counting hunks, so reverting a new file says it deletes it and reverting a deleted file says it restores it. The frozen diff is spliced in place rather than re-read, so the cursor stays where the hunk was; when a revert leaves the file with no changes at all the panel moves you to the next one. Deleted files revert without gaining hunk staging, so `s`/`u` still refuse there

### Changed

- `context` defaults to the whole file rather than 10 lines, so a diff opens with no folds in it and reads as the file it came from. Folds were always created open, so nothing was ever hidden, but the fold markers still broke the file up on sight for no gain. The threshold is still there for anyone who wants it, through `context` in `setup()`, `:Differ context <n>`, or `d-`
- `d-` narrows away from whole-file context instead of doing nothing. There is no finite threshold to decrement from `math.huge`, so the first step down seeds 10 and narrows a line at a time after that; `d=` at whole-file stays a no-op, since there is nothing wider to reach
- An uncommitted session ends itself once its file list empties, rather than leaving an empty panel beside a diff of a file that is now clean. The change set can empty under you from either side: the last change reverted or discarded in differ, or a commit, checkout or stash from another pane. Either way the session closes and returns you to the tab you opened it from. Rev-pair sessions never reload their list, so they are untouched
- A hidden file panel (`dd`) keeps refreshing with the worktree. It is still a live session driving a visible diff, so refreshes now track whether the session exists rather than whether the sidebar is shown; a revert with the sidebar hidden hands the diff on to the next file instead of stranding it

### Fixed

- A staging key pressed in the file panel no longer tears down an in-progress hunk review in the diff. `s`/`u`/`S`/`U`/`X` write the index like their diff-window counterparts, but didn't re-baseline the change signature that tells differ which git movements are its own, so the watcher read the write back as an outside change and re-sourced the frozen diff: the in-place staged marks were lost and the diff collapsed to whichever side survived. Every list reload now records that state, whatever drove it
- The diff window no longer strands on a file that went clean outside differ while other changes remained. There was nothing to re-source it to, so it kept showing a diff of a file now identical to HEAD, and since it never moved on, no later refresh could recover it; it now hands over to the nearest surviving change, without stealing focus
- `R` in the panel re-sources the diff as well as the file list, matching what the watcher does. It's the manual counterpart, pressed because something changed outside differ, so reloading only the list left the diff stale
- A file discarded from the panel no longer leaves its own buffer showing the discarded content. Nvim doesn't reload a buffer on a window switch, so the stale text sat there until something forced a check; differ now runs a `checktime` on the file it rewrote, which leaves a buffer with unsaved edits alone
- The diff's `g?` lists the staging and revert keys per file rather than per session, so a file that can't stage by hunk no longer advertises `s`/`u`

## [0.1.20] — 2026-08-05

### Added

- A vimdoc: `doc/differ.txt`, generated from the README, so `:help differ` works
- In-buffer session keys, so the things you do inside a session no longer need a global launcher: `dc` ends it (routing to the merge, PR or local session), `dd` toggles the file panel, `dl` flips the layout. `dc` binds on the diff, panel and history; `dd` on the diff and panel; `dl` on the diff, the only surface that owns a layout
- `gS` and `gD` submit and discard a PR review from the diff or panel, so a review can be finished without leaving the files. Capitalised to keep the lowercase `g` family for thread and comment actions; each action's own prompt (the verdict picker, the discard confirm) is the guard

### Changed

- **Breaking:** the merge tool's drop-conflict key moves from `dx` to `<leader>cx`, so the whole choose family shares one prefix. Override `keymaps.choose_none` to keep `dx`
- **Breaking:** `q` no longer closes the merge tool. The result buffer is the real worktree file and stays editable, so `q` is left to native macro recording; `:Differ close` ends the session. `q` is now unbound on every differ surface except the PR overview, where it still drops back into the review
- `:Differ pr review` (and `r` on the overview) is start-or-resume: with a draft already pending it reattaches instead of refusing, and lands on the first file not yet marked viewed, since resuming asks what is left to review. On a thread row that anchor wins and the cursor stays there
- The panel and history cheatsheets are generated from the resolved keymaps rather than hardcoded, so `g?` shows your keys after a `keymaps` override. An action set to `false` drops its row instead of rendering `false`
- The documented launcher spec covers only the entry points that cannot be buffer-local (`:Differ`, `base`, `log`, `pr list`, `pr <n>`); everything else it used to bind now has an in-buffer key

### Fixed

- The file panel's `g?` lists the session's own maps (the PR viewed nav and review verbs), which bind through the extra-keymaps seam and were never shown

## [0.1.19] — 2026-08-04

### Added

- A `diff4` merge layout (`merge.layout = "diff4"`), adding a base column with the common ancestor above the result. `<leader>cb` takes base in either layout, so the layout is about seeing what you're taking, not being able to take it
- Base recovery under git's default `merge.conflictStyle`, which writes no base into the markers: differ re-merges the stages in diff3 style and maps those regions onto the worktree conflicts, so take-base works without `zdiff3`. Where the mapping can't be trusted the base pane says why (`no common ancestor` on add/add, `none for this conflict` otherwise) and take-base is refused rather than emptying the block

### Changed

- The merge tool's base column is a config preference (`merge.layout`) rather than a per-invocation argument: `:Differ mergetool diff3_mixed` is gone, and the sole argument to `mergetool` is always a path

## [0.1.18] — 2026-07-13

### Added

- A PR overview page: the conversation timeline plus code threads rendered as boxed units (a left-spine box with a top-rule header, spine body rows, and a reply-count footer) that carry their diff hunk inline. The hunk tail is capped (keeping the `@@` header and an elision marker when trimmed), tinted with the diff's own +/- line colours, and treesitter-highlighted from the marker-stripped source rather than the page buffer. `]t`/`[t` hop between thread boxes
- Enter the review straight from an overview thread: `<CR>`, `e`, or `r` on a thread row open the review at that comment's file and line, landing on the comment with no file-stepping
- A review to overview round-trip: `go` pops from the review back to the overview, and `q` drops back into the review where you left off, restoring the stashed diff position and the overview's own cursor on the hop back
- `df` edits the real file in an in-review split on the pinned-blob diff; `de` opens a zoom tab to edit and returns to the review on close
- A floating keymap cheatsheet (`g?`) on the overview page, advertised by a `help: g?` header hint

### Fixed

- `:Differ log` now supersedes a live panel when it opens over one, instead of stacking a history session on top of it
- `q` on the overview dismisses the page only; `esc` no longer closes it (too easy to fumble). Window close on teardown is guarded so the kept window is spared the view-teardown buffer wipe
- The reused overview buffer is wiped on teardown so a stale `ctrl-o` jump can't resurface a dead page ("no PR url"); `ctrl-o` back onto the overview re-enters it live via a view `on_repurpose` hook
- Zoom-edit now looks up its buffer exactly and scopes its augroup per view, so a second zoom-edit can't attach to the wrong buffer

## [0.1.17] — 2026-07-09

### Changed

- Internal: a gated `lua_ls` type-check in CI, pinned and cleaned, with nilable session/rev/pcall types narrowed across the runtime (no behaviour change)

## [0.1.16] — 2026-07-08

### Fixed

- Content-bearing git reads are now byte-true instead of newline-normalised, so CRLF files stage and diff correctly; worktree-side reads run through git's own clean filter (eol conversion, text attrs, custom filters) so hunk staging compares against the bytes `git add` would store. Gated on a CR byte in non-binary content, leaving LF-only content untouched
- The checks panel replaces the deprecated `nvim_buf_add_highlight`

## [0.1.15] — 2026-07-05

### Changed

- Aligned PR notify wording and level: the checks float's "no url" case now warns, matching the other "no url to act on" guards, and the thread guards drop the redundant "review" qualifier ("no thread on this line"), matching the wording used elsewhere in the PR diff

## [0.1.14] — 2026-07-05

### Fixed

- `:Differ` and `:Differ <rev>` now also close a live `:Differ log`/history session when superseding, not just a live panel. Left dangling, the orphaned session made `goto_hunk` in an unrelated new diff view read its stale singleton and refuse to cross file boundaries on `]c`/`[c`
- Manually closing a fold with `zc`/`zm` now survives a context change (`d-`/`d=`): folds are keyed by the fixed hunk-boundary index they sit at, rather than their position in the fold list, so a closed fold's identity, and its closed state, no longer shifts when a neighbouring fold appears or disappears at the new context
- On `]c`/`[c` overflow in `:Differ log <range>`, hunk navigation now steps to the next/previous file within the current commit instead of just notifying and stopping; it still stops at the commit boundary itself, which stays `]f`/`[f`'s job
- `:Differ log` and `:Differ log <range>` are now idempotent like `:Differ <rev>`: reinvoking over a live session supersedes it (closes the old one, opens the new) instead of just closing it and dropping the new request on the floor
- History commit-edge, merge conflict-exhausted, and panel wrap-around navigation now notify explicitly instead of silently no-opping

## [0.1.13] — 2026-07-05

### Added

- `require("differ").goto_hunk(direction, opts)` takes an optional `opts.fallback`, run when hunk navigation would otherwise just notify at a first/last hunk or in-history commit boundary. Lets a caller extend that boundary behaviour, e.g. stepping to the next/previous file during a log/history session, without changing the default

## [0.1.12] — 2026-07-05

### Fixed

- Untracked files now count their real lines as additions in the panel's `--stat` totals and per-file `+N` counts, instead of a hardcoded `0/0`. An untracked file has no old side to diff against, so every line in it is genuinely an addition; binary content still counts as `0`, matching how binary tracked changes have always been reported

## [0.1.11] — 2026-07-04

### Fixed

- Untracked files no longer silently drop out of rev-pair diffs against the worktree (branch total `<a>...`, `:Differ <rev>`). `git diff` never lists them regardless of the refs passed to it, so the panel now unions in `git ls-files --others --exclude-standard` alongside the diffed set, with `?` status and 0/0 counts, matching the default view's Untracked section

## [0.1.10] — 2026-06-30

### Added

- A dashed filler row fills the empty side of a split-layout hunk (an inserted/deleted block with nothing on the opposite side), so it reads as "no line here" instead of a blank void, matching the native vimdiff look
- Diff buffers now carry a private `differdiff` filetype instead of the source file's, so foreign `FileType <lang>` autocmds (LSP, linters, semantic tokens) never attach to a throwaway `differ://` buffer. The source filetype is stashed in `b:differ_filetype`; `differ.lualine` ships a drop-in for lualine's filetype component that reads it (with a devicon), falling back to the native filetype everywhere else

### Fixed

- Jumping to the real file (`de`) a second time no longer throws `E37` when that buffer is already current and has unsaved changes; it switches to the already-loaded buffer instead of forcing a disk reload

## [0.1.9] — 2026-06-28

### Fixed

- Opening a modified binary file (e.g. a changed gif/mp4) no longer crashes the editor. Its content was read as raw bytes, split on stray `0x0a` bytes into pathological pseudo-lines, and fed through the O(n·m) word-diff pairing, exhausting memory until nvim was killed. Binary content is now detected (a NUL byte in the first 8kb, git's own heuristic) and the diff is skipped: the renderers show a "Binary file not shown" placeholder, the git frontend still opens the entry despite zero hunks, and the winbar reads "binary"

## [0.1.8] — 2026-06-28

### Added

- The merge tool advances through conflicts on `:w`: once a file's markers are gone it stages and opens the next conflicted file, reporting done and closing (back on the invoking tab) once none remain. `:Differ close` stops after the current file
- The merge result buffer disables in-buffer markdown rendering (render-markdown.nvim) for the session, since a `.md` result was otherwise read as prose and the conflict marker runs concealed as nested block-quotes; restored on close
- Panel `gg`/`G` now just move the cursor to the first/last visitable file row without opening it (`<CR>`/`o` opens the row under the cursor)
- Log panel commit-aware navigation: `]]`/`[[` step between commit headers, `gg`/`G` jump to the first/last commit, `O`/`C`/`c` expand/collapse commits, none of which open a diff on landing
- Bare `:Differ log` with no real file in the current buffer now shows the full HEAD history instead of warning
- `:Differ panel` toggles the sidebar in place; a bare `:Differ` re-opens it
- The panel footer shows `diff --stat` totals and fits the file-name column to the longest name

## [0.1.7] — 2026-06-24

### Added

- `:Differ panel <pos>` repositions a live `:Differ log` sidebar in place instead of spawning a second, overlapping session; a bare `:Differ panel` over a live log session is now a no-op + notify rather than opening a worktree diff on top of it
- A dedicated `history` config table (`position`/`height`/`width`, defaulting to the bottom edge) that the log openers read
- The hunk-counter marker in the diff winbar renders the nerd-font git-diff glyph when `nvim-web-devicons` is present, falling back to the plain diamond otherwise
- `:Differ log` reworked: defaults to the bottom strip (the wide sha/date/author/subject row fits on one line there); left/right positions render two lines per commit instead, clipping at the window edge with no ellipsis. `K` floats the full commit message plus author/date/hash
- `:Differ` (the worktree-status panel) now lands on the first unstaged file rather than the first changed file, skipping a Staged section with nothing left to review; falls back to the first visitable file when everything is staged

### Fixed

- Refuse to stage a file when a formatter has reindented its conflict markers: a `BufWritePost` check detects an indented `<<<<<<<`/`>>>>>>>` region and bails out of the `git add` with a one-time warning, guarding against the column-0 parser silently reading zero conflicts
- Hunk staging no longer corrupts the patch when applied after an earlier staged deletion. `patch.hunk` shifted both `@@` starts by the staged-hunk offset; under `--unidiff-zero` git relocates a single zero-context hunk by content and reads only one side's start, so a net-negative offset could drive the unused side below zero and git would reject the patch as corrupt. Now only the located side shifts per direction, leaving the other at its frozen, always-non-negative line number

## [0.1.6] — 2026-06-24

### Added

- Staged hunks now paint as a dimmed deep diff (same-hue add/delete line and word spans, well under the live weights) instead of a flat muted background, so a staged hunk still shows what changed while reading as set aside. The cursor-line tint stays lifted above the staged fill so the focused line still lights up, and repaints after a stage/unstage toggle

### Fixed

- Opening a diff (or single-file `:Differ log`) on the file you're already in now lands the cursor on the exact line you were on, instead of snapping to the nearest hunk's top. A cursor on unchanged context still falls back to the first hunk. For history, only the first commit shown holds the line; later commit steps land on the first hunk since older content no longer maps to it

## [0.1.5] — 2026-06-23

### Added

- A `g?` keymap cheatsheet on the merge result buffer, matching the panel, history, and diff views
- `cursorline_tint` config option (default on): the cursor line now paints in a stronger shade of its own add/delete colour instead of a neutral overlay, so the change kind reads under the cursor

### Changed

- The diff view now opens directly on the first hunk rather than one line above it, since the cursor-line tint keeps the hunk's colour visible under the cursor

### Fixed

- The merge result buffer widens `timeoutlen` to a 1s floor while focused (restored on leave/close) so the multi-key conflict chords (`<leader>co`/`ct`/`cb`/`ca`, `dx`) don't drop under a short global `timeoutlen`
- The merge result buffer opts out of format-on-save (`vim.b.disable_autoformat`) for the session, since a formatter running on `:w` could choke on or mangle unresolved conflict markers

## [0.1.4] — 2026-06-23

### Fixed

- Panel fold state is now scoped per section rather than shared globally by bare directory path, so a directory name present in two sections (e.g. an untracked `src/` and an unstaged `src/`) no longer collapses both from a single toggle. The cursor is also re-anchored to the toggled directory row after re-render instead of being restored by absolute line number, which could land it in the footer once rows above it disappeared

## [0.1.3] — 2026-06-23

### Added

- Floating keymap cheatsheet (`g?`) on the diff window and the in-review edit window, alongside the panel and history surfaces that already had it. The cheatsheet rows come from the live keymaps, so a configured `lhs` shows correctly, and it lists only the keys actually bound for the active source (staging, edit-in-review, and the session's extra maps such as the PR unviewed nav and thread/comment verbs)
- File-targeted diff verbs from the panel: `de` (go to the real file) and `df` (edit the real file in review) act on the file row under the cursor, opening it first so they operate on it rather than the last-shown diff
- The float help renderer extracted to a shared `differ.ui.help` module reused by the panel, history, and diff surfaces, with a configurable title and one blank row of padding above and below the keymap rows

### Changed

- The staging-review navigation now notifies at the change-set boundary instead of stopping silently. `s`/`u` past the last/first hunk and `S`/`U` past the last/first file echo "no more hunks/files to stage/unstage" when there is nowhere left to step. `step`, `goto_file`, and `step_file` now return whether they actually moved, which the hunk-nav and review callers key off (replacing the old before/after path comparison)
- The diff view now opens one line above the first hunk so the hunk is visible with a line of context, rather than landing directly on it

## [0.1.2] — 2026-06-23

### Added

- Directory and section staging in the panel: `s` / `u` / `X` act on a directory row (every file beneath it, scoped to its section) and on a section-header row (every file in that section). The header case is the only group target when a section's files share a deep prefix the tree strips to a subtitle, leaving no directory row. `S` / `U` stay global
- Panel navigation keymaps: `gg` / `G` jump to the first / last file; `]]` / `[[` step between sections

### Changed

- Pure renames now open instead of reporting "no changes". A rename (`R`/`C` with no content edit) diffs to zero hunks, so selecting one previously never opened; the view now opens for renames and renders the moved file. Initial open (`:Differ`) and edge jumps (`[[` / `]]`) skip content-less renames and land on the first file with a real diff, while untracked files (zero numstat counts but full content) are still visited
- Renamed the GitHub owner to `undont` across the repo, badges, and plugin spec; old paths redirect for a while so existing clones keep working
- Updated the licence copyright holder to `undont`
- Refreshed the README keymaps and added a vhs demo recording

## [0.1.1] — 2026-06-20

### Added

- `command_alias` config (default `nil`): a string or list of strings (e.g. `"D"` or `{ "D", "Df" }`) that registers extra ex-commands routing to the same dispatcher as `:Differ`, so `:D HEAD~1` or `:D log` work. Completion is name-agnostic (keyed off token position), so aliases get full subcommand and rev completion. An invalid name (Vim requires an uppercase-leading user-command name) warns via `vim.notify` rather than aborting setup

## [0.1.0] — 2026-06-20

Initial release. One renderer drives local diffs, file history, staging, PR review, and merge conflicts, so every surface behaves like the same tool.

### Diff engine & rendering

- Stacked dual-rail layout: one scroll surface with old and new lines interleaved per hunk and both line numbers in the gutter via `statuscolumn`
- Side-by-side layout from the same hunk model, switchable at runtime as a pure re-render
- Word-level intra-hunk highlighting rendered as a same-hue background block, with whitespace-only spans dropped and order-aware similarity pairing for word-diff lines
- Treesitter syntax on by default, so a diff reads like source rather than a grey block
- Real buffer lines for code, so search, yank, and motions work; the hunk model is canonical and the buffer is a projection of it
- One diff engine (`vim.diff()`, histogram) shared by every source
- Split rows aligned by similarity, so a mid-hunk insertion opens filler in place
- A full-width cursor-line overlay painted above the diff backgrounds; configurable context expansion (more / less context)

### Command grammar & sessions

- `:Differ [revspec]` with a git-mirroring grammar: bare (`HEAD` vs worktree), `<rev>`, two-dot `<a>..<b>`, three-dot `<a>...<b>` (merge-base), `<a>...` (branch total vs worktree), and `<a> <b>`
- `:Differ base` and `:Differ log base` shortcuts
- `:Differ <rev>` is idempotent: re-opening reopens over a live session
- HEAD re-read per source build, so a branch switch updates the statusline label
- Sessions end when the diff, panel, or compose window is navigated away

### File panel & staging

- Persistent sidebar with the changed-file tree, status icons, +/- counts, and tree / name listing modes
- Hunk-level and file-level staging, with the panel staging at file level and the diff view at hunk level
- Readable at depth: pinned diffstat, name truncation, deep-prefix subtitle, and fold operations
- Panel sidebar toggles in place instead of ending the session; the diffstat stays next to the tree on full-width top/bottom panels
- The diff cursor holds near its hunk across an external refresh

### Edit in review

- Edit the diffed file in place and write it back, with the diff cursor's column carried to the real file on `de` / `df`
- Editing in review is blocked on `<rev>` versus worktree opens (where there is no single writable file)

### File history

- File history for single files and branch ranges, walked commit-by-commit, each step a diff through the same engine
- Concurrent blob fetches and pinned-sha fast paths (pinned shas skip PR refs)

### PR review (Go sidecar)

- A supervised Go sidecar owns the GitHub API: stdio framing, a hello handshake, and restart-backoff supervision, so opening a PR or posting a review doesn't block the editor and results are cached between calls
- PR picker, typed client, and file navigation
- Inline review-thread overlay with thread/comment gestures: `gc` collapse, `]t` / `[t` thread nav, `gr` resolve, and a split-layout peek float showing comment times; the resolved tag sits on the footer rule in green and the peek float hides when focus leaves the diff columns
- Review-authoring loop: pending-review drafts, commenting, submit / discard, delete-comment, and immediate posting that honours the one-pending-review rule; the active draft state shows in the diff winbar
- Per-file viewed-state: `<Tab>` toggle, `]u` / `[u` nav, and neighbour prefetch
- CI checks view and PR lifecycle verbs (merge, checkout, ready / draft, close), grouped by what they act on
- An ISO-8601 timestamp parser for the timeline; a minimal PR overview page and timeline

### 3-way merge tool

- Reads merge-conflict stages and parses conflict markers into a 3-way model, carrying the `|||||||` / `=======` lines and ref labels through the parse
- Lays out the base / ours / theirs columns through the n-column renderer with conflict navigation, locating each side's slab and folding the unchanged spans
- Resolves conflicts in place and writes / stages on save; per-side colour, input sync, and raw editable markers
- Bare `:Differ` routes to the merge tool mid-conflict; result-buffer diagnostics are cleared rather than merely hidden

### Security

- Server-side `expected_head` TOCTOU guard on mutating PR actions

### Tooling & release

- Prefix-driven auto-tagging and release notes, a PR-title check, and version stamping via ldflags
- Build-on-install sidecar via the `make go-build` build hook (no prebuilt binaries)
