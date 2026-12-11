# Troubleshooting

Working out what's wrong, and the edge cases in how differ interacts with lazy-loading and other plugins. It lives here rather than in the README so that stays a reference rather than a FAQ.

## PR review fails

`:checkhealth differ` is the first thing to run. It reports the Neovim floor and `termguicolors`, git, the options you passed to `setup()`, the resolved sidecar binary and whether it completes a handshake, and whether a GitHub token is available. A sidecar that died during the session is reported there too, with the last thing it wrote.

`:Differ sidecar` is the narrower diagnostic. It tells a sidecar that couldn't be downloaded or built apart from a protocol mismatch or a `gh` auth failure, and it's the only thing that reports which binary is actually running. A `bin/differ-sidecar` built from older Go sources is skipped in favour of the download, but a `sidecar_bin` is used as given: the handshake only rejects one whose wire protocol has moved, so an otherwise-current sidecar fails later, as `unknown method` on the first call into something it doesn't have.

`:Differ sidecar stop` ends the supervised process; the next PR command starts a fresh one.

## The sidecar won't download

The first PR command downloads the sidecar for the plugin's version from the `sidecar-<hash>` GitHub release, where `<hash>` is in `lua/differ/sidecar/hash.lua`. It lands in `stdpath("data")/differ/sidecar/<hash>/differ-sidecar`, and only once its sha256 matches the release's `checksums.txt`; a checksum mismatch leaves nothing behind. Deleting that directory forces a fresh download.

A download fails when `curl` isn't on `PATH`, when GitHub can't be reached, or on a platform with no prebuilt binary (only linux and macOS on amd64 and arm64 have one). The error names the cause; the way round any of them is to [build from source](README.md#build-from-source) (`:h differ-installation-build-from-source`) or point `sidecar_bin` at a binary.

"the sidecar for this version isn't published yet" means no release exists for that hash, usually on a commit just ahead of its release build. differ then builds the sidecar itself with `make go-build` when Go and make are on `PATH` and the plugin directory is writable; otherwise run it by hand in a writable checkout, or use `sidecar_bin`.

## Review threads look stale

The sidecar memoises review threads for the life of the process and flushes them only on your own mutations, so a comment posted while you have the PR open won't appear until `:Differ cache clear`. File blobs are keyed by commit sha and can't go stale, so clearing those only costs a refetch.

## An option is ignored

An option that doesn't name a real key, or that carries a value outside a closed set (`panel.position = "middle"`), is reported once at startup and again by `:checkhealth differ`. differ still starts, and the value it can't honour falls back to its default.

## Reading the sidecar log

The sidecar logs to its stderr, which differ keeps rather than lets through to your terminal, so `:checkhealth differ` is where it surfaces: what a process said before it died, and what a running one has said since. The tail also comes with the error when a request fails on a sidecar that has just died. Nothing there carries your token.

## `command_alias` and lazy-loading

`command_alias` is registered by `setup()`, so it can't trigger differ's own load. If you lazy-load on `cmd = "Differ"`, the first `:D` of a session errors with `E464` before differ has loaded (it prefix-matches the `Differ` load stub).

Either list the alias in `cmd` as well:

```lua
cmd = { "Differ", "D" },
```

or skip `command_alias` and use a cmdline abbrev, which expands before the plugin loads so the name lives in one place:

```lua
vim.cmd [[cnoreabbrev <expr> D (getcmdtype() == ':' && getcmdline() ==# 'D') ? 'Differ' : 'D']]
```

## Statusline requires under lazy-loading

Requiring any `differ.*` module from your statusline config makes lazy load the whole plugin at startup, which defeats a `cmd` lazy-load. That includes `require("differ.lualine")`. Read `vim.b.differ_filetype` directly instead: it never triggers a load, works whether or not differ is loaded, and is simply absent on every other buffer.

## Format-on-save over conflict markers

The merge result buffer is the real worktree file, so a format-on-save would otherwise run over the conflict markers. The merge tool sets `vim.b.disable_autoformat` (conform's opt-out) for the session, so honour that flag in your `format_on_save` gate if you format on save.

If a formatter reformats the markers anyway, differ notices on save, refuses to stage the file, and warns once that the flag isn't being honoured.

## Signing prompts during `:Differ continue`

`:Differ continue` runs git in a floating terminal and points `GPG_TTY` at it, so with `commit.gpgsign` on a terminal pinentry or an `ssh-keygen` passphrase prompt draws there. A key held by gpg-agent's SSH support is the exception: its prompt goes to the terminal the agent started in. A GUI pinentry (pinentry-mac) or a cached passphrase avoids the prompt entirely.

## render-markdown.nvim in the merge result

The merge result disables in-buffer markdown rendering for the session so the conflict markers aren't concealed as block-quotes, restoring it on close.

## A statuscolumn plugin loaded after differ opened

differ's panel, history and PR overview turn off every column, `statuscolumn` included, and the diff buffers draw their own. A statuscolumn plugin set up while one of those windows is already open (for example, something lazy-loaded on `BufReadPre`) writes its column into every open window, over differ's. List `differpanel`, `differhistory` and `differdiff` in its filetype ignore list (statuscol.nvim's `ft_ignore`).
