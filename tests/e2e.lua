-- Live end-to-end inside a herdr pane (headless):
--   nvim --headless --cmd "set rtp+=<plugin root>" -l tests/e2e.lua
-- Stubs vim.ui.input/select; confirm=false. Creates a real agent pane in the
-- caller's tab, sends three payloads, prints the created pane id for cleanup.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

assert(vim.env.HERDR_ENV == "1", "must run inside a herdr pane")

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

local created_pane
vim.ui.input = function(_, cb)
	cb("Reply with OK only.")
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

require("herdr-ask").setup({ confirm = false, kind = "opencode" })
vim.cmd.edit(root .. "/README.md")
vim.api.nvim_win_set_cursor(0, { 5, 0 })

-- 1) delegate: new agent via split + start + prompt
require("herdr-ask").ask({ new = true })
assert(wait_for("sent README.md:5"), "delegate send did not complete: " .. vim.inspect(messages))
print("PASS delegate (new agent + send)")

-- find the created pane via herdr agent list
local r = vim.system({ "herdr", "agent", "list" }, { text = true }):wait()
local agents = vim.json.decode(r.stdout).result.agents
for _, a in ipairs(agents) do
	if a.name and a.name:match("^ask%-") and a.workspace_id == vim.env.HERDR_WORKSPACE_ID then
		created_pane = a.pane_id
	end
end
assert(created_pane, "created agent pane not found")
print("created pane: " .. created_pane)

-- 2) explicit target send
messages = {}
require("herdr-ask").ask({ target = created_pane })
assert(wait_for("sent README.md:5"), "explicit-target send failed: " .. vim.inspect(messages))
print("PASS explicit target send")

-- 3) resolution via picker (caller pane + created agent share the tab)
messages = {}
require("herdr-ask").ask({})
assert(wait_for("sent README.md:5"), "picker-path send failed: " .. vim.inspect(messages))
print("PASS picker resolution send")

-- 3b) real x-mode mapping path: the mapping runs while Visual mode is still
-- active; the charwise selection must arrive as an exact column reference
messages = {}
vim.keymap.set("x", "<F13>", function()
	require("herdr-ask").ask({ visual = true })
end, { buffer = 0 })
vim.api.nvim_win_set_cursor(0, { 5, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("v2l<F13>", true, false, true), "xt", false)
assert(wait_for("sent README.md:5:1-3"), "x-mode mapping send failed: " .. vim.inspect(messages))
print("PASS x-mode mapping (charwise README.md:5:1-3)")

-- 4) foreign project: no agent in a fresh tmp repo -> auto launch there
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.system({ "git", "-C", tmp, "init", "-q" }):wait()
vim.fn.writefile({ "-- foreign file", "local x = 1" }, tmp .. "/foreign.lua")
vim.cmd.edit(tmp .. "/foreign.lua")
vim.api.nvim_win_set_cursor(0, { 2, 0 })
messages = {}
require("herdr-ask").ask({})
assert(wait_for("sent foreign.lua:2"), "foreign-project delegate failed: " .. vim.inspect(messages))
local r2 = vim.system({ "herdr", "agent", "list" }, { text = true }):wait()
local foreign_pane
for _, a in ipairs(vim.json.decode(r2.stdout).result.agents) do
	if a.name and a.name:match("^ask%-") and a.cwd == tmp then
		foreign_pane = a.pane_id
	end
end
assert(foreign_pane, "foreign agent not launched in tmp repo")
print("PASS foreign-project delegate (pane " .. foreign_pane .. ")")

print("E2E ALL PASS; cleanup panes: " .. created_pane .. " " .. foreign_pane)