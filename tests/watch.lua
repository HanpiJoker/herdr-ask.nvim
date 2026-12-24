-- Live watch integration (headless): nvim -l tests/watch.lua
-- Exercises the fs_event directory backend: baseline -> external write ->
-- auto-reload + diff highlights + notify + feed; atomic rename detection;
-- snapshot + native diff review; save keeps the frozen snapshot; modified buffer ->
-- conflict (no clobber); feed render.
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
local original = { "line one", "line two", "line three" }
vim.fn.writefile(original, tmp)
vim.cmd.edit(tmp)
local buf = vim.api.nvim_get_current_buf()
local origin_tab = vim.api.nvim_get_current_tabpage()

local notified = {}
vim.notify = function(msg)
	notified[#notified + 1] = msg
end

watch.setup({ debounce_ms = 80, interval = 150, highlight_ms = 5000, notify = true })
check("backend is fs_event", watch.backend() == "fs_event", tostring(watch.backend()))
check("watch commands registered", vim.api.nvim_get_commands({}).HerdrChanges ~= nil and vim.api.nvim_get_commands({}).HerdrDiff ~= nil)
vim.wait(300, function()
	return false
end) -- let the baseline settle

-- 0) buffer opened AFTER setup: its FIRST external edit must reload (the old
-- code only baselined on the first fs event and silently swallowed the edit)
local tmp_late = vim.fn.tempname() .. ".lua"
vim.fn.writefile({ "late one", "late two" }, tmp_late)
vim.cmd.edit(tmp_late)
local late_buf = vim.api.nvim_get_current_buf()
vim.fn.writefile({ "late one", "late TWO edited" }, tmp_late)
local ok_late = vim.wait(5000, function()
	return vim.api.nvim_buf_get_lines(late_buf, 0, -1, false)[2] == "late TWO edited"
end, 50)
check("first edit after late open reloaded", ok_late)
vim.api.nvim_set_current_buf(buf)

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
check("snapshot kept pre-agent content", vim.deep_equal(watch.snapshot(buf), original), vim.inspect(watch.snapshot(buf)))

-- 2) atomic write (write-temp + rename): directory watcher must still catch it
local tmp2 = tmp .. ".new"
vim.fn.writefile({ "line one", "line TWO changed", "line three", "line four", "line FIVE via rename" }, tmp2)
os.rename(tmp2, tmp)
local ok_rename = vim.wait(5000, function()
	return #vim.api.nvim_buf_get_lines(buf, 0, -1, false) == 5
end, 50)
check("atomic rename detected + reloaded", ok_rename)

-- 3) native diff review of the accumulated agent changes
watch.review(buf)
local review_tab = vim.api.nvim_get_current_tabpage()
check("review opens a new tab", review_tab ~= origin_tab)
local wins = vim.api.nvim_tabpage_list_wins(review_tab)
check("review has two diff windows", #wins == 2, tostring(#wins))
local all_diff = true
for _, w in ipairs(wins) do
	if not vim.wo[w].diff then
		all_diff = false
	end
end
check("both windows in diff mode", all_diff)
local oldbuf
for _, w in ipairs(wins) do
	local b = vim.api.nvim_win_get_buf(w)
	if vim.api.nvim_buf_get_name(b):find("(before agent)", 1, true) then
		oldbuf = b
	end
end
check("snapshot pane present", oldbuf ~= nil)
if oldbuf then
	check("snapshot pane holds original", vim.deep_equal(vim.api.nvim_buf_get_lines(oldbuf, 0, -1, false), original))
end
-- q closes the review and returns to the origin tab
vim.api.nvim_feedkeys("q", "mx", false)
vim.wait(1000, function()
	return vim.api.nvim_get_current_tabpage() == origin_tab
end, 20)
check("q closes review tab", vim.api.nvim_get_current_tabpage() == origin_tab)
check("q mapping removed from file buffer", vim.tbl_isempty(vim.fn.maparg("q", "n", false, true)), vim.inspect(vim.fn.maparg("q", "n", false, true)))

-- 3b) a pre-existing buffer-local q must survive the review (restored on close)
vim.keymap.set("n", "q", function() end, { buffer = buf, desc = "user-q" })
watch.review(buf)
vim.api.nvim_feedkeys("q", "mx", false)
vim.wait(1000, function()
	return vim.api.nvim_get_current_tabpage() == origin_tab
end, 20)
local restored = vim.fn.maparg("q", "n", false, true)
check("pre-existing buffer q restored", restored.desc == "user-q", vim.inspect(restored))
vim.keymap.del("n", "q", { buffer = buf })

-- 3c) frozen baseline survives buffer wipe + reopen (path-keyed round baseline)
vim.api.nvim_buf_delete(late_buf, { force = true })
vim.cmd.edit(tmp_late)
local reopened_late = vim.api.nvim_get_current_buf()
check(
	"snapshot survives buffer wipe+reopen",
	vim.deep_equal(watch.snapshot(reopened_late), { "late one", "late two" }),
	vim.inspect(watch.snapshot(reopened_late))
)
vim.api.nvim_set_current_buf(buf)

-- 4) save keeps the frozen snapshot; the agent delta accumulates across saves
vim.cmd("write")
vim.wait(200, function()
	return false
end)
check("save keeps frozen snapshot", vim.deep_equal(watch.snapshot(buf), original), vim.inspect(watch.snapshot(buf)))
vim.fn.writefile({
	"line one",
	"line TWO changed",
	"line three",
	"line four",
	"line FIVE via rename",
	"line SIX after save",
}, tmp)
local ok_accum = vim.wait(5000, function()
	return #vim.api.nvim_buf_get_lines(buf, 0, -1, false) == 6
end, 50)
check("second agent write after save reloaded", ok_accum)
check(
	"snapshot still original after accumulation",
	vim.deep_equal(watch.snapshot(buf), original),
	vim.inspect(watch.snapshot(buf))
)

-- 5) conflict: buffer modified locally, agent writes again -> no clobber
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "local edit", "x", "y", "z", "w" })
vim.wait(200, function()
	return false
end)
vim.fn.writefile({ "agent edit", "x", "y", "z", "w" }, tmp)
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

-- 5b) conflict path captures the user's current (unsaved) content as baseline
local tmp3 = vim.fn.tempname() .. ".lua"
vim.fn.writefile({ "a", "b" }, tmp3)
vim.cmd.edit(tmp3)
local buf3 = vim.api.nvim_get_current_buf()
vim.wait(300, function()
	return false
end) -- let baseline attach settle
vim.api.nvim_buf_set_lines(buf3, 0, -1, false, { "local a", "local b" })
vim.wait(200, function()
	return false
end)
vim.fn.writefile({ "agent a", "agent b" }, tmp3)
local ok_conf3 = vim.wait(5000, function()
	for _, c in ipairs(watch.changes()) do
		if c.conflict and c.path == tmp3 then
			return true
		end
	end
	return false
end, 50)
check("fresh-file conflict recorded", ok_conf3, vim.inspect(watch.changes()[1]))
check(
	"conflict captures user content as baseline",
	vim.deep_equal(watch.snapshot(buf3), { "local a", "local b" }),
	vim.inspect(watch.snapshot(buf3))
)
check("conflict buffer not clobbered", vim.deep_equal(vim.api.nvim_buf_get_lines(buf3, 0, -1, false), { "local a", "local b" }))
vim.api.nvim_set_current_buf(buf)

-- 6) feed renders entries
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
	check(
		"feed lists change + conflict",
		text:find("conflict", 1, true) ~= nil and text:find("+", 1, true) ~= nil,
		text
	)
	check("feed header mentions review", text:find("review", 1, true) ~= nil, text)
end
watch.toggle_feed()

-- 7) mark_reviewed is the only way the frozen baseline advances mid-round
check("mark_reviewed advances baseline", watch.mark_reviewed(tmp) == true and watch.snapshot(buf) == nil)
check("mark_reviewed idempotent", watch.mark_reviewed(tmp) == false)

watch.stop()
check("watch commands removed on stop", vim.api.nvim_get_commands({}).HerdrChanges == nil and vim.api.nvim_get_commands({}).HerdrDiff == nil)
os.remove(tmp)
os.remove(tmp_late)
os.remove(tmp3)
print(failures == 0 and "WATCH ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end