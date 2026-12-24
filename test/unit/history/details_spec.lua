local details = require("differ.history.details")

local SHA = "1e98158a46217c2223fc9d86aef89405bf62621b"

local function commit(over)
    local c = { sha = SHA, short = "1e98158", author = "Ada", refs = "", subject = "subject" }
    for k, v in pairs(over or {}) do
        c[k] = v
    end
    return c
end

local function read(over)
    local d = {
        author = "Ada",
        email = "ada@example.com",
        date = "Wed 23 Dec 2026 22:42:20 +0000",
        parents = { "aaaa111" },
        message = "subject\n\nbody",
    }
    for k, v in pairs(over or {}) do
        d[k] = v
    end
    return d
end

local function file(status, path, add, del, previous_path)
    return {
        status = status,
        path = path,
        additions = add,
        deletions = del,
        previous_path = previous_path,
    }
end

local function build(c, d, files, opts)
    opts = opts or {}
    return details.build(c, d, files or {}, {
        width = opts.width or function(s)
            return #s
        end,
        max = opts.max or 80,
    })
end

-- the text each span covers, as "group:text"
local function painted(lines, spans)
    local out = {}
    for _, s in ipairs(spans) do
        out[#out + 1] = s.hl .. ":" .. lines[s.row + 1]:sub(s.col + 1, s.end_col)
    end
    return out
end

local function matching(list, pattern)
    local out = {}
    for _, s in ipairs(list) do
        if s:find(pattern) then
            out[#out + 1] = s
        end
    end
    return out
end

-- the last line of the float for a commit of `entry` alone
local function row_of(entry, max)
    local lines = build(commit(), read({ message = "" }), { entry }, { max = max })
    return lines[#lines]
end

local HEADER = {
    " Ada <ada@example.com>",
    " Wed 23 Dec 2026 22:42:20 +0000",
    " " .. SHA,
}

describe("history.details.build", function()
    it("lists the subject, the header, the body and the stat", function()
        local lines, spans = build(
            commit({ refs = "HEAD -> main" }),
            read(),
            { file("M", "README.md", 4, 0), file("A", "doc/differ.txt", 12, 3) }
        )
        assert.are.same({
            " subject",
            "",
            HEADER[1],
            HEADER[2],
            HEADER[3],
            " HEAD -> main",
            "",
            " body",
            "",
            " 2 files changed, +16 -3",
            " M README.md       +4 -0",
            " A doc/differ.txt  +12 -3",
        }, lines)
        assert.are.same({
            "differHistoryHeading:subject",
            "differHistoryAuthor:Ada",
            "differPanelHelp: <ada@example.com>",
            "differPanelHelp:Wed 23 Dec 2026 22:42:20 +0000",
            "differPanelHelp:" .. SHA,
            "differHistoryRef:HEAD -> main",
            "differHistoryHeading:2 files changed, +16 -3",
            "differPanelCountAdd:+16",
            "differPanelCountDelete:-3",
            "differPanelModify:M",
            "differPanelCountAdd:+4",
            "differPanelCountDelete:-0",
            "differPanelAdd:A",
            "differPanelCountAdd:+12",
            "differPanelCountDelete:-3",
        }, painted(lines, spans))
    end)

    it("goes from the header to the stat when there is no body", function()
        local lines = build(commit(), read({ message = "subject" }), { file("M", "a", 1, 1) })
        assert.are.same({
            " subject",
            "",
            HEADER[1],
            HEADER[2],
            HEADER[3],
            "",
            " 1 file changed, +1 -1",
            " M a  +1 -1",
        }, lines)
    end)

    it("names the parents of a merge, dim, between the hash and the refs", function()
        local lines, spans =
            build(commit({ refs = "main" }), read({ parents = { "aaaa111", "bbbb222" } }))
        assert.are.same({ HEADER[3], " Merge: aaaa111 bbbb222", " main" }, {
            lines[5],
            lines[6],
            lines[7],
        })
        assert.are.equal("differPanelHelp:Merge: aaaa111 bbbb222", painted(lines, spans)[6])
    end)

    it("takes the message's first paragraph as the subject and keeps the body verbatim", function()
        local message = "\none\ntwo\n\n \nthree\n  four\n\n\n\nfive\n \n\n"
        local lines, spans = build(commit(), read({ message = message }))
        assert.are.same({
            " one",
            " two",
            "",
            HEADER[1],
            HEADER[2],
            HEADER[3],
            "",
            " three",
            "   four",
            "",
            "",
            "",
            " five",
        }, lines)
        local headings = matching(painted(lines, spans), "^differHistoryHeading:")
        assert.are.same({ "differHistoryHeading:one", "differHistoryHeading:two" }, headings)
    end)

    it("leaves the stat out when no files are listed", function()
        local lines = build(commit(), read())
        assert.are.equal(" body", lines[#lines])
    end)

    it("shows what the log list holds when the details can't be read", function()
        local lines = build(commit({ refs = "tag: v1" }), nil, { file("M", "a", 1, 1) })
        assert.are.same({
            " subject",
            "",
            " Ada",
            " " .. SHA,
            " tag: v1",
            "",
            " 1 file changed, +1 -1",
            " M a  +1 -1",
        }, lines)
    end)

    it("starts at the author when the message is empty", function()
        assert.are.same(HEADER, (build(commit(), read({ message = "" }))))
    end)

    it("aligns the counts by display width", function()
        local lines = build(
            commit(),
            read({ message = "" }),
            { file("M", "日本", 1, 0), file("M", "abcdef", 2, 0) },
            {
                width = function(s)
                    return s == "日本" and 4 or #s
                end,
            }
        )
        assert.are.equal(" M 日本    +1 -0", lines[6])
        assert.are.equal(" M abcdef  +2 -0", lines[7])
    end)

    it("keeps a path too long for the width from widening the column", function()
        local long = ("x"):rep(40)
        local lines = build(
            commit(),
            read({ message = "" }),
            { file("M", long, 1, 0), file("M", "abc", 2, 0) },
            { max = 30 }
        )
        assert.are.equal(" M " .. long .. "  +1 -0", lines[6])
        assert.are.equal(" M abc  +2 -0", lines[7])
    end)

    it("shows a rename as git show --stat does", function()
        local function label(old, new)
            return row_of(file("R", new, 0, 0, old)):match("^ R (.-)  %+0 %-0$")
        end
        assert.are.equal("a.lua => b.lua", label("a.lua", "b.lua"))
        assert.are.equal("lua/{a.lua => b.lua}", label("lua/a.lua", "lua/b.lua"))
        assert.are.equal("lua/{x => y}/init.lua", label("lua/x/init.lua", "lua/y/init.lua"))
        assert.are.equal("{x => y}/init.lua", label("x/init.lua", "y/init.lua"))
        assert.are.equal("a/{b => }/c", label("a/b/c", "a/c"))
        assert.are.equal("a/{ => b}/c", label("a/c", "a/b/c"))
    end)

    it("keeps a path with a newline on one line", function()
        assert.are.equal(" A a\\nb  +1 -0", row_of(file("A", "a\nb", 1, 0)))
    end)
end)
