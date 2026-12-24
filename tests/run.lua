-- Headless unit tests: nvim -l tests/run.lua   (from the plugin root)
-- Covers pure logic; the live split/start/prompt chain is exercised manually
-- inside a herdr pane.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local context = require("herdr-ask.context")
local herdr = require("herdr-ask.herdr")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

-- shorten (also pins vim.fs.relpath argument order)
check("shorten inside base", context.shorten("/a/b/c.lua", "/a/b") == "c.lua", context.shorten("/a/b/c.lua", "/a/b"))
check("shorten outside base", context.shorten("/x/c.lua", "/a/b") == "/x/c.lua")
check("shorten no base", context.shorten("/x/c.lua", nil) == "/x/c.lua")

-- payload references
local ctx = { path = "/a/b/c.lua", ft = "lua", l1 = 12, l2 = 14, text = { "x", "y", "z" } }
local p, loc = context.payload(ctx, "why?", "/a/b", { root_name = "b", branch = "main" })
check("payload multiline ref", loc == "c.lua:12-14", loc)
check("payload message first", p:find("^why%?") ~= nil)
check("payload fence", p:find("```lua\nx\ny\nz\n```", 1, true) ~= nil)
check("payload git context", p:find("repo: b @ main", 1, true) ~= nil)

local single = { path = "/a/b/c.lua", ft = "", l1 = 7, l2 = 7, text = { "one" } }
local _, loc2 = context.payload(single, "", "/a/b", nil)
check("payload single-line ref", loc2 == "c.lua:7", loc2)

local span = { path = "/a/b/c.lua", ft = "lua", l1 = 12, l2 = 12, cols = { 4, 9 }, text = { "token" } }
local _, loc3 = context.payload(span, nil, "/a/b", nil)
check("payload span ref (1-indexed inclusive)", loc3 == "c.lua:12:5-9", loc3)

local unsaved = vim.tbl_extend("force", {}, single, { modified = true })
local p4 = context.payload(unsaved, "", "/a/b", nil)
check("payload unsaved note", p4:find("unsaved changes", 1, true) ~= nil)

-- resolve (herdr-nvim semantics)
local function agent(pane, tab)
	return { pane_id = pane, same_tab = tab == "t1", kind = "codex", status = "idle", cwd = "/r" }
end
check("resolve lone workspace agent", herdr.resolve({ agent("p1", "t9") }).pane_id == "p1")
check("resolve lone same-tab agent", herdr.resolve({ agent("p1", "t9"), agent("p2", "t1") }).pane_id == "p2")
check("resolve ambiguous -> nil", herdr.resolve({ agent("p1", "t1"), agent("p2", "t1") }) == nil)
check("resolve empty -> nil", herdr.resolve({}) == nil)

-- ready filter: idle/done only; busy same-tab agent must not shadow a ready one
local mixed = {
	{ pane_id = "p1", status = "working", same_tab = true },
	{ pane_id = "p2", status = "idle", same_tab = false },
	{ pane_id = "p3", status = "blocked", same_tab = false },
	{ pane_id = "p4", status = "done", same_tab = false },
	{ pane_id = "p5", status = "unknown", same_tab = false },
}
local rd = herdr.ready(mixed)
check("ready keeps idle/done only", #rd == 2 and rd[1].pane_id == "p2" and rd[2].pane_id == "p4", vim.inspect(rd))
check("ready all busy -> empty", #herdr.ready({ { status = "working" }, { status = "blocked" } }) == 0)
check("ready preferred over busy same-tab", herdr.resolve(herdr.ready({ mixed[1], mixed[2] })).pane_id == "p2")

-- unique_name
local list = { { name = "ask-1" }, { name = "other" }, { name = "ask-3" } }
check("unique_name first free", herdr.unique_name(list, "ask") == "ask-2", herdr.unique_name(list, "ask"))
check("unique_name empty list", herdr.unique_name({}, "ask") == "ask-1")
local un = herdr.unique_name({}, "ask")
check("unique_name pattern", un:match("^[a-z][a-z0-9_-]*$") ~= nil and #un <= 32, un)

-- capture: current line in a scratch buffer
local buf = vim.api.nvim_create_buf(true, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_name(buf, "/tmp/herdr-ask-test.lua")
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "line one", "line two", "line three" })
vim.api.nvim_win_set_cursor(0, { 2, 0 })
local c = context.capture({})
check("capture current line", c.l1 == 2 and c.l2 == 2 and c.text[1] == "line two", vim.inspect(c))
local cr = context.capture({ range = { 1, 3 } })
check("capture range", #cr.text == 3 and cr.l1 == 1 and cr.l2 == 3)

-- visual span: linewise marks (mode forced for the test)
vim.api.nvim_buf_set_mark(buf, "<", 1, 0, {})
vim.api.nvim_buf_set_mark(buf, ">", 3, 0, {})
local vs = context.visual_span("V")
check("visual linewise span", vs and vs.l1 == 1 and vs.l2 == 3 and vs.cols == nil, vim.inspect(vs))

-- charwise span on line 2: bytes 4..7 (" two") of "line two"; '> on the last
-- character (col 7), inclusive end steps to exclusive byte 8
vim.api.nvim_buf_set_mark(buf, "<", 2, 4, {})
vim.api.nvim_buf_set_mark(buf, ">", 2, 7, {})
local cs = context.visual_span("v")
check(
	"visual charwise span",
	cs and cs.cols and cs.cols[1] == 4 and cs.cols[2] == 8,
	vim.inspect(cs)
)

vim.api.nvim_buf_delete(buf, { force = true })

-- project match (uses the plugin's own git repo)
local info = context.git_info(root .. "/README.md")
check("git_info finds plugin repo", info and info.root == root, vim.inspect(info))
check("match same cwd", context.project_match(root .. "/README.md", info.root, root))
check("match repo subdir", context.project_match(root .. "/README.md", info.root, root .. "/lua"))
check("match parent containment", context.project_match(root .. "/README.md", info.root, vim.fs.dirname(root)))
check("no match foreign dir", not context.project_match(root .. "/README.md", info.root, "/tmp"))
check("no match empty cwd", not context.project_match(root .. "/README.md", info.root, ""))
check("non-repo containment", context.project_match("/tmp/x/f.txt", nil, "/tmp/x"))
check("non-repo sibling no match", not context.project_match("/tmp/x/f.txt", nil, "/tmp/y"))

-- diff hunks (watch visibility)
local watch = require("herdr-ask.watch")
local h1 = watch.diff_hunks({ "a", "b", "c" }, { "a", "B", "c" })
check("diff change", #h1 == 1 and h1[1].kind == "change" and h1[1].l1 == 2 and h1[1].l2 == 2, vim.inspect(h1))
local h2 = watch.diff_hunks({ "a", "c" }, { "a", "b", "c" })
check("diff add", #h2 == 1 and h2[1].kind == "add" and h2[1].l1 == 2, vim.inspect(h2))
local h3 = watch.diff_hunks({ "a", "b", "c" }, { "a", "c" })
check("diff delete", #h3 == 1 and h3[1].kind == "delete", vim.inspect(h3))
check("diff identical", #watch.diff_hunks({ "a" }, { "a" }) == 0)

print(failures == 0 and "ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end