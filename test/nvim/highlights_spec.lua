-- runs under headless nvim: the groups are set through nvim_set_hl, and the
-- termguicolors warning reads a real option. the module's warn-once state is
-- file-local, so each case reloads it

local function reload()
    package.loaded["differ.ui.highlights"] = nil
    return require("differ.ui.highlights")
end

-- run `fn` with vim.notify captured, returning the WARN messages it emitted
---@param fn fun(hl: table)
---@return string[]
local function warnings_from(fn)
    local real, seen = vim.notify, {}
    vim.notify = function(msg, level)
        if level == vim.log.levels.WARN then
            seen[#seen + 1] = msg
        end
    end
    local ok, err = pcall(fn, reload())
    vim.notify = real
    assert(ok, err)
    return seen
end

describe("highlights termguicolors guard", function()
    local saved

    before_each(function()
        saved = vim.o.termguicolors
    end)

    after_each(function()
        vim.o.termguicolors = saved
    end)

    it("warns when termguicolors is off, since the palette groups are gui-only", function()
        local seen = warnings_from(function(hl)
            vim.o.termguicolors = false
            hl.setup()
        end)
        assert.are.equal(1, #seen)
        assert.is_truthy(seen[1]:find("termguicolors", 1, true))
    end)

    it("stays quiet when termguicolors is on", function()
        local seen = warnings_from(function(hl)
            vim.o.termguicolors = true
            hl.setup()
        end)
        assert.are.equal(0, #seen)
    end)

    it("warns once, not on every session", function()
        local seen = warnings_from(function(hl)
            vim.o.termguicolors = false
            hl.setup()
            hl.setup()
            hl.setup()
        end)
        assert.are.equal(1, #seen)
    end)

    it("still defines the groups rather than bailing", function()
        warnings_from(function(hl)
            vim.o.termguicolors = false
            hl.setup()
        end)
        assert.is_truthy(vim.api.nvim_get_hl(0, { name = "differLineAdd" }).bg)
        assert.is_truthy(vim.api.nvim_get_hl(0, { name = "differMergeOurs" }).bg)
    end)
end)

describe("diff line and word backgrounds", function()
    local LAYERS = { "Line", "CursorLine", "Word", "StagedLine", "StagedWord" }
    local saved_scheme, saved_background

    local function bg(name)
        return vim.api.nvim_get_hl(0, { name = name, link = false }).bg
    end

    local function backgrounds()
        local out = {}
        for _, layer in ipairs(LAYERS) do
            for _, side in ipairs({ "Add", "Delete" }) do
                local name = "differ" .. layer .. side
                out[name] = bg(name)
            end
        end
        return out
    end

    before_each(function()
        saved_scheme, saved_background = vim.g.colors_name, vim.o.background
        vim.o.termguicolors = true
        vim.o.background = "dark"
        -- an earlier module instance would redefine the groups the colourscheme clears
        pcall(vim.api.nvim_del_augroup_by_name, "differ.highlights")
        vim.cmd.colorscheme("default")
    end)

    after_each(function()
        vim.o.background = saved_background
        vim.cmd.colorscheme(saved_scheme or "default")
    end)

    for _, background in ipairs({ "dark", "light" }) do
        it("gives every layer its own add and delete background on " .. background, function()
            vim.o.background = background
            reload().setup()
            local seen = {}
            for name, colour in pairs(backgrounds()) do
                assert.is_nil(
                    seen[colour],
                    name .. " shares a background with " .. tostring(seen[colour])
                )
                seen[colour] = name
            end
            assert.are.equal(2 * #LAYERS, vim.tbl_count(seen))
        end)
    end

    -- a named colourscheme is reloaded by nvim on the switch; without one nothing is cleared
    for _, scheme in ipairs({ "default", false }) do
        local label = scheme and "a named colourscheme" or "no colourscheme"

        it("re-applies its tones on a background switch with " .. label, function()
            if not scheme then
                vim.g.colors_name = nil
            end
            reload().setup()
            local dark = backgrounds()
            vim.o.background = "light"
            local light = backgrounds()
            for name, colour in pairs(dark) do
                assert.are_not.equal(colour, light[name], name)
            end
            vim.o.background = "dark"
            assert.are.same(dark, backgrounds())
        end)
    end

    for _, case in ipairs({
        { text = "light", background = "light", fg = 0xc0c0c0, same_as = "dark" },
        { text = "dark", background = "dark", fg = 0x404040, same_as = "light" },
    }) do
        local label = ("%s text with background=%s"):format(case.text, case.background)

        it("picks the tones by the text colour: " .. label, function()
            vim.o.background = case.same_as
            reload().setup()
            local expected = backgrounds()
            vim.o.background = case.background
            vim.api.nvim_set_hl(0, "Normal", { fg = case.fg })
            vim.api.nvim_exec_autocmds("ColorScheme", {})
            assert.are.same(expected, backgrounds())
        end)
    end

    it("falls back to 'background' when Normal has no fg", function()
        reload().setup()
        local dark = backgrounds()
        vim.o.background = "light"
        local light = backgrounds()
        vim.api.nvim_set_hl(0, "Normal", {})
        vim.api.nvim_exec_autocmds("ColorScheme", {})
        assert.are.same(light, backgrounds())
        assert.are_not.same(dark, light)
    end)

    it("keeps an override set after setup across a background switch", function()
        vim.g.colors_name = nil
        reload().setup()
        vim.cmd("highlight differWordAdd guibg=#123456")
        vim.api.nvim_set_hl(0, "differWordDelete", { bg = 0x654321 })
        vim.o.background = "light"
        vim.o.background = "dark"
        assert.are.equal(0x123456, bg("differWordAdd"))
        assert.are.equal(0x654321, bg("differWordDelete"))
    end)

    it("does not follow the theme's git colours", function()
        reload().setup()
        local before = backgrounds()
        -- drops the groups without firing ColorScheme, so setup defines them afresh
        vim.cmd("highlight clear")
        vim.api.nvim_set_hl(0, "GitSignsAdd", { fg = 0xff00ff })
        vim.api.nvim_set_hl(0, "GitSignsDelete", { fg = 0x00ffff })
        reload().setup()
        assert.are.equal(0xff00ff, vim.api.nvim_get_hl(0, { name = "differPanelAdd" }).fg)
        assert.are.same(before, backgrounds())
    end)

    it("keeps a user override set before setup", function()
        vim.api.nvim_set_hl(0, "differWordAdd", { bg = 0x123456 })
        reload().setup()
        assert.are.equal(0x123456, bg("differWordAdd"))
    end)
end)

describe("merge and thread backgrounds without a Normal bg", function()
    local saved_scheme, saved_background

    before_each(function()
        saved_scheme, saved_background = vim.g.colors_name, vim.o.background
        vim.o.termguicolors = true
        vim.o.background = "dark"
        pcall(vim.api.nvim_del_augroup_by_name, "differ.highlights")
        vim.cmd.colorscheme("default")
    end)

    after_each(function()
        vim.o.background = saved_background
        vim.cmd.colorscheme(saved_scheme or "default")
    end)

    -- every channel on the same side of mid-grey as the page the text needs
    local function assert_page(name, light)
        local colour = vim.api.nvim_get_hl(0, { name = name, link = false }).bg
        for _, shift in ipairs({ 1, 256, 65536 }) do
            local chan = math.floor(colour / shift) % 256
            assert.are.equal(light, chan > 127, ("%s #%06x"):format(name, colour))
        end
    end

    for _, case in ipairs({
        { text = "dark", fg = 0x202020, light = true },
        { text = "light", fg = 0xd0d0d0, light = false },
    }) do
        it("sit on a page that suits " .. case.text .. " text", function()
            vim.api.nvim_set_hl(0, "Normal", { fg = case.fg })
            reload().setup()
            for _, name in ipairs({
                "differThread",
                "differThreadRange",
                "differMergeOursActive",
                "differMergeTheirsActive",
                "differMergeConflict",
            }) do
                assert_page(name, case.light)
            end
        end)
    end
end)
