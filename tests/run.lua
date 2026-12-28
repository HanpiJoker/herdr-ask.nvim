-- Headless unit tests: nvim -l tests/run.lua   (from the plugin root)
-- Covers pure logic; the live split/start/prompt chain is exercised manually
-- inside a herdr pane.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

-- Isolate stdpath("data") so persisted models/sessions cannot leak into tests.
vim.env.XDG_DATA_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_DATA_HOME, "p")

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
	local uim = require("herdr-ask.ui")
	local captured = {}
	local saved = { route = ask._route, input = uim.input, env = vim.env.HERDR_ENV }
	vim.env.HERDR_ENV = "1"
	ask._route = function(_, c)
		captured[#captured + 1] = c
	end
	uim.input = function(_, cb)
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
	ask._route, uim.input, vim.env.HERDR_ENV = saved.route, saved.input, saved.env
	vim.api.nvim_buf_delete(vbuf, { force = true })
end

-- same-tab routing: ask only considers agents in the CURRENT tab that share
-- the file's project; other tabs are never auto-targeted, even same-repo.
do
	local ask = require("herdr-ask")
	local saved = {
		agents = herdr.agents,
		launch = ask._launch,
		confirm = ask._confirm_send,
		pick = ask._pick,
		foreign = ask._pick_foreign,
		env = vim.env.HERDR_ENV,
		tab = vim.env.HERDR_TAB_ID,
	}
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID = "1", "t1"
	local calls = {}
	herdr.agents = function(cb)
		cb(calls.list)
	end
	ask._launch = function()
		calls.launch = (calls.launch or 0) + 1
	end
	ask._confirm_send = function(_, _, _, a)
		calls.sent = a.pane_id
	end
	ask._pick = function(_, _, _, list, busy)
		calls.pick = { n = #list, busy = busy }
	end
	ask._pick_foreign = function(_, _, _, list)
		calls.foreign = #list
	end
	local ctx = { path = root .. "/README.md", ft = "markdown", l1 = 1, l2 = 1, text = { "x" } }
	local function agent(id, same_tab, status, cwd)
		return { pane_id = id, same_tab = same_tab, kind = "opencode", status = status, cwd = cwd, name = id, title = id }
	end
	local function route(list)
		calls = { list = list }
		ask._route({}, ctx, "q")
		return calls
	end
	-- other-tab same-project ready agent: never targeted; launch instead
	local c1 = route({ agent("other", false, "idle", root) })
	check("routing: other-tab agent ignored", c1.launch == 1 and c1.sent == nil, vim.inspect(c1))
	-- same-tab same-project ready agent: auto-targeted
	local c2 = route({ agent("other", false, "idle", root), agent("mine", true, "idle", root) })
	check("routing: same-tab project agent sent", c2.sent == "mine" and c2.launch == nil, vim.inspect(c2))
	-- same-tab foreign only + on_foreign=ask: picker over SAME-TAB list only
	ask.setup({ watch = { enabled = false }, on_foreign = "ask" })
	local c3 = route({ agent("foreign", true, "idle", "/tmp"), agent("other-tab", false, "idle", root) })
	check("routing: foreign picker same-tab only", c3.foreign == 1 and c3.launch == nil, vim.inspect(c3))
	ask.setup({ watch = { enabled = false } })
	-- two same-tab project agents: ambiguous -> picker
	local c4 = route({ agent("a", true, "idle", root), agent("b", true, "idle", root) })
	check("routing: ambiguous same-tab -> picker", c4.pick and c4.pick.n == 2 and not c4.pick.busy, vim.inspect(c4))
	-- same-tab project agent busy: on_busy=ask -> busy picker
	local c5 = route({ agent("busy", true, "working", root) })
	check("routing: busy same-tab -> busy picker", c5.pick and c5.pick.busy == true, vim.inspect(c5))
	herdr.agents, ask._launch, ask._confirm_send = saved.agents, saved.launch, saved.confirm
	ask._pick, ask._pick_foreign = saved.pick, saved.foreign
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID = saved.env, saved.tab
end

-- annotation delivery wiring: staging uses send-text, submit uses prompt
-- (behind the preview), clear_after_send, blocked refusal, ref leaves comments.
do
	local ask = require("herdr-ask")
	local comments = require("herdr-ask.comments")
	local uim = require("herdr-ask.ui")
	local saved = {
		agents = herdr.agents,
		send_text = herdr.send_text,
		prompt = herdr.prompt,
		select = vim.ui.select,
		preview = uim.preview,
		env = vim.env.HERDR_ENV,
		tab = vim.env.HERDR_TAB_ID,
	}
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID = "1", "t1"
	local sent = {}
	herdr.send_text = function(pane, text, cb)
		sent[#sent + 1] = { how = "paste", pane = pane, text = text }
		cb(true)
	end
	herdr.prompt = function(pane, text, cb)
		sent[#sent + 1] = { how = "submit", pane = pane, text = text }
		cb(true)
	end
	uim.preview = function(_, _, cb)
		cb("submit")
	end
	local picks = {}
	vim.ui.select = function(items, _, cb)
		-- pop BEFORE cb: the blocked-refusal path re-opens the picker
		-- synchronously, so removing after cb would recurse on the same pick
		cb(table.remove(picks) or items[1])
	end
	local buf = vim.api.nvim_create_buf(true, true)
	vim.api.nvim_set_current_buf(buf)
	vim.api.nvim_buf_set_name(buf, root .. "/.ann-test.lua")
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "local a = 1", "local b = 2", "return a + b" })
	local function idle(id)
		return { pane_id = id, same_tab = true, kind = "opencode", status = "idle", cwd = root, name = id, title = id }
	end
	herdr.agents = function(cb)
		cb({ idle("a1") })
	end
	local function seed()
		comments.clear()
		comments.add(buf, { start_line = 1, end_line = 2 }, "fix this")
		comments.add(buf, { start_line = 3, end_line = 3 }, "and this")
	end
	-- staging: send-text, formatted list, cleared afterwards
	seed()
	sent = {}
	ask.send_all({ submit = false })
	check(
		"annotations: staging pastes without submit",
		#sent == 1 and sent[1].how == "paste" and sent[1].text:find("Code review comments", 1, true) ~= nil
			and sent[1].text:find("1. ", 1, true) ~= nil and comments.count() == 0,
		vim.inspect(sent)
	)
	-- submit: preview then prompt, cleared afterwards
	seed()
	sent = {}
	ask.send_all({ submit = true })
	check(
		"annotations: submit goes through prompt",
		#sent == 1 and sent[1].how == "submit" and comments.count() == 0,
		vim.inspect(sent)
	)
	-- clear_after_send=false keeps comments
	ask.setup({ watch = { enabled = false }, clear_after_send = false })
	seed()
	sent = {}
	ask.send_all({ submit = false })
	check("annotations: clear_after_send=false keeps", comments.count() == 2)
	ask.setup({ watch = { enabled = false } })
	comments.clear()
	-- blocked target refused in the busy picker, re-pick lands on working
	seed()
	sent = {}
	local blocked = { pane_id = "b1", same_tab = true, kind = "opencode", status = "blocked", cwd = root, name = "b1", title = "b1" }
	local working = { pane_id = "w1", same_tab = true, kind = "opencode", status = "working", cwd = root, name = "w1", title = "w1" }
	herdr.agents = function(cb)
		cb({ blocked, working })
	end
	picks = { working, blocked } -- first pick blocked (refused), then working
	ask.send_all({ submit = false })
	check(
		"annotations: blocked refused then re-picked",
		#sent == 1 and sent[1].pane == "w1",
		vim.inspect(sent)
	)
	picks = {}
	herdr.agents = function(cb)
		cb({ idle("a1") })
	end
	-- ref: bare citation with trailing space, comments untouched
	seed()
	sent = {}
	ask.ref_range(2, 3)
	check(
		"ref: pastes citation, keeps comments",
		#sent == 1 and sent[1].how == "paste" and sent[1].text == ".ann-test.lua:2-3 " and comments.count() == 2,
		vim.inspect(sent)
	)
	comments.clear()
	-- no same-tab agent: nothing sent
	herdr.agents = function(cb)
		cb({ { pane_id = "x", same_tab = false, kind = "opencode", status = "idle", cwd = root, name = "x", title = "x" } })
	end
	sent = {}
	ask.ref_range(1, 1)
	check("ref: other-tab only -> nothing sent", #sent == 0)
	-- ask input carries completion + question default
	local input_opts
	local saved_input = uim.input
	uim.input = function(o, cb)
		input_opts = o
		cb(nil)
	end
	local saved_route = ask._route
	ask._route = function() end
	ask.ask({ question = "/review this" })
	check(
		"ask: completion + question default wired",
		input_opts and type(input_opts.completion) == "function" and input_opts.default == "/review this"
	)
	ask._route, uim.input = saved_route, saved_input
	herdr.agents, herdr.send_text, herdr.prompt = saved.agents, saved.send_text, saved.prompt
	uim.preview, vim.ui.select = saved.preview, saved.select
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID = saved.env, saved.tab
	vim.api.nvim_buf_delete(buf, { force = true })
end

-- session resume wiring: a normal launch resumes the recorded session with
-- per-kind argv; :HerdrAskNew / resume=false / unsupported kinds launch fresh;
-- the post-send record uses the SAME project key as lookup (ctx.git pinned).
do
	local ask = require("herdr-ask")
	local sessions = require("herdr-ask.sessions")
	local saved = {
		split = herdr.split,
		layout = herdr.layout,
		agents = herdr.agents,
		start = herdr.start,
		prompt = herdr.prompt,
		lookup = sessions.lookup,
		record = sessions.record,
	}
	local started, recorded
	herdr.split = function(_, cb)
		cb("p9")
	end
	herdr.layout = function(cb)
		cb(nil) -- auto direction falls back to "right" (no CLI in unit tests)
	end
	herdr.agents = function(cb)
		cb({})
	end
	herdr.start = function(_, kind, _, cb, extra)
		started[#started + 1] = { kind = kind, extra = extra }
		cb(true, nil)
	end
	herdr.prompt = function(_, _, cb)
		cb(true)
	end
	sessions.lookup = function()
		return { kind = "opencode", session_id = "ses_old" }
	end
	sessions.record = function(path, kind, _, git)
		recorded = { path = path, kind = kind, git = git }
	end
	ask.setup({ watch = { enabled = false }, confirm = false })
	local function fresh_ctx()
		return { path = root .. "/README.md", ft = "markdown", l1 = 1, l2 = 1, text = { "x" } }
	end
	local function launch(opts)
		started, recorded = {}, nil
		ask._launch(opts, fresh_ctx(), "q")
		return started[1], recorded
	end
	-- normal ask: resume argv reaches agent start; record key matches git root
	local s1, r1 = launch({ kind = "opencode" })
	local git = context.git_info(root .. "/README.md")
	check(
		"resume: launch passes --session argv",
		s1 and vim.deep_equal(s1.extra, { "--session", "ses_old" }),
		vim.inspect(s1)
	)
	check(
		"resume: record uses git-root key",
		r1 and git and r1.git and r1.git.root == git.root,
		vim.inspect({ recorded = r1, git = git })
	)
	-- explicit new: never resumes
	local s2 = launch({ new = true })
	check("resume: ask-new stays fresh", s2 and s2.extra == nil, vim.inspect(s2))
	-- resume=false disables
	ask.setup({ watch = { enabled = false }, confirm = false, resume = false })
	local s3 = launch({})
	check("resume: disabled stays fresh", s3 and s3.extra == nil, vim.inspect(s3))
	ask.setup({ watch = { enabled = false }, confirm = false })
	-- unsupported kind: recorded entry exists but no resume argv
	local s4 = launch({ kind = "gemini" })
	check("resume: unsupported kind stays fresh", s4 and s4.kind == "gemini" and s4.extra == nil, vim.inspect(s4))
	herdr.split, herdr.agents, herdr.start, herdr.prompt = saved.split, saved.agents, saved.start, saved.prompt
	herdr.layout = saved.layout
	sessions.lookup, sessions.record = saved.lookup, saved.record
	ask.setup({ watch = { enabled = false } })
end

-- set_kind & model wiring: :HerdrAgent switches the DEFAULT ask kind (no
-- launch; persisted kind.json wins over setup; picker of installed kinds);
-- :HerdrModel persists the model and only restarts idle same-tab agents
-- (busy/blocked refused), resuming the session when known.
do
	local ask = require("herdr-ask")
	local agents = require("herdr-ask.agents")
	local sessions = require("herdr-ask.sessions")
	local saved = {
		split = herdr.split,
		layout = herdr.layout,
		agents = herdr.agents,
		start = herdr.start,
		prompt = herdr.prompt,
		agent_get = herdr.agent_get,
		pane_close = herdr.pane_close,
		installed = agents.installed_kinds,
		supported = agents.supported_kinds,
		executable = vim.fn.executable,
		lookup = sessions.lookup,
		record = sessions.record,
		select = vim.ui.select,
		notify = vim.notify,
		env = vim.env.HERDR_ENV,
		tab = vim.env.HERDR_TAB_ID,
	}
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID = "1", "t1"
	local started, closed, recorded, notices, picks
	herdr.split = function(_, cb)
		cb("p9")
	end
	herdr.layout = function(cb)
		cb(nil) -- auto direction falls back to "right" (no CLI in unit tests)
	end
	herdr.start = function(_, kind, _, cb, extra)
		started[#started + 1] = { kind = kind, extra = extra }
		cb(true, nil)
	end
	herdr.prompt = function(_, _, cb)
		cb(true)
	end
	herdr.pane_close = function(pane, cb)
		closed[#closed + 1] = pane
		if cb then
			cb(true)
		end
	end
	sessions.record = function(path, kind, _, git)
		recorded = { path = path, kind = kind, git = git }
	end
	vim.notify = function(msg, level)
		notices[#notices + 1] = { msg = msg, level = level }
	end
	local function reset()
		started, closed, recorded, notices, picks = {}, {}, nil, {}, {}
	end
	local function pick(...)
		local choices = { ... }
		local i = 0
		vim.ui.select = function(items, _, cb)
			picks[#picks + 1] = items
			i = i + 1
			cb(choices[i] or choices[#choices])
		end
	end
	ask.setup({ watch = { enabled = false }, confirm = false, models = { opencode = "m1" } })
	sessions.lookup = function()
		return nil
	end
	herdr.agents = function(cb)
		cb({})
	end
	local function lctx()
		return { path = root .. "/README.md", ft = "markdown", l1 = 1, l2 = 1, text = { "x" } }
	end
	-- set_kind mocks: supported list (live CLI), installed filter, executables
	agents.supported_kinds = function(cb)
		cb({ "opencode", "claude", "codex", "gemini" })
	end
	agents.installed_kinds = function(cb)
		cb({ "opencode", "claude" })
	end
	vim.fn.executable = function(exe)
		return exe == "opencode" and 1 or 0
	end
	-- explicit kind: persists, warns when not installed, launches NOTHING
	reset()
	ask.set_kind("claude")
	check(
		"set_kind: persists without launching",
		agents.get_default_kind("opencode") == "claude" and #started == 0 and #closed == 0 and #picks == 0,
		vim.inspect({ started = started, closed = closed })
	)
	check(
		"set_kind: not-installed warning",
		vim.iter(notices):any(function(n)
			return n.level == vim.log.levels.WARN and n.msg:find("not installed", 1, true) ~= nil
		end),
		vim.inspect(notices)
	)
	-- _launch uses the persisted default kind when opts.kind is absent
	reset()
	ask._launch({}, lctx(), "q")
	check("set_kind: launch uses persisted default", started[1] and started[1].kind == "claude", vim.inspect(started))
	-- explicit opts.kind wins over the persisted default
	reset()
	ask._launch({ kind = "codex" }, lctx(), "q")
	check("set_kind: explicit kind wins", started[1] and started[1].kind == "codex", vim.inspect(started))
	-- unknown kind rejected, store unchanged
	reset()
	ask.set_kind("bogus")
	check(
		"set_kind: unknown kind rejected",
		agents.get_default_kind("opencode") == "claude" and vim.iter(notices):any(function(n)
			return n.level == vim.log.levels.ERROR and n.msg:find("unknown agent kind", 1, true) ~= nil
		end),
		vim.inspect(notices)
	)
	-- "" resets to the setup default
	reset()
	ask.set_kind("")
	check("set_kind: empty resets to setup", agents.get_default_kind("opencode") == "opencode", agents.kind_path())
	-- picker lists installed kinds and persists the choice (still no launch)
	reset()
	pick("claude")
	ask.set_kind()
	check(
		"set_kind: picker persists chosen kind",
		#picks == 1 and vim.deep_equal(picks[1], { "opencode", "claude" }) and agents.get_default_kind("opencode") == "claude"
			and #started == 0,
		vim.inspect({ picks = picks, started = started })
	)
	agents.set_default_kind(nil) -- back to the setup default for the model checks
	-- model argv reaches a normal launch (paste flow; seeding tested below)
	reset()
	ask._launch({ kind = "opencode" }, lctx(), "q")
	check(
		"model: launch passes model argv",
		started[1] and started[1].kind == "opencode" and vim.deep_equal(started[1].extra, { "--model", "m1" }),
		vim.inspect(started)
	)
	-- recorded session: resume argv first, then model argv
	reset()
	sessions.lookup = function()
		return { kind = "opencode", session_id = "ses_old" }
	end
	ask._launch({ kind = "opencode" }, lctx(), "q")
	check(
		"model: resume + model argv combined",
		started[1] and vim.deep_equal(started[1].extra, { "--session", "ses_old", "--model", "m1" }),
		vim.inspect(started)
	)
	sessions.lookup = function()
		return nil
	end
	-- model_args override false disables the flag
	ask.setup({
		watch = { enabled = false },
		confirm = false,
		models = { opencode = "m1" },
		model_args = { opencode = false },
	})
	reset()
	ask._launch({ kind = "opencode" }, lctx(), "q")
	check("model: model_args=false disables flag", started[1] and started[1].extra == nil, vim.inspect(started))
	ask.setup({ watch = { enabled = false }, models = { opencode = "m1" } })
	-- change_model persists, then restarts an idle same-tab agent with resume
	reset()
	herdr.agents = function(cb)
		cb({ { pane_id = "p1", tab_id = "t1", agent = "codex", agent_status = "idle", name = "ask-9", cwd = root } })
	end
	herdr.agent_get = function(_, cb)
		cb({ agent_session = { kind = "id", value = "ses_x" } })
	end
	pick("Restart now (resume session, new model)")
	ask.change_model("codex", "gpt-x")
	check("model: persisted value wins", agents.get_model("codex", {}) == "gpt-x", agents.models_path())
	check("model: old pane closed", vim.deep_equal(closed, { "p1" }), vim.inspect(closed))
	check(
		"model: restart resumes + new model",
		started[1] and started[1].kind == "codex" and vim.deep_equal(started[1].extra, { "resume", "ses_x", "--model", "gpt-x" }),
		vim.inspect(started)
	)
	check("model: restart recorded", recorded ~= nil and recorded.kind == "codex", vim.inspect(recorded))
	-- busy agent: never interrupted, model applies to next launch
	reset()
	herdr.agents = function(cb)
		cb({ { pane_id = "p1", tab_id = "t1", agent = "codex", agent_status = "working", cwd = root } })
	end
	ask.change_model("codex", "gpt-y")
	local warned = vim.iter(notices):any(function(n)
		return n.level == vim.log.levels.WARN and n.msg:find("busy/blocked", 1, true) ~= nil
	end)
	check("model: busy agent refused", warned and #closed == 0 and #started == 0, vim.inspect({ notices = notices, closed = closed }))
	-- other-tab agent of the kind: no restart offer at all
	reset()
	herdr.agents = function(cb)
		cb({ { pane_id = "p1", tab_id = "OTHER", agent = "codex", agent_status = "idle", cwd = root } })
	end
	ask.change_model("codex", "gpt-z")
	check("model: other-tab agent untouched", #picks == 0 and #closed == 0, vim.inspect(picks))
	-- no session id: fresh restart only on explicit consent
	reset()
	herdr.agents = function(cb)
		cb({ { pane_id = "p1", tab_id = "t1", agent = "codex", agent_status = "done", name = "ask-9", cwd = root } })
	end
	herdr.agent_get = function(_, cb)
		cb({})
	end
	pick("Keep running")
	ask.change_model("codex", "gpt-z")
	check("model: no-session keep-running honored", #closed == 0 and #started == 0, vim.inspect(closed))
	reset()
	pick("Restart now (resume session, new model)", "Restart fresh (context lost)")
	ask.change_model("codex", "gpt-z")
	check(
		"model: no-session fresh restart consented",
		#closed == 1 and started[1] and vim.deep_equal(started[1].extra, { "--model", "gpt-z" }),
		vim.inspect({ closed = closed, started = started })
	)
	agents.set_model("codex", nil) -- clean the isolated store
	agents.set_default_kind(nil)
	herdr.split, herdr.agents, herdr.start = saved.split, saved.agents, saved.start
	herdr.layout = saved.layout
	herdr.prompt = saved.prompt
	herdr.agent_get, herdr.pane_close = saved.agent_get, saved.pane_close
	agents.installed_kinds = saved.installed
	agents.supported_kinds = saved.supported
	vim.fn.executable = saved.executable
	sessions.lookup, sessions.record = saved.lookup, saved.record
	vim.ui.select, vim.notify = saved.select, saved.notify
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID = saved.env, saved.tab
	ask.setup({ watch = { enabled = false } })
end

-- annotation auto-launch: no same-tab agent -> launch one and deliver (submit
-- prompts after ready; paste stages without Enter); a BUSY agent is not
-- a reason to create; refs never launch.
do
	local ask = require("herdr-ask")
	local comments = require("herdr-ask.comments")
	local sessions = require("herdr-ask.sessions")
	local uim = require("herdr-ask.ui")
	local saved = {
		split = herdr.split,
		layout = herdr.layout,
		agents = herdr.agents,
		start = herdr.start,
		prompt = herdr.prompt,
		send_text = herdr.send_text,
		agent_get = herdr.agent_get,
		pane_close = herdr.pane_close,
		record = sessions.record,
		preview = uim.preview,
		select = vim.ui.select,
		notify = vim.notify,
		env = vim.env.HERDR_ENV,
		tab = vim.env.HERDR_TAB_ID,
	}
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID = "1", "t1"
	local started, sends, recorded, notices, picks
	herdr.split = function(_, cb)
		cb("p9")
	end
	herdr.layout = function(cb)
		cb(nil) -- auto direction falls back to "right" (no CLI in unit tests)
	end
	herdr.start = function(name, kind, pane, cb, extra)
		started[#started + 1] = { name = name, kind = kind, pane = pane, extra = extra }
		cb(true, nil) -- ready: auto-launch then prompts / pastes
	end
	herdr.pane_close = function(_, cb)
		if cb then
			cb(true)
		end
	end
	herdr.prompt = function(pane, text, cb)
		sends[#sends + 1] = { how = "submit", pane = pane, text = text }
		cb(true)
	end
	herdr.send_text = function(pane, text, cb)
		sends[#sends + 1] = { how = "paste", pane = pane, text = text }
		cb(true)
	end
	sessions.record = function(path, kind, info, git)
		recorded = { path = path, kind = kind, info = info, git = git }
	end
	uim.preview = function(_, _, cb)
		cb("submit")
	end
	vim.ui.select = function(items, _, cb)
		picks[#picks + 1] = items
		cb(items[1])
	end
	vim.notify = function(msg, level)
		notices[#notices + 1] = { msg = msg, level = level }
	end
	local function reset()
		started, sends, recorded, notices, picks = {}, {}, nil, {}, {}
	end
	local buf = vim.api.nvim_create_buf(true, true)
	vim.api.nvim_set_current_buf(buf)
	vim.api.nvim_buf_set_name(buf, root .. "/.ann-launch-test.lua")
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "local a = 1", "return a" })
	local function seed()
		comments.clear()
		comments.add(buf, { start_line = 1, end_line = 1 }, "fix this")
	end
	ask.setup({ watch = { enabled = false }, confirm = false })
	-- no agent at all: submit launches fresh, then prompts the formatted review
	herdr.agents = function(cb)
		cb({})
	end
	seed()
	reset()
	ask.send_all({ submit = true })
	check(
		"auto-launch: submit launches + prompts a new agent",
		#started == 1 and started[1].kind == "opencode" and started[1].extra == nil
			and #sends == 1 and sends[1].how == "submit" and sends[1].text:find("Code review comments", 1, true) ~= nil
			and comments.count() == 0,
		vim.inspect({ started = started, sends = sends })
	)
	check("auto-launch: session recorded", recorded ~= nil and recorded.info.pane_id == "p9", vim.inspect(recorded))
	-- no agent at all: paste launches fresh, then stages WITHOUT Enter
	seed()
	reset()
	ask.send_all({ submit = false })
	check(
		"auto-launch: paste stages without submit",
		#started == 1 and started[1].extra == nil and #sends == 1 and sends[1].how == "paste" and comments.count() == 0,
		vim.inspect({ started = started, sends = sends })
	)
	-- busy agent present: NOT a reason to create — routed to the picker
	herdr.agents = function(cb)
		cb({ { pane_id = "a1", tab_id = "t1", same_tab = true, kind = "opencode", agent_status = "working", status = "working", cwd = root, name = "a1" } })
	end
	seed()
	reset()
	ask.send_all({ submit = true })
	check(
		"auto-launch: busy agent never triggers a launch",
		#started == 0 and #picks == 1 and #sends == 1 and sends[1].how == "submit" and sends[1].pane == "a1",
		vim.inspect({ started = started, picks = picks, sends = sends })
	)
	-- refs never launch: no agent -> warn only
	herdr.agents = function(cb)
		cb({})
	end
	reset()
	ask.ref_range(1, 1)
	check(
		"auto-launch: ref stays warn-only",
		#started == 0 and #sends == 0 and vim.iter(notices):any(function(n)
			return n.level == vim.log.levels.WARN and n.msg:find("no agent in this tab", 1, true) ~= nil
		end),
		vim.inspect(notices)
	)
	comments.clear()
	vim.api.nvim_buf_delete(buf, { force = true })
	herdr.split, herdr.agents, herdr.start = saved.split, saved.agents, saved.start
	herdr.layout = saved.layout
	herdr.prompt, herdr.send_text = saved.prompt, saved.send_text
	herdr.agent_get, herdr.pane_close = saved.agent_get, saved.pane_close
	sessions.record = saved.record
	uim.preview = saved.preview
	vim.ui.select, vim.notify = saved.select, saved.notify
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID = saved.env, saved.tab
	ask.setup({ watch = { enabled = false } })
end

-- CLI backend: empty stdout on exit 0 is success ONLY in raw mode
-- (pane send-text prints nothing); JSON verbs still reject empty output.
do
	local saved_system = vim.system
	vim.system = function(_, _, cb)
		cb({ code = 0, stdout = "" })
	end
	local got
	herdr.send_text("p1", "text", function(ok)
		got = ok
	end)
	vim.wait(500, function()
		return got ~= nil
	end, 20)
	check("send_text: empty stdout is success (raw)", got == true, tostring(got))
	got = nil
	herdr.prompt("p1", "text", function(ok)
		got = ok
	end)
	vim.wait(500, function()
		return got ~= nil
	end, 20)
	check("prompt: empty stdout still rejected", got == false, tostring(got))
	vim.system = saved_system
end

-- prompt history: recorded at submit BEFORE routing (a failed launch keeps
-- the question); empty context-only submits are not recorded; the picker
-- re-asks via a prefilled ask input.
do
	local ask = require("herdr-ask")
	local uim = require("herdr-ask.ui")
	local hist = require("herdr-ask.history")
	local saved = { route = ask._route, input = uim.input, select = uim.select, env = vim.env.HERDR_ENV }
	vim.env.HERDR_ENV = "1"
	local b = vim.api.nvim_create_buf(true, true)
	vim.api.nvim_set_current_buf(b)
	vim.api.nvim_buf_set_name(b, "/tmp/herdr-ask-history.lua")
	vim.api.nvim_buf_set_lines(b, 0, -1, false, { "one", "two" })
	local routed, input_opts = {}, nil
	ask._route = function(_, _, msg)
		routed[#routed + 1] = msg
	end
	uim.input = function(opts, cb)
		input_opts = opts
		cb("why does this fail?")
	end
	ask.ask({})
	check(
		"history: recorded on submit",
		hist.list()[1] and hist.list()[1].text == "why does this fail?",
		vim.inspect(hist.list())
	)
	check("history: routing still happens", routed[1] == "why does this fail?")
	check("history: offered to input as a list", type(input_opts.history) == "table", vim.inspect(input_opts.history))
	local before_empty = #hist.list()
	uim.input = function(_, cb)
		cb("")
	end
	ask.ask({})
	check("history: empty submit not recorded", #hist.list() == before_empty, #hist.list())
	local picked
	uim.select = function(items, _, cb)
		cb(items[1])
	end
	uim.input = function(opts, cb)
		picked = opts.default
		cb(nil)
	end
	ask.history()
	check("history: picker re-ask prefills", picked == "why does this fail?", tostring(picked))
	ask._route, uim.input, uim.select, vim.env.HERDR_ENV = saved.route, saved.input, saved.select, saved.env
	vim.api.nvim_buf_delete(b, { force = true })
end

-- start failure detail: both JSON error.message and raw non-JSON stderr
-- reach the callback (opaque "error" notifications become diagnosable)
do
	local saved_system = vim.system
	vim.system = function(_, _, cb)
		cb({ code = 1, stdout = "", stderr = "boom: agent CLI missing" })
	end
	local code, detail
	herdr.start("x", "opencode", "p1", function(_, c, d)
		code, detail = c, d
	end)
	vim.wait(500, function()
		return code ~= nil
	end, 20)
	check("start: raw stderr detail surfaced", code == "" and detail == "boom: agent CLI missing", vim.inspect({ code, detail }))
	vim.system = function(_, _, cb)
		cb({ code = 1, stdout = "", stderr = '{"error":{"code":"bad_kind","message":"unknown kind"}}' })
	end
	code, detail = nil, nil
	herdr.start("x", "nope", "p1", function(_, c, d)
		code, detail = c, d
	end)
	vim.wait(500, function()
		return code ~= nil
	end, 20)
	check("start: JSON error detail surfaced", code == "bad_kind" and detail == "unknown kind", vim.inspect({ code, detail }))
	vim.system = saved_system
end

print(failures == 0 and "ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end