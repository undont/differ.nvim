-- highlight group definitions for diff lines, word-level spans, threads, and the
-- file panel. structural groups are plain links; the panel's status + count groups
-- carry a semantic palette (green add / yellow modify / blue rename / orange conflict /
-- red delete) derived from the active theme with hex fallbacks, mirroring the user's
-- diffview/octo colours. the diff line + word backgrounds are set tones, one set for
-- light text and one for dark. all are set with `default = true` so explicit user overrides
-- win, and re-applied on `ColorScheme` and on a 'background' change so theme switches propagate

local M = {}

-- a file row's status letter -> its group
---@type table<string, string>
M.STATUS = {
    A = "differPanelAdd",
    M = "differPanelModify",
    D = "differPanelDelete",
    R = "differPanelRename",
    C = "differPanelRename",
    T = "differPanelModify",
    U = "differPanelUnmerged",
    ["?"] = "differPanelUntracked",
}

-- static links: body diff layers and structural panel chrome
---@diagnostic disable-next-line: undefined-doc-name
---@type table<string, vim.api.keyset.highlight>
local LINKS = {
    -- thread overlay: all thread groups (range background, panel-tinted chrome,
    -- meta, body) ride the palette + theme bg in thread_groups
    -- our own cursor-line overlay: CursorLine is low-priority when it has no
    -- foreground (`:h hl-CursorLine`), so it loses to the diff line backgrounds; we
    -- repaint it as a char-level extmark above them. links to CursorLine to track the theme
    differCursorLine = { link = "CursorLine" },
    -- split's row-padding: a meta/filler row opposite an inserted or deleted block.
    -- a dashed fill marks the side that has no line here, the native-vimdiff look, so
    -- the gap reads as "absent on this side" rather than an empty void. dim like NonText
    differFiller = { link = "NonText" },
    -- neutral fallback for a staged line with no add/delete kind; kinded staged lines
    -- use the dimmed deep-diff groups (differStagedLine{Add,Delete}/Word*) instead
    differStagedLine = { link = "CursorLine" },
    -- file panel chrome
    differPanelHeader = { link = "Title" },
    differPanelRoot = { link = "Directory" },
    differPanelHelp = { link = "Comment" },
    differPanelOperation = { link = "WarningMsg" },
    differPanelContinue = { link = "Special" },
    differPanelDir = { link = "Directory" },
    -- the open file's name
    differPanelOpen = { link = "Type" },
    -- dimmed "·parent/" trailer after a basename in the name listing
    differPanelContext = { link = "Comment" },
    -- history panel commit rows: the author column (sha reuses differPanelDir,
    -- the date reuses differPanelHelp, the counts reuse the panel count groups) and
    -- the ref-decoration tag in branch-range mode
    differHistoryAuthor = { link = "Identifier" },
    differHistoryRef = { link = "Special" },
    -- the commit details float's subject and stat totals
    differHistoryHeading = { bold = true },
    -- overview page: the title rides the theme Title; the meta/body/verdict/author
    -- groups are palette-derived in overview_groups
    differOverviewTitle = { link = "Title" },
}

-- the first defined fg among `groups`, else `fallback` (a 0xRRGGBB int). lets the
-- palette ride the theme (e.g. green from `Added`/`GitSignsAdd`) yet still render
-- on bare themes that define none of them
---@param groups string[]
---@param fallback integer
---@return integer
local function fg_of(groups, fallback)
    for _, name in ipairs(groups) do
        local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
        if ok and hl and hl.fg then
            return hl.fg
        end
    end
    return fallback
end

-- mix `top` over `base` by `alpha` (0..1); both 0xRRGGBB ints, arithmetic only so
-- there's no bit-op dependency
---@param top integer
---@param base integer
---@param alpha number
---@return integer
local function blend(top, base, alpha)
    local function chan(shift)
        local t = math.floor(top / shift) % 256
        local b = math.floor(base / shift) % 256
        return math.floor(b + (t - b) * alpha + 0.5) % 256
    end
    return chan(65536) * 65536 + chan(256) * 256 + chan(1)
end

-- hue in degrees, saturation and lightness 0..1, to a 0xRRGGBB int
---@param h number
---@param s number
---@param l number
---@return integer
local function hsl(h, s, l)
    local a = s * math.min(l, 1 - l)
    local function chan(n)
        local k = (n + h / 30) % 12
        return math.floor((l - a * math.max(-1, math.min(k - 3, 9 - k, 1))) * 255 + 0.5)
    end
    return chan(0) * 65536 + chan(8) * 256 + chan(4)
end

-- WCAG relative luminance of a 0xRRGGBB int, 0..1
---@param colour integer
---@return number
local function luminance(colour)
    local function chan(shift)
        local c = math.floor(colour / shift) % 256 / 255
        return c <= 0.04045 and c / 12.92 or ((c + 0.055) / 1.055) ^ 2.4
    end
    return 0.2126 * chan(65536) + 0.7152 * chan(256) + 0.0722 * chan(1)
end

-- WCAG contrast ratio, 1..21
---@param a integer
---@param b integer
---@return number
local function contrast(a, b)
    local la, lb = luminance(a), luminance(b)
    return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05)
end

-- the page assumed for each shade where a theme sets no `Normal` bg, as a transparent one
-- doesn't
local PAGE = { dark = 0x14161b, light = 0xffffff }

-- the shade of page `Normal` text reads better on. measured from the fg because a theme can
-- leave 'background' at the wrong value
---@return "dark"|"light"
local function page_shade()
    local fg = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).fg
    if not fg then
        return vim.o.background
    end
    if contrast(fg, PAGE.dark) >= contrast(fg, PAGE.light) then
        return "dark"
    end
    return "light"
end

---@return integer
local function page_bg()
    return vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg or PAGE[page_shade()]
end

-- semantic status palette, resolved against the current theme. GitSigns groups
-- come first because that's where themes (and the user's diffview config) keep the
-- vivid git colours; `Added`/`Changed`/`Removed` are often duller or unset. order
-- and fallbacks mirror the user's diff-highlights.lua so the panel matches diffview
---@return table<string, integer>
local function palette()
    return {
        green = fg_of({ "GitSignsAdd", "Added", "diffAdded", "String" }, 0xa6e3a1),
        yellow = fg_of({ "GitSignsChange", "Changed", "diffChanged", "WarningMsg" }, 0xf9e2af),
        red = fg_of({ "GitSignsDelete", "Removed", "diffRemoved", "ErrorMsg" }, 0xf38ba8),
        blue = fg_of({ "Function", "Directory" }, 0x89b4fa),
        orange = fg_of({ "Number", "Constant" }, 0xfab387),
        grey = fg_of({ "Comment", "NonText" }, 0x6c7086),
    }
end

-- map the panel's status/count groups onto the palette (status letters,
-- "Status presentation", and the right-aligned +N -M counts)
---@param p table<string, integer>
---@diagnostic disable-next-line: undefined-doc-name
---@return table<string, vim.api.keyset.highlight>
local function status_groups(p)
    return {
        differPanelAdd = { fg = p.green },
        differPanelModify = { fg = p.yellow },
        differPanelDelete = { fg = p.red },
        differPanelRename = { fg = p.blue },
        differPanelUnmerged = { fg = p.orange },
        differPanelUntracked = { fg = p.green },
        differPanelCountAdd = { fg = p.green },
        differPanelCountDelete = { fg = p.red },
        -- the staged-hunk gutter glyph: green for "in the index"
        differStagedSign = { fg = p.green },
        -- a hunk touching staged content the whole change can't show, in the staged cell
        differHiddenSign = { fg = p.orange, bold = true },
        -- the gutter glyph on a line its side ends on with no newline after it: the
        -- changed colour, since that ending is what changed
        differNoEol = { fg = p.yellow },
        -- the merge result winbar's index state: a file still to stage, and one staged
        differMergeUnstaged = { fg = p.orange },
        differMergeStaged = { fg = p.green },
        -- the winbar badge on a view that isn't the whole change
        differViewBadge = { fg = p.green, bold = true, reverse = true },
    }
end

-- thread overlay groups: every chunk sits on a faint panel tint so the comment
-- block reads as a non-code overlay (the jetbrains look), not more code. the chrome
-- (spine + header/footer rules + author) is state-coloured: open active (blue),
-- resolved receded (grey), pending draft (orange); meta is dim; body keeps the normal
-- fg. all share the one panel bg blended off Normal
---@param p table<string, integer>
---@diagnostic disable-next-line: undefined-doc-name
---@return table<string, vim.api.keyset.highlight>
local function thread_groups(p)
    local base = page_bg()
    local panel = blend(p.blue, base, 0.12) -- subtle blue-tinted panel
    return {
        differThread = { fg = p.blue, bg = panel },
        differThreadResolved = { fg = p.grey, bg = panel },
        differThreadResolvedTag = { fg = p.green, bg = panel }, -- the footer "✓ resolved" tag
        differThreadPending = { fg = p.orange, bg = panel },
        differThreadMeta = { fg = p.grey, bg = panel },
        differThreadBody = { bg = panel }, -- fg unset -> Normal, readable on the tint
        -- the diff winbar's pending-review badge: a bold warning yellow so the draft
        -- state stands out (no bg; it rides the winbar, not the panel tint)
        differReviewDraft = { fg = p.yellow, bold = true },
        -- the lines a range comment covers: the same blue family as the panel, a touch
        -- stronger so it reads over the diff bg, but far gentler than the old Visual link
        differThreadRange = { bg = blend(p.blue, base, 0.2) },
    }
end

-- overview page groups: the meta chrome is dim, the body keeps Normal, and the
-- verdict + author groups ride the palette (approved green, requested-changes orange,
-- author blue) so a review verdict reads at a glance. the title links Title in LINKS. a
-- code thread's inline diff hunk reuses the diff's own line tints for its +/- rows (so
-- it reads like differ's normal diff); only the @@ header + context need a group here,
-- receding to grey
---@param p table<string, integer>
---@diagnostic disable-next-line: undefined-doc-name
---@return table<string, vim.api.keyset.highlight>
local function overview_groups(p)
    return {
        differOverviewMeta = { fg = p.grey },
        differOverviewBody = {}, -- fg unset -> Normal
        differOverviewApproved = { fg = p.green },
        differOverviewChanges = { fg = p.orange },
        differOverviewAuthor = { fg = p.blue },
        differOverviewDiffContext = { fg = p.grey },
    }
end

-- merge-tool region backgrounds: one quiet tint per side so each conflict slab
-- reads as that version (ours green, theirs blue, base muted) and the result's
-- unresolved block stands out in the conflict orange. blended from the palette over the
-- editor bg, bg-only so native syntax shows through. the UX-polish slice
-- adds: active vs inactive intensities (the block under the cursor at full strength, the
-- rest faint), the ▌ input-slab sign, a stronger input body tint, and the resolved flash
---@param p table<string, integer>
---@diagnostic disable-next-line: undefined-doc-name
---@return table<string, vim.api.keyset.highlight>
local function merge_groups(p)
    local base = page_bg()
    local w, active, strong = 0.16, 0.28, 0.24
    return {
        differMergeOurs = { bg = blend(p.green, base, w) },
        differMergeTheirs = { bg = blend(p.blue, base, w) },
        differMergeBase = { bg = blend(p.grey, base, w) },
        differMergeConflict = { bg = blend(p.orange, base, w) },
        -- the conflict under the cursor: stronger per-side tint, colour at full strength
        differMergeOursActive = { bg = blend(p.green, base, active) },
        differMergeTheirsActive = { bg = blend(p.blue, base, active) },
        differMergeBaseActive = { bg = blend(p.grey, base, active) },
        differMergeMarker = { fg = p.grey },
        -- the ▌ input-slab gutter sign, fg per side
        differMergeSignOurs = { fg = p.green },
        differMergeSignBase = { fg = p.grey },
        differMergeSignTheirs = { fg = p.blue },
        -- stronger input-pane slab body so the conflicting lines pop out of the full file
        differMergeOursStrong = { bg = blend(p.green, base, strong) },
        differMergeBaseStrong = { bg = blend(p.grey, base, strong) },
        differMergeTheirsStrong = { bg = blend(p.blue, base, strong) },
        -- transient flash on the lines a take-this produced
        differMergeFlash = { bg = blend(p.yellow, base, 0.30) },
    }
end

local ADD_HUE, DELETE_HUE = 120, 0

-- { saturation, lightness } per layer, keyed by `page_shade`. a word patch differs from
-- its line mostly in saturation: moving its lightness towards the text costs contrast with
-- dim foregrounds such as comments
local TONES = {
    dark = {
        line = { add = { 0.32, 0.14 }, delete = { 0.38, 0.16 } },
        cursor = { add = { 0.24, 0.17 }, delete = { 0.28, 0.19 } },
        word = { add = { 0.55, 0.17 }, delete = { 0.55, 0.22 } },
        staged_line = { add = { 0.20, 0.12 }, delete = { 0.25, 0.13 } },
        staged_word = { add = { 0.40, 0.14 }, delete = { 0.40, 0.17 } },
    },
    light = {
        line = { add = { 0.50, 0.90 }, delete = { 0.75, 0.93 } },
        cursor = { add = { 0.30, 0.87 }, delete = { 0.35, 0.89 } },
        word = { add = { 0.60, 0.81 }, delete = { 0.80, 0.87 } },
        staged_line = { add = { 0.30, 0.93 }, delete = { 0.50, 0.95 } },
        staged_word = { add = { 0.42, 0.87 }, delete = { 0.60, 0.91 } },
    },
}

-- diff line and word backgrounds, bg-only so the syntax foreground shows through
---@diagnostic disable-next-line: undefined-doc-name
---@return table<string, vim.api.keyset.highlight>
local function diff_bg_groups()
    local tones = TONES[page_shade()]
    local function add(tone)
        return { bg = hsl(ADD_HUE, tone.add[1], tone.add[2]) }
    end
    local function delete(tone)
        return { bg = hsl(DELETE_HUE, tone.delete[1], tone.delete[2]) }
    end
    return {
        differLineAdd = add(tones.line),
        differLineDelete = delete(tones.line),
        differCursorLineAdd = add(tones.cursor),
        differCursorLineDelete = delete(tones.cursor),
        differWordAdd = add(tones.word),
        differWordDelete = delete(tones.word),
        differStagedLineAdd = add(tones.staged_line),
        differStagedLineDelete = delete(tones.staged_line),
        differStagedWordAdd = add(tones.staged_word),
        differStagedWordDelete = delete(tones.staged_word),
    }
end

-- each group as it read back after differ last set it. nvim drops the default flag on a
-- 'background' change, so the flag can't tell a default from a user override
---@type table<string, table>
local applied = {}

---@param name string
---@return table
local function read(name)
    local hl = vim.api.nvim_get_hl(0, { name = name })
    hl.default = nil
    return hl
end

-- set one group unless the user owns it. a default never replaces a set group, and a
-- 'background' change with no named colourscheme clears none, so differ's own needs `force`
---@param name string
---@param val table
local function set_default(name, val)
    local before = read(name)
    local ours = vim.tbl_isempty(before) or vim.deep_equal(before, applied[name])
    vim.api.nvim_set_hl(0, name, vim.tbl_extend("keep", { default = true, force = ours }, val))
    applied[name] = ours and read(name) or nil
end

-- (re)define all default highlight groups. `default = true` keeps user overrides
-- authoritative; the autocmds registered once by setup re-resolve the palette so it
-- tracks theme changes
local function apply()
    local p = palette()
    local groups = vim.tbl_extend(
        "error",
        {},
        LINKS,
        status_groups(p),
        diff_bg_groups(),
        merge_groups(p),
        thread_groups(p),
        overview_groups(p)
    )
    for name, val in pairs(groups) do
        set_default(name, val)
    end
end

-- the palette groups carry gui fg/bg and no cterm pair, so without termguicolors
-- every blended tint is dropped and the diff renders uncoloured (the plain links
-- above still ride the theme's cterm attributes). warn once rather than refusing:
-- nvim enables the option itself on any terminal it detects as 24-bit capable, and
-- one that genuinely isn't should still get a usable session
local warned = false

local function check_termguicolors()
    if warned or vim.o.termguicolors then
        return
    end
    warned = true
    vim.notify(
        "differ: needs 'termguicolors' for diff colours; without it the diff renders uncoloured",
        vim.log.levels.WARN
    )
end

local registered = false

function M.setup()
    apply()
    if not registered then
        registered = true
        local group = vim.api.nvim_create_augroup("differ.highlights", { clear = true })
        vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = apply })
        vim.api.nvim_create_autocmd("OptionSet", {
            group = group,
            pattern = "background",
            callback = apply,
        })
        -- a colorscheme or a late option file can still turn it on, so a setup() during
        -- startup asks after startup rather than now
        if vim.v.vim_did_enter == 1 then
            check_termguicolors()
        else
            vim.api.nvim_create_autocmd("VimEnter", {
                once = true,
                callback = function()
                    apply() -- OptionSet doesn't fire during startup
                    check_termguicolors()
                end,
            })
        end
    end
end

-- register the groups unless something already has. every ui surface calls this on
-- open, so a user who never called setup() still gets the palette rather than four
-- identically-rendered merge slabs; setup() itself stays a re-apply
function M.ensure()
    if not registered then
        M.setup()
    end
end

return M
