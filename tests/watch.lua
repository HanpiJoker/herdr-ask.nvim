-- Live watch integration (headless): nvim -l tests/watch.lua
-- Exercises: baseline -> external write -> auto-reload + diff highlights +
-- notify + feed entry; modified buffer -> conflict (no clobber); feed render.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local watch = require("herdr-ask.watch")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

local tmp = vim.fn.tempname() .. ".lua"
vim.fn.writefile({ "line one", "line two", "line three" }, tmp)
vim.cmd.edit(tmp)
local buf = vim.api.nvim_get_current_buf()

local notified = {}
vim.notify = function(msg)
	notified[#notified + 1] = msg
end

watch.setup({ interval = 150, highlight_ms = 5000, notify = true })
vim.wait(500, function()
	return false
end) -- let the baseline settle

-- 1) external edit: change line 2, append line 4
vim.fn.writefile({ "line one", "line TWO changed", "line three", "line four" }, tmp)
local ok = vim.wait(5000, function()
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	return lines[2] == "line TWO changed" and #lines == 4
end, 50)
check("live reload", ok)
local ch = watch.changes()
check("change recorded +a -r", #ch >= 1 and ch[1].added >= 1 and ch[1].removed >= 1, vim.inspect(ch[1]))
local nsid = vim.api.nvim_get_namespaces()["herdr-ask-watch"]
local marks = vim.api.nvim_buf_get_extmarks(buf, nsid, 0, -1, {})
check("changed lines highlighted", #marks > 0)
check("notify sent", #notified > 0, vim.inspect(notified))

-- 2) conflict: buffer modified locally, agent writes again -> no clobber
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "local edit", "line TWO changed", "line three", "line four" })
vim.wait(300, function()
	return false
end)
vim.fn.writefile({ "agent edit", "line TWO changed", "line three", "line four" }, tmp)
local ok2 = vim.wait(5000, function()
	for _, c in ipairs(watch.changes()) do
		if c.conflict then
			return true
		end
	end
	return false
end, 50)
check("conflict recorded", ok2)
check("modified buffer not clobbered", vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "local edit")

-- 3) feed renders entries
watch.toggle_feed()
local fbuf
for _, b in ipairs(vim.api.nvim_list_bufs()) do
	if vim.bo[b].filetype == "herdrchanges" then
		fbuf = b
	end
end
check("feed buffer exists", fbuf ~= nil)
if fbuf then
	local text = table.concat(vim.api.nvim_buf_get_lines(fbuf, 0, -1, false), "\n")
	check("feed lists change + conflict", text:find("conflict", 1, true) ~= nil and text:find("+", 1, true) ~= nil, text)
end
watch.toggle_feed()

watch.stop()
os.remove(tmp)
print(failures == 0 and "WATCH ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end