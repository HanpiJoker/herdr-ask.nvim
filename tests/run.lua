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
check("unique_name skips in-flight reservations", herdr.unique_name({}, "ask", { ["ask-1"] = true }) == "ask-2")
check(
	"unique_name reservations + live names",
	herdr.unique_name({ { name = "ask-2" } }, "ask", { ["ask-1"] = true }) == "ask-3"
)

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

-- multiline charwise collapses to whole lines (herdr-nvim semantics: columns
-- only describe single-line spans; a 3-line selection must not claim :3-5)
vim.api.nvim_buf_set_mark(buf, "<", 1, 2, {})
vim.api.nvim_buf_set_mark(buf, ">", 3, 1, {})
local ms = context.visual_span("v")
check("visual multiline charwise -> whole lines", ms and ms.cols == nil and ms.l1 == 1 and ms.l2 == 3, vim.inspect(ms))
local mctx = { path = "/a/b/c.lua", ft = "", l1 = 10, l2 = 12, cols = { 2, 5 }, text = { "x", "y", "z" } }
local _, mloc = context.payload(mctx, nil, "/a/b", nil)
check("payload multiline drops cols", mloc == "c.lua:10-12", mloc)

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
-- git_root cache: definitive results repeat identically (repo + non-repo)
check("git_root repo", context.git_root(root) == root, tostring(context.git_root(root)))
check("git_root repo cached repeat", context.git_root(root) == root)
check("git_root non-repo", context.git_root("/tmp") == nil, tostring(context.git_root("/tmp")))
check("git_root non-repo cached repeat", context.git_root("/tmp") == nil)

-- diff hunks (watch visibility)
local watch = require("herdr-ask.watch")
local h1 = watch.diff_hunks({ "a", "b", "c" }, { "a", "B", "c" })
check("diff change", #h1 == 1 and h1[1].kind == "change" and h1[1].l1 == 2 and h1[1].l2 == 2, vim.inspect(h1))
local h2 = watch.diff_hunks({ "a", "c" }, { "a", "b", "c" })
check("diff add", #h2 == 1 and h2[1].kind == "add" and h2[1].l1 == 2, vim.inspect(h2))
local h3 = watch.diff_hunks({ "a", "b", "c" }, { "a", "c" })
check("diff delete", #h3 == 1 and h3[1].kind == "delete", vim.inspect(h3))
check("diff identical", #watch.diff_hunks({ "a" }, { "a" }) == 0)

-- checkhealth: report renders; environment error outside herdr; bad config flagged
do
	local ask = require("herdr-ask")
	check("get_config nil before setup", ask.get_config() == nil)
	-- checkhealth discovers lua/*/health.lua via 'runtimepath', not package.path
	vim.opt.runtimepath:prepend(root)
	local function report(marker)
		vim.cmd("checkhealth herdr-ask")
		local text -- written asynchronously into a health:// buffer; wait for
		-- content only THIS run produces (a reused buffer may still hold the
		-- previous report when the command returns).
		vim.wait(5000, function()
			for _, b in ipairs(vim.api.nvim_list_bufs()) do
				if vim.api.nvim_buf_get_name(b) == "health://" then
					local t = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
					if t:find(marker, 1, true) then
						text = t
					end
				end
			end
			return text ~= nil
		end, 50)
		return text or ""
	end
	local r1 = report("Configuration")
	check(
		"health report sections",
		r1:find("herdr environment", 1, true) ~= nil
			and r1:find("herdr CLI", 1, true) ~= nil
			and r1:find("File watch", 1, true) ~= nil
			and r1:find("Configuration", 1, true) ~= nil
	)
	if vim.env.HERDR_ENV == "1" then
		check("health clean inside herdr", r1:find("ERROR", 1, true) == nil, r1)
	else
		check("health flags outside herdr", r1:find("HERDR_ENV is not 1", 1, true) ~= nil, r1)
	end
	ask.setup({ watch = { enabled = false }, on_busy = "bogus" })
	local r2 = report("on_busy=bogus")
	check("health flags invalid option", r2:find("invalid option on_busy=bogus", 1, true) ~= nil, r2)
	check("get_config after setup", ask.get_config() ~= nil)
	ask.setup({ watch = { enabled = false } }) -- reset to defaults for later tests
end

-- x-mode mapping regression: Lua-callback mappings run while Visual mode is
-- still active, and '< / '> are only committed when it ends — ask() used to
-- capture the PREVIOUS selection (or none, on the first use). It must end
-- Visual mode before capturing. Real key sequence via an x-mode mapping.
do
	local ask = require("herdr-ask")
	local captured = {}
	local saved = { route = ask._route, input = vim.ui.input, env = vim.env.HERDR_ENV }
	vim.env.HERDR_ENV = "1"
	ask._route = function(_, c)
		captured[#captured + 1] = c
	end
	vim.ui.input = function(_, cb)
		cb("q")
	end
	local vbuf = vim.api.nvim_create_buf(true, true)
	vim.api.nvim_set_current_buf(vbuf)
	vim.api.nvim_buf_set_name(vbuf, "/tmp/herdr-ask-visual.lua")
	vim.api.nvim_buf_set_lines(vbuf, 0, -1, false, { "alpha", "bravo charlie", "delta", "echo" })
	-- same shape as the README's x-mode keys: a Lua callback calling ask()
	vim.keymap.set("x", "<F13>", function()
		ask.ask({ visual = true })
	end, { buffer = vbuf })
	local function press(keys)
		-- translate <...> notation first: feedkeys' "t" flag does not do it
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys .. "<F13>", true, false, true), "x", false)
	end
	vim.api.nvim_win_set_cursor(0, { 2, 0 })
	press("v2l") -- "bra"
	check(
		"x-mapping: first selection captured",
		captured[1] and captured[1].l1 == 2 and captured[1].cols[1] == 0 and table.concat(captured[1].text) == "bra",
		vim.inspect(captured[1])
	)
	vim.api.nvim_win_set_cursor(0, { 4, 1 })
	press("v2l") -- "cho"
	check(
		"x-mapping: second selection not stale",
		captured[2] and captured[2].l1 == 4 and table.concat(captured[2].text) == "cho",
		vim.inspect(captured[2])
	)
	vim.api.nvim_win_set_cursor(0, { 2, 0 })
	press("Vj") -- lines 2-3
	check(
		"x-mapping: linewise 2-3",
		captured[3] and captured[3].l1 == 2 and captured[3].l2 == 3 and captured[3].cols == nil and #captured[3].text == 2,
		vim.inspect(captured[3])
	)
	check("x-mapping: leaves normal mode", vim.fn.mode() == "n", vim.fn.mode())
	ask._route, vim.ui.input, vim.env.HERDR_ENV = saved.route, saved.input, saved.env
	vim.api.nvim_buf_delete(vbuf, { force = true })
end

print(failures == 0 and "ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end