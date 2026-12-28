-- Headless unit tests: nvim -l tests/history.lua   (from the plugin root)
-- Prompt history store: newest-first, dedupe-to-front, cap, persistence,
-- empty-text guard, multiline preservation.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

-- Isolate stdpath("data") so the real user history cannot leak into tests.
vim.env.XDG_DATA_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_DATA_HOME, "p")

local history = require("herdr-ask.history")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

check("history: empty initially", #history.list() == 0)

history.add("first question", "opencode")
history.add("second question", "claude")
local l = history.list()
check("history: newest first", l[1].text == "second question" and l[2].text == "first question", vim.inspect(l))
check("history: kind + ts stored", l[1].kind == "claude" and type(l[1].ts) == "number")

-- identical text moves to front instead of duplicating
history.add("first question", "opencode")
l = history.list()
check("history: dedupe moves to front", #l == 2 and l[1].text == "first question", vim.inspect(l))

-- empty / whitespace-only / non-string are ignored
history.add("")
history.add("   \n  ")
history.add(nil)
check("history: empty ignored", #history.list() == 2)

-- multiline text survives a round trip
history.add("line one\nline two", "opencode")
check("history: multiline preserved", history.list()[1].text == "line one\nline two")
check("history: texts() plain list", history.texts()[1] == "line one\nline two")

-- cap drops the oldest
history.cap = 5
for i = 1, 7 do
	history.add("q" .. i, "opencode")
end
l = history.list()
check("history: capped", #l == 5, #l)
check("history: newest kept, oldest dropped", l[1].text == "q7" and l[5].text == "q3", vim.inspect(l))
history.cap = 100

-- persistence: a fresh module load reads the same file
package.loaded["herdr-ask.history"] = nil
local h2 = require("herdr-ask.history")
check("history: persisted across reload", h2.list()[1].text == "q7", vim.inspect(h2.list()))

if failures > 0 then
	print(("history: %d FAILURES"):format(failures))
	vim.cmd("cq")
else
	print("history: ALL PASS")
end