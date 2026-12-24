-- Headless unit tests: nvim -l tests/sessions.lua   (from the plugin root)
-- Session memory: per-kind resume argv, project keys, save/lookup, record.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local sessions = require("herdr-ask.sessions")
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

-- resume argv per kind (verified CLI spellings)
local function eq(a, b)
	return vim.deep_equal(a, b)
end
check("resume opencode", eq(sessions.resume_args("opencode", "ses_1"), { "--session", "ses_1" }))
check("resume claude", eq(sessions.resume_args("claude", "uuid-1"), { "--resume", "uuid-1" }))
check("resume codex", eq(sessions.resume_args("codex", "roll-1"), { "resume", "roll-1" }))
check("resume unsupported kind", sessions.resume_args("gemini", "x") == nil)
check("resume empty id", sessions.resume_args("opencode", "") == nil)
check("resume nil id", sessions.resume_args("opencode", nil) == nil)
check(
	"resume override",
	eq(sessions.resume_args("opencode", "s", { opencode = { "--continue", "$ID" } }), { "--continue", "s" })
)
check("resume override disables", sessions.resume_args("opencode", "s", { opencode = false }) == nil)
check(
	"resume override adds kind",
	eq(sessions.resume_args("gemini", "s", { gemini = { "--resume", "$ID" } }), { "--resume", "s" })
)

-- project key: git root wins, else the file's directory
check("key git root", sessions.key("/r/sub/f.lua", { root = "/r" }) == "/r")
check("key dirname fallback", sessions.key("/r/sub/f.lua", nil) == "/r/sub")

-- save/lookup roundtrip in an isolated storage dir
local dir = vim.fn.tempname()
sessions.dir = dir
local git = { root = "/proj" }
sessions.save("/proj/a.lua", "opencode", "ses_a", "ask-1", "w1:p2", git)
local e = sessions.lookup("/proj/b.lua", "opencode", git)
check("lookup same project", e and e.session_id == "ses_a" and e.name == "ask-1", vim.inspect(e))
check("lookup kind mismatch", sessions.lookup("/proj/a.lua", "claude", git) == nil)
check("lookup other project", sessions.lookup("/else/a.lua", "opencode", { root = "/else" }) == nil)
-- a newer session for the same project replaces the old one
sessions.save("/proj/c.lua", "opencode", "ses_b", "ask-2", "w1:p3", git)
check("lookup latest wins", sessions.lookup("/proj/a.lua", "opencode", git).session_id == "ses_b")
-- corrupt storage is tolerated (fresh start, then writable again)
vim.fn.writefile({ "{not json" }, dir .. "/sessions.json")
check("lookup corrupt db", sessions.lookup("/proj/a.lua", "opencode", git) == nil)
sessions.save("/proj/a.lua", "opencode", "ses_c", "ask-3", "w1:p4", git)
check("save after corrupt db", sessions.lookup("/proj/a.lua", "opencode", git).session_id == "ses_c")

-- record: herdr agent_session identity lands in the store
local saved_get = herdr.agent_get
herdr.agent_get = function(_, cb)
	cb({ agent_session = { kind = "id", value = "ses_rec" } })
end
sessions.record("/proj/d.lua", "opencode", { pane_id = "w1:p5", name = "ask-9" }, git)
check("record saves session", sessions.lookup("/proj/d.lua", "opencode", git).session_id == "ses_rec")
-- no identity reported: nothing recorded (a retry is scheduled, not asserted)
herdr.agent_get = function(_, cb)
	cb({})
end
sessions.record("/other/d.lua", "opencode", { pane_id = "w1:p6", name = "ask-10" }, { root = "/other" })
check("record without identity", sessions.lookup("/other/d.lua", "opencode", { root = "/other" }) == nil)
herdr.agent_get = saved_get

vim.fn.delete(dir, "rf")
print(failures == 0 and "ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end