-- Live end-to-end inside a herdr pane (headless):
--   nvim --headless --cmd "set rtp+=<plugin root>" -l tests/e2e.lua
-- Stubs ui.input / vim.ui.select; confirm=false. Creates real agent panes in a
-- DEDICATED test tab (auto-closed): delegate, explicit target, resolution,
-- x-mode columns, diagnostics payload, foreign delegate, slash-command
-- execution, annotation staging (send-text, no submit), session resume after
-- closing the pane, set_kind (no launch), model config, and annotation
-- auto-launch when no same-tab agent exists.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

assert(vim.env.HERDR_ENV == "1", "must run inside a herdr pane")

local herdr = require("herdr-ask.herdr")
local uim = require("herdr-ask.ui")
local messages = {}
local real_notify = vim.notify
vim.notify = function(msg, level, ...)
	messages[#messages + 1] = { msg = msg, level = level }
	real_notify(msg, level, ...)
end

local function wait_for(pattern, timeout)
	local ok = vim.wait(timeout or 90000, function()
		for _, m in ipairs(messages) do
			if m.msg:find(pattern, 1, true) then
				return true
			end
		end
		return false
	end, 200)
	return ok
end

-- capture the exact payload handed to the CLI (real send still happens)
local last_payload
local real_prompt = herdr.prompt
herdr.prompt = function(target, text, cb)
	last_payload = text
	return real_prompt(target, text, cb)
end

-- The caller's own pane must NEVER be a target: while the test waits, the
-- caller is idle and would win the ready filter over a busy test agent.
-- Filter it out of every agent listing (routing, pickers, delivery, names).
assert(vim.env.HERDR_PANE_ID, "HERDR_PANE_ID must be set inside a herdr pane")
local real_agents = herdr.agents
herdr.agents = function(cb)
	real_agents(function(list)
		if not list then
			cb(nil)
			return
		end
		cb(vim.tbl_filter(function(a)
			return a.pane_id ~= vim.env.HERDR_PANE_ID
		end, list))
	end)
end

local function cli(argv)
	local r = vim.system(argv, { text = true }):wait()
	local ok, d = pcall(vim.json.decode, r.stdout)
	return ok and d or nil
end

-- Pane ids in the caller's tab. New panes are identified by DIFF around a
-- launch, never by agent name: earlier test/user agents may also be ask-N.
local function tab_panes()
	local d = cli({ "herdr", "pane", "list" })
	local set = {}
	for _, p in ipairs(d and d.result and d.result.panes or {}) do
		if p.tab_id == vim.env.HERDR_TAB_ID then
			set[p.pane_id] = true
		end
	end
	return set
end

local function new_pane(before)
	local found
	for id in pairs(tab_panes()) do
		if not before[id] then
			assert(not found, "more than one new pane appeared: " .. tostring(found) .. " + " .. id)
			found = id
		end
	end
	return found
end

local function pane_text(pane)
	local r = vim.system({ "herdr", "pane", "read", pane, "--source", "recent-unwrapped", "--lines", "80" }, { text = true }):wait()
	return r.stdout or ""
end

-- The input box is part of the VISIBLE screen, not the scrollback: staging
-- checks must read --source visible (and allow a moment for the paste to render).
local function pane_visible(pane)
	local r = vim.system({ "herdr", "pane", "read", pane, "--source", "visible", "--lines", "60" }, { text = true }):wait()
	return r.stdout or ""
end

-- Narrow panes WRAP long input lines (even mid-word) and, when the staged input
-- is taller than the pane, scroll its TOP out of view — only the bottom (footer +
-- comment tail) stays visible. Compact the screen to pure ASCII with no
-- whitespace: dropping non-ASCII bytes removes box-drawing rails, and dropping
-- whitespace re-joins both wrapped and mid-word-broken lines. Match BOTTOM-region
-- anchors (the review footer and the comment text), which survive overflow.
local function pane_visible_norm(pane)
	local s = pane_visible(pane)
	s = s:gsub("[\128-\255]", "") -- strip box rails / multibyte glyphs
	return (s:gsub("%s+", ""))
end

local function agent_status(pane)
	local d = cli({ "herdr", "agent", "get", pane })
	return d and d.result and d.result.agent and d.result.agent.agent_status or "unknown"
end

local function wait_idle(pane, timeout)
	return vim.wait(timeout or 90000, function()
		local s = agent_status(pane)
		return s == "idle" or s == "done"
	end, 1000)
end

local created_pane
uim.input = function(o, cb)
	if o.prompt and o.prompt:find("^Comment") then
		cb("e2e staging comment")
		return
	end
	cb(o.default or "Reply with OK only.")
end
vim.ui.select = function(items, _, cb)
	-- picker path: choose the created agent, never the caller's own pane
	for _, it in ipairs(items) do
		if it.pane_id == created_pane then
			cb(it)
			return
		end
	end
	cb(items[1])
end

-- Isolate ALL test panes in a dedicated NEW tab: override the caller env so
-- `pane split --current` and same-tab routing target that tab, never the
-- user's tab. The whole tab is closed on exit (success OR failure).
local test_tab = (function()
	local d = cli({
		"herdr", "tab", "create",
		"--workspace", vim.env.HERDR_WORKSPACE_ID,
		"--label", "herdr-ask-e2e",
		"--no-focus",
	})
	local t = d and d.result and d.result.tab and d.result.tab.tab_id
	assert(t, "could not create the e2e test tab")
	local p
	for _, pane in ipairs(cli({ "herdr", "pane", "list" }).result.panes) do
		if pane.tab_id == t then
			p = pane.pane_id
			break
		end
	end
	assert(p, "e2e test tab has no initial pane")
	vim.env.HERDR_TAB_ID, vim.env.HERDR_PANE_ID = t, p
	vim.api.nvim_create_autocmd("VimLeavePre", {
		callback = function()
			vim.system({ "herdr", "tab", "close", t }):wait()
		end,
	})
	return t
end)()
print("e2e test tab: " .. test_tab .. " (auto-closed on exit)")

require("herdr-ask").setup({ confirm = false, kind = "opencode" })
vim.cmd.edit(root .. "/README.md")
vim.api.nvim_win_set_cursor(0, { 5, 0 })

-- 1) delegate: new agent via split + start + prompt
local before = tab_panes()
require("herdr-ask").ask({ new = true })
assert(wait_for("sent README.md:5"), "delegate send did not complete: " .. vim.inspect(messages))
print("PASS delegate (new agent + send)")

created_pane = new_pane(before)
assert(created_pane, "created agent pane not found")
print("created pane: " .. created_pane)

-- 2) explicit target send
messages = {}
require("herdr-ask").ask({ target = created_pane })
assert(wait_for("sent README.md:5"), "explicit-target send failed: " .. vim.inspect(messages))
print("PASS explicit target send")

-- 3) resolution among same-tab agents (caller pane excluded by the harness):
-- lone ready test agent auto-targeted, or busy picker chooses it
messages = {}
require("herdr-ask").ask({})
assert(wait_for("sent README.md:5"), "picker-path send failed: " .. vim.inspect(messages))
print("PASS picker resolution send")

-- 3b) real x-mode mapping path: the mapping runs while Visual mode is still
-- active; the charwise selection must arrive as an exact column reference.
-- Use a dedicated ASCII scratch file (NOT README line 5): columns are bytes,
-- so a multibyte glyph under the cursor would shift the expected span and make
-- the assertion depend on unrelated README edits.
messages = {}
local xfile = root .. "/.e2e-xmode.txt"
vim.fn.writefile({ "abcdef", "ghijkl" }, xfile)
vim.cmd.edit(xfile)
vim.keymap.set("x", "<F13>", function()
	require("herdr-ask").ask({ visual = true })
end, { buffer = 0 })
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("v2l<F13>", true, false, true), "xt", false)
assert(wait_for("sent .e2e-xmode.txt:1:1-3"), "x-mode mapping send failed: " .. vim.inspect(messages))
print("PASS x-mode mapping (charwise .e2e-xmode.txt:1:1-3)")
vim.cmd.edit(root .. "/README.md")
vim.api.nvim_win_set_cursor(0, { 5, 0 })
vim.fn.delete(xfile)

-- 4) diagnostics payload: an LSP-style diagnostic in the captured range must
-- ride along in the real send (injected via vim.diagnostic, the same API LSP uses)
local diag_ns = vim.api.nvim_create_namespace("herdr-ask-e2e")
vim.diagnostic.set(diag_ns, vim.api.nvim_get_current_buf(), {
	{ lnum = 4, col = 0, severity = vim.diagnostic.severity.ERROR, message = "e2e injected error", source = "e2e" },
})
messages = {}
require("herdr-ask").ask({ target = created_pane })
assert(wait_for("sent README.md:5"), "diagnostics send failed: " .. vim.inspect(messages))
assert(
	last_payload and last_payload:find("diagnostics:\nline 5: ERROR: e2e injected error [e2e]", 1, true),
	"diagnostics block missing from payload: " .. tostring(last_payload)
)
vim.diagnostic.reset(diag_ns)
print("PASS diagnostics payload (line 5: ERROR … [e2e])")

-- 5) foreign project: no agent in a fresh tmp repo -> auto launch there.
-- A project slash command is planted first so step 6 can execute it.
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.system({ "git", "-C", tmp, "init", "-q" }):wait()
vim.fn.writefile({ "-- foreign file", "local x = 1" }, tmp .. "/foreign.lua")
vim.fn.mkdir(tmp .. "/.opencode/commands", "p")
vim.fn.writefile({
	"---",
	"description: e2e probe command",
	"---",
	"Reply with E2E-SLASH-OK only. Do nothing else.",
}, tmp .. "/.opencode/commands/e2e-ok.md")
vim.cmd.edit(tmp .. "/foreign.lua")
vim.api.nvim_win_set_cursor(0, { 2, 0 })
messages = {}
local before_foreign = tab_panes()
require("herdr-ask").ask({})
assert(wait_for("sent foreign.lua:2"), "foreign-project delegate failed: " .. vim.inspect(messages))
local foreign_pane = new_pane(before_foreign)
assert(foreign_pane, "foreign agent not launched in tmp repo")
print("PASS foreign-project delegate (pane " .. foreign_pane .. ")")

-- 6) slash command: discovery lists the planted command; asking "/e2e-ok"
-- delivers it via agent prompt and the agent EXECUTES it (pane shows OK)
local skills = require("herdr-ask.skills")
local found = false
for _, e in ipairs(skills.list("opencode", tmp .. "/foreign.lua")) do
	if e.insert == "/e2e-ok " then
		found = true
	end
end
assert(found, "planted /e2e-ok command not discovered")
assert(wait_idle(foreign_pane), "foreign agent never became idle")
messages = {}
require("herdr-ask").ask({ target = foreign_pane, question = "/e2e-ok" })
assert(wait_for("sent foreign.lua:2"), "slash send failed: " .. vim.inspect(messages))
assert(last_payload and last_payload:find("/e2e-ok", 1, true) == 1, "slash question not first in payload")
local executed = vim.wait(120000, function()
	return pane_text(foreign_pane):find("E2E-SLASH-OK", 1, true) ~= nil
end, 2000)
assert(executed, "agent did not execute /e2e-ok (no E2E-SLASH-OK in pane):\n" .. pane_text(foreign_pane))
print("PASS slash command executed agent-side (/e2e-ok → OK)")

-- 7) annotation staging: send-text pastes the review list WITHOUT submitting
assert(wait_idle(foreign_pane), "foreign agent busy before staging")
require("herdr-ask").comment_range(1, 2)
messages = {}
require("herdr-ask").send_all({ submit = false })
assert(wait_for("sent 1 comment(s)"), "staging send failed: " .. vim.inspect(messages))
local staged = vim.wait(8000, function()
	local s = pane_visible_norm(foreign_pane)
	-- bottom-region anchors: the comment text and the review-list footer
	return s:find("stagingcomment", 1, true) ~= nil and s:find("Pleaseaddresseachcomment", 1, true) ~= nil
end, 500)
assert(staged, "staged list not visible in pane:\n" .. pane_visible(foreign_pane))
vim.wait(3000)
assert(agent_status(foreign_pane) ~= "working", "staging must NOT submit (agent started working)")
assert(require("herdr-ask").statusline() == "", "comments not cleared after send")
print("PASS annotation staging (pasted, not submitted, cleared)")

-- 8) session resume: the foreign agent's session was recorded; close its
-- pane, ask again -> a new pane resumes the SAME session id.
local db_path = vim.fn.stdpath("data") .. "/herdr-ask/sessions.json"
local recorded_id
local recorded = vim.wait(30000, function()
	local ok, lines = pcall(vim.fn.readfile, db_path)
	if not ok then
		return false
	end
	local ok2, db = pcall(vim.json.decode, table.concat(lines, "\n"))
	if ok2 and db[tmp] and db[tmp].session_id then
		recorded_id = db[tmp].session_id
		return true
	end
	return false
end, 1000)
assert(recorded and recorded_id, "session not recorded for tmp repo")
vim.system({ "herdr", "pane", "close", foreign_pane }):wait()
vim.wait(2000)
messages = {}
local before_resume = tab_panes()
require("herdr-ask").ask({})
assert(wait_for("resuming " .. recorded_id), "resume not announced: " .. vim.inspect(messages))
assert(wait_for("sent foreign.lua:2"), "resume send failed: " .. vim.inspect(messages))
local resumed_pane = new_pane(before_resume)
assert(resumed_pane, "resumed agent pane not found")
local same_session = vim.wait(30000, function()
	local d = cli({ "herdr", "agent", "get", resumed_pane })
	local s = d and d.result and d.result.agent and d.result.agent.agent_session
	return s and s.value == recorded_id
end, 1000)
assert(same_session, "resumed agent reports a different session id")
print("PASS session resume (closed pane → same session " .. recorded_id .. ")")

-- 9) set_kind: :HerdrAgent switches the DEFAULT ask kind — NO pane is launched.
messages = {}
local before_kind = tab_panes()
local agents_mod9 = require("herdr-ask.agents")
require("herdr-ask").set_kind("claude")
assert(wait_for("default ask agent"), "set_kind did not report: " .. vim.inspect(messages))
assert(agents_mod9.get_default_kind("opencode") == "claude", "default kind not persisted")
assert(new_pane(before_kind) == nil, "set_kind must NOT launch a pane")
-- reset to the setup default; still no pane
require("herdr-ask").set_kind("")
assert(agents_mod9.get_default_kind("opencode") == "opencode", "default kind not reset")
assert(new_pane(before_kind) == nil, "set_kind reset must NOT launch a pane")
-- command level: :HerdrAgent claude sets; :HerdrAgent "" (quoted empty)
-- RESETS — it must not fall through to the no-arg picker.
vim.opt.rtp:prepend(root)
vim.cmd("runtime plugin/herdr-ask.lua")
messages = {}
vim.cmd("HerdrAgent claude")
assert(wait_for("default ask agent"), ":HerdrAgent set failed: " .. vim.inspect(messages))
assert(agents_mod9.get_default_kind("opencode") == "claude", "command kind not persisted")
messages = {}
vim.cmd('HerdrAgent ""')
assert(wait_for("reset to"), ':HerdrAgent "" did not reset: ' .. vim.inspect(messages))
assert(agents_mod9.get_default_kind("opencode") == "opencode", "command reset failed")
assert(new_pane(before_kind) == nil, ":HerdrAgent must NOT launch a pane")
print("PASS set_kind (Lua + command set/reset, no pane launched)")

-- 10) model config: :HerdrModel persists and clears a kind's model. No live
-- codex agent exists here, so no restart is offered. Any pre-existing user
-- value is restored afterwards.
local agents_mod = require("herdr-ask.agents")
local prev_model = agents_mod.get_model("codex", {})
require("herdr-ask").change_model("codex", "e2e-model")
assert(agents_mod.get_model("codex", {}) == "e2e-model", "model not persisted")
require("herdr-ask").change_model("codex", "")
assert(agents_mod.get_model("codex", {}) == nil, "model not cleared")
agents_mod.set_model("codex", prev_model)
print("PASS model config (persist + clear)")

-- 11) annotation auto-launch: with NO same-tab agent left, submit launches one
-- and prompts the review after ready. Close all test panes first; use a
-- throwaway repo so any agent edit stays contained.
for _, p in ipairs({ created_pane, resumed_pane }) do
	if p then
		vim.system({ "herdr", "pane", "close", p }):wait()
	end
end
vim.wait(2000)
local tmp2 = vim.fn.tempname()
vim.fn.mkdir(tmp2, "p")
vim.system({ "git", "-C", tmp2, "init", "-q" }):wait()
vim.fn.writefile({ "-- auto scratch", "local z = 3" }, tmp2 .. "/scratch.lua")
vim.cmd.edit(tmp2 .. "/scratch.lua")
vim.api.nvim_win_set_cursor(0, { 2, 0 })
require("herdr-ask").comment_range(2, 2)
messages = {}
local before_auto = tab_panes()
require("herdr-ask").send_all({ submit = true })
assert(wait_for("sent 1 comment(s)"), "auto-launch submit failed: " .. vim.inspect(messages))
local auto_pane = new_pane(before_auto)
assert(auto_pane, "auto-launch did not create an agent pane")
assert(require("herdr-ask").statusline() == "", "comments not cleared after auto-launch")
vim.system({ "herdr", "pane", "close", auto_pane }):wait()
vim.fn.delete(tmp2, "rf")
print("PASS annotation auto-launch (no agent → launched + prompted, comment cleared)")

print("E2E ALL PASS (test tab " .. test_tab .. " auto-closes on exit)")