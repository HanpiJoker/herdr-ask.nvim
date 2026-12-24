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
local notify_levels = {}
vim.notify = function(msg, level)
	local n = #notified + 1
	notified[n] = msg
	-- Explicit index: nil levels would not extend a plain #-indexed table.
	notify_levels[n] = level or vim.log.levels.INFO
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
local wins = {}
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(review_tab)) do
	-- The auto-opened help float is editor-relative; only normal windows are
	-- the two diff panes.
	if vim.api.nvim_win_get_config(w).relative == "" then
		wins[#wins + 1] = w
	end
end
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
-- auto-merge keeps the user's edit (possibly inside conflict markers) and
-- never replaces it with the agent's content; the old warning-only path is
-- covered explicitly in the merge section (merge=false / no base).
local buf_text_5 = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
check("modified buffer not clobbered", buf_text_5:find("local edit", 1, true) ~= nil, buf_text_5)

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
local buf3_text = table.concat(vim.api.nvim_buf_get_lines(buf3, 0, -1, false), "\n")
check(
	"conflict buffer not clobbered",
	buf3_text:find("local a", 1, true) ~= nil and buf3_text:find("local b", 1, true) ~= nil,
	buf3_text
)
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

-- =====================================================================
-- New features: hunk splice/apply/revert, hunk float, feed, help float,
-- tab review enhancements.
-- =====================================================================

local function tslice(lines, start, count)
	local out = {}
	for i = start, start + count - 1 do
		out[#out + 1] = lines[i]
	end
	return out
end

local function didx(a, b)
	local sa = #a == 0 and "" or table.concat(a, "\n") .. "\n"
	local sb = #b == 0 and "" or table.concat(b, "\n") .. "\n"
	return vim.diff(sa, sb, { result_type = "indices", algorithm = "histogram" })
end

local function win_title(w)
	local t = vim.api.nvim_win_get_config(w).title
	if type(t) == "table" then
		local parts = {}
		for _, chunk in ipairs(t) do
			parts[#parts + 1] = chunk[1] or ""
		end
		return table.concat(parts)
	end
	return t or ""
end

local function editor_floats()
	local out = {}
	for _, w in ipairs(vim.api.nvim_list_wins()) do
		if vim.api.nvim_win_get_config(w).relative == "editor" then
			out[#out + 1] = w
		end
	end
	return out
end

local function find_float(needle)
	for _, w in ipairs(editor_floats()) do
		if win_title(w):find(needle, 1, true) then
			return w
		end
	end
	return nil
end

local function press(keys)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

-- A) vim.diff index conventions + pure _replace_range splice engine
check(
	"diff indices: pure add is {start_a,0,start_b,n}",
	vim.deep_equal(didx({ "a", "b", "c" }, { "a", "b", "X", "c" }), { { 2, 0, 3, 1 } })
)
check(
	"diff indices: add at start start_a=0",
	vim.deep_equal(didx({ "a", "b" }, { "X", "a", "b" }), { { 0, 0, 1, 1 } })
)
check(
	"diff indices: pure delete is {start_a,n,start_b,0}",
	vim.deep_equal(didx({ "a", "b", "c" }, { "a", "c" }), { { 2, 1, 1, 0 } })
)
check(
	"diff indices: delete all has start_b=0",
	vim.deep_equal(didx({ "a", "b" }, {}), { { 1, 2, 0, 0 } })
)
check(
	"diff indices: empty baseline add has start_a=0",
	vim.deep_equal(didx({}, { "X" }), { { 0, 0, 1, 1 } })
)

local r_base = { "a", "b", "c", "d" }
local r_change = watch._replace_range(r_base, 2, 2, { "B", "C" })
check("replace_range change", vim.deep_equal(r_change, { "a", "B", "C", "d" }), vim.inspect(r_change))
check("replace_range does not mutate input", vim.deep_equal(r_base, { "a", "b", "c", "d" }))
local r_ins_after = watch._replace_range(r_base, 1, 0, { "X" })
check("replace_range insert after line 1", vim.deep_equal(r_ins_after, { "a", "X", "b", "c", "d" }), vim.inspect(r_ins_after))
local r_ins_start = watch._replace_range(r_base, 0, 0, { "X" })
check("replace_range insert at start", vim.deep_equal(r_ins_start, { "X", "a", "b", "c", "d" }), vim.inspect(r_ins_start))
local r_ins_end = watch._replace_range(r_base, 4, 0, { "X" })
check("replace_range insert at end", vim.deep_equal(r_ins_end, { "a", "b", "c", "d", "X" }), vim.inspect(r_ins_end))
local r_del = watch._replace_range(r_base, 2, 2, {})
check("replace_range delete", vim.deep_equal(r_del, { "a", "d" }), vim.inspect(r_del))
check("replace_range insert into empty", vim.deep_equal(watch._replace_range({}, 0, 0, { "X" }), { "X" }))
check("replace_range delete all", vim.deep_equal(watch._replace_range({ "a", "b" }, 1, 2, {}), {}))

-- synthetic multi-hunk apply-all / revert-all round trip
local syn_base = { "1", "2", "3", "4", "5", "6", "7" }
local syn_cur = { "1", "TWO", "3", "4", "five-a", "five-b", "6", "7" }
local applied = vim.deepcopy(syn_base)
while true do
	local idx = didx(applied, syn_cur)
	if #idx == 0 then
		break
	end
	local sa, ca, sb, cb = unpack(idx[1])
	applied = watch._replace_range(applied, sa, ca, tslice(syn_cur, sb, cb))
end
check("synthetic apply all hunks -> baseline == current", vim.deep_equal(applied, syn_cur), vim.inspect(applied))
local reverted = vim.deepcopy(syn_cur)
while true do
	local idx = didx(syn_base, reverted)
	if #idx == 0 then
		break
	end
	local sa, ca, sb, cb = unpack(idx[1])
	reverted = watch._replace_range(reverted, sb, cb, tslice(syn_base, sa, ca))
end
check("synthetic revert all hunks restores baseline", vim.deep_equal(reverted, syn_base), vim.inspect(reverted))

-- B) apply_hunk / revert_hunk / review_float on a real tmp file
watch.setup({ debounce_ms = 80, interval = 150, highlight_ms = 5000, notify = true })
local tf = vim.fn.tempname() .. ".lua"
local base_lines = {
	"alpha one",
	"alpha two",
	"alpha three",
	"alpha four",
	"alpha five",
	"alpha six",
	"alpha seven",
	"alpha eight",
}
vim.fn.writefile(base_lines, tf)
vim.cmd("edit! " .. vim.fn.fnameescape(tf))
local tbuf = vim.api.nvim_get_current_buf()
vim.wait(200, function()
	return false
end)
local agent_lines = {
	"alpha one",
	"alpha TWO agent",
	"alpha three",
	"alpha four",
	"inserted after four",
	"alpha five",
	"alpha six",
	"alpha eight",
}
vim.fn.writefile(agent_lines, tf)
local ok_multi = vim.wait(5000, function()
	return vim.deep_equal(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), agent_lines)
end, 50)
check("multi-hunk agent write reloaded", ok_multi)
check("multi-hunk baseline captured", vim.deep_equal(watch.snapshot(tbuf), base_lines), vim.inspect(watch.snapshot(tbuf)))
local h0 = watch.hunks(tf)
check("hunks reports 3 hunks", #h0 == 3, vim.inspect(h0))

local bad_ok, bad_err = watch.apply_hunk(tf, 0)
check("apply_hunk rejects invalid index", bad_ok == false and type(bad_err) == "string", tostring(bad_err))
local no_ok, no_err = watch.apply_hunk("/nonexistent/herdr-ask-test-path", 1)
check("apply_hunk refuses without snapshot", no_ok == false and type(no_err) == "string", tostring(no_err))

local ok_a1, err_a1 = watch.apply_hunk(tf, 1)
check("apply_hunk 1 succeeds", ok_a1 == true, tostring(err_a1))
local snap_after_a1 = watch.snapshot(tbuf)
check(
	"apply advances baseline (snapshot changes)",
	snap_after_a1 ~= nil and not vim.deep_equal(snap_after_a1, base_lines),
	vim.inspect(snap_after_a1)
)
check("apply does not touch live buffer", vim.deep_equal(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), agent_lines))
check("apply drops hunk count", #watch.hunks(tf) == 2, #watch.hunks(tf))

watch.review_float(tbuf)
local fwin = find_float("herdr review")
check("review_float opens editor-relative float", fwin ~= nil and vim.api.nvim_win_get_config(fwin).relative == "editor")
if fwin then
	local function flines_of()
		return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(fwin), 0, -1, false)
	end
	local flines = table.concat(flines_of(), "\n")
	check("float shows hunk 1/2", flines:find("hunk 1/2", 1, true) ~= nil, flines)
	check(
		"float has before/after sections",
		flines:find("before", 1, true) ~= nil and flines:find("after", 1, true) ~= nil,
		flines
	)
	check(
		"float embeds keys footer (separator + vertical keys)",
		flines:find("── keys ──", 1, true) ~= nil
			and flines:find("]c/[c  next/prev hunk", 1, true) ~= nil
			and flines:find("a      apply hunk", 1, true) ~= nil
			and flines:find("?      hide keys", 1, true) ~= nil,
		flines
	)
	check("float uses no separate help window", find_float(" keys ") == nil and #editor_floats() == 1, #editor_floats())
	local lines_visible = #flines_of()
	local h_visible = vim.api.nvim_win_get_height(fwin)
	local max_h = math.max(3, math.min(30, vim.o.lines - 6))
	press("?")
	local hidden = flines_of()
	local hidden_text = table.concat(hidden, "\n")
	check(
		"? hides embedded keys footer",
		#hidden < lines_visible
			and hidden_text:find("── keys ──", 1, true) == nil
			and hidden_text:find("?      hide keys", 1, true) == nil
			and hidden_text:find("? keys", 1, true) ~= nil,
		hidden_text
	)
	check(
		"? in float never creates a help window",
		find_float(" keys ") == nil and #editor_floats() == 1,
		#editor_floats()
	)
	check(
		"float height tracks content (footer included) up to the cap",
		h_visible == math.min(max_h, lines_visible)
			and vim.api.nvim_win_get_height(fwin) == math.min(max_h, #hidden),
		string.format(
			"visible %d/%d hidden %d/%d cap %d",
			h_visible,
			lines_visible,
			vim.api.nvim_win_get_height(fwin),
			#hidden,
			max_h
		)
	)
	press("?")
	local shown = flines_of()
	local shown_text = table.concat(shown, "\n")
	check(
		"? restores embedded keys footer",
		#shown == lines_visible
			and shown_text:find("── keys ──", 1, true) ~= nil
			and shown_text:find("?      hide keys", 1, true) ~= nil,
		shown_text
	)
	check(
		"no help window after restoring footer",
		find_float(" keys ") == nil and #editor_floats() == 1,
		#editor_floats()
	)
	press("]c")
	local flines2 = table.concat(flines_of(), "\n")
	check("]c advances float to hunk 2/2", flines2:find("hunk 2/2", 1, true) ~= nil, flines2)
	press("a")
	local flines3 = table.concat(flines_of(), "\n")
	check("a in float applies hunk and re-renders hunk 1/1", flines3:find("hunk 1/1", 1, true) ~= nil, flines3)
	check("float apply leaves snapshot with 1 hunk", watch.snapshot(tbuf) ~= nil and #watch.hunks(tf) == 1)
	press("q")
	check("q closes review float", not vim.api.nvim_win_is_valid(fwin))
	check("q clears float state (no floats left)", #editor_floats() == 0, #editor_floats())
end

-- revert: refuse modified buffer, then succeed and write through BufWritePost
vim.api.nvim_buf_set_lines(tbuf, 0, -1, false, { "temp unsaved" })
local rmod_ok, rmod_err = watch.revert_hunk(tf, 1)
check(
	"revert refuses modified buffer",
	rmod_ok == false and rmod_err == "buffer has unsaved edits",
	tostring(rmod_err)
)
-- restore buffer content + clear modified WITHOUT writing
vim.api.nvim_buf_set_lines(tbuf, 0, -1, false, agent_lines)
vim.bo[tbuf].modified = false
check(
	"buffer restored unmodified for revert",
	vim.deep_equal(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), agent_lines) and not vim.bo[tbuf].modified
)

local changes_before_revert = #watch.changes()
local rev_ok, rev_err = watch.revert_hunk(tf, 1)
check("revert_hunk succeeds", rev_ok == true, tostring(rev_err))
local expected_after_revert = watch.snapshot(tbuf)
check(
	"revert writes buffer + disk to baseline",
	vim.deep_equal(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), expected_after_revert)
		and vim.deep_equal(vim.fn.readfile(tf), expected_after_revert),
	vim.inspect(vim.fn.readfile(tf))
)
check("revert leaves no hunks", #watch.hunks(tf) == 0)
check("buffer unmodified after revert write", not vim.bo[tbuf].modified)
vim.wait(500, function()
	return false
end)
check(
	"revert write not recorded as external change",
	#watch.changes() == changes_before_revert,
	tostring(#watch.changes()) .. " vs " .. tostring(changes_before_revert)
)

-- applying the last hunk clears the snapshot (round complete)
local after_revert = vim.api.nvim_buf_get_lines(tbuf, 0, -1, false)
local plus_nine = vim.deepcopy(after_revert)
plus_nine[#plus_nine + 1] = "alpha nine"
vim.fn.writefile(plus_nine, tf)
local ok_nine = vim.wait(5000, function()
	return vim.deep_equal(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), plus_nine)
end, 50)
check("post-revert external write reloaded", ok_nine)
local h_nine = watch.hunks(tf)
check("post-revert round has a hunk", #h_nine >= 1, vim.inspect(h_nine))
for _ = 1, #h_nine do
	watch.apply_hunk(tf, 1)
end
check("applying last hunk clears snapshot", watch.snapshot(tbuf) == nil and #watch.hunks(tf) == 0)

-- C) feed: width 36, icons/counts/hunks, <CR> opens float, ? help
local plus_ten = vim.deepcopy(plus_nine)
plus_ten[#plus_ten + 1] = "alpha ten"
vim.fn.writefile(plus_ten, tf)
local ok_ten = vim.wait(5000, function()
	return vim.deep_equal(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), plus_ten)
end, 50)
check("feed fixture write reloaded", ok_ten)
check("feed fixture snapshot pending", watch.snapshot(tbuf) ~= nil)

watch.toggle_feed()
local feed_win, feed_buf
for _, w in ipairs(vim.api.nvim_list_wins()) do
	local b = vim.api.nvim_win_get_buf(w)
	if vim.bo[b].filetype == "herdrchanges" then
		feed_win, feed_buf = w, b
	end
end
check(
	"feed opens 36-wide window",
	feed_win ~= nil and vim.api.nvim_win_get_width(feed_win) == 36,
	feed_win and tostring(vim.api.nvim_win_get_width(feed_win)) or "no feed"
)
if feed_win and feed_buf then
	local fl = vim.api.nvim_buf_get_lines(feed_buf, 0, -1, false)
	check(
		"feed header lists keys vertically",
		fl[1] == "Herdr changes"
			and fl[2]:find("<CR>/d", 1, true) == 1
			and fl[5]:find("?       toggle help", 1, true) == 1
			and fl[7] == "",
		table.concat(fl, "\n")
	)
	local disp = vim.fn.fnamemodify(tf, ":~:.")
	local entry_row, entry_line
	for i, l in ipairs(fl) do
		if l:find(disp, 1, true) and l:find("hunks", 1, true) then
			entry_row, entry_line = i, l
			break
		end
	end
	check(
		"feed entry has pending icon, counts and hunks",
		entry_line ~= nil
			and entry_line:find("●", 1, true) == 1
			and entry_line:find("+", 1, true) ~= nil
			and entry_line:find("· 1 hunks", 1, true) ~= nil,
		tostring(entry_line)
	)
	check("feed shows checkmark for reviewed entries", table.concat(fl, "\n"):find("✓", 1, true) ~= nil)
	if entry_row then
		vim.api.nvim_set_current_win(feed_win)
		vim.api.nvim_win_set_cursor(feed_win, { entry_row, 0 })
		press("?")
		check("feed ? opens help float before review", find_float(" keys ") ~= nil)
		press("<CR>")
		local f2 = find_float("herdr review")
		check("<CR> in feed opens review float", f2 ~= nil)
		check(
			"opening float closes leftover feed help float (no overlap)",
			find_float(" keys ") == nil and #editor_floats() == 1,
			#editor_floats()
		)
		if f2 then
			local t2 = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(f2), 0, -1, false), "\n")
			check("feed-opened float shows hunk 1/1", t2:find("hunk 1/1", 1, true) ~= nil, t2)
			press("q")
			check("q from float returns focus to feed", not vim.api.nvim_win_is_valid(f2) and vim.api.nvim_get_current_win() == feed_win)
		end
	end
	vim.api.nvim_set_current_win(feed_win)
	press("?")
	check("? in feed opens help float", find_float(" keys ") ~= nil)
	press("?")
	check("? in feed closes help float", find_float(" keys ") == nil)
	press("?")
	check("? in feed reopens help float", find_float(" keys ") ~= nil)
	press("q")
	check("closing feed also closes help float", #editor_floats() == 0 and not vim.api.nvim_win_is_valid(feed_win), #editor_floats())
end

-- D) tab review: Esc closes (restores pre-existing Esc), ? help, a/R at cursor
check("mark_reviewed before tab fixture", watch.mark_reviewed(tf) == true)
local tab_agent = vim.deepcopy(plus_ten)
tab_agent[1] = "ALPHA ONE agent"
tab_agent[#tab_agent + 1] = "alpha eleven"
vim.fn.writefile(tab_agent, tf)
local ok_tabw = vim.wait(5000, function()
	return vim.deep_equal(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), tab_agent)
end, 50)
check("tab fixture multi-hunk write reloaded", ok_tabw)
check("tab fixture has 2 hunks", #watch.hunks(tf) == 2, #watch.hunks(tf))

local before_tab = vim.api.nvim_get_current_tabpage()
vim.api.nvim_set_current_buf(tbuf)
local esc_lhs = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
vim.keymap.set("n", "<Esc>", function() end, { buffer = tbuf, desc = "user-esc" })
watch.review(tbuf)
local rev_tab = vim.api.nvim_get_current_tabpage()
check("tab review opens new tab", rev_tab ~= before_tab)
check("tab review help auto-opened", find_float(" keys ") ~= nil)
press("?")
check("tab ? closes help", find_float(" keys ") == nil)
press("?")
check("tab ? reopens help", find_float(" keys ") ~= nil)
press("<Esc>")
check("Esc closes review tab", vim.api.nvim_get_current_tabpage() == before_tab)
check("Esc close removes help float", #editor_floats() == 0, #editor_floats())
local esc_restored = vim.fn.maparg(esc_lhs, "n", false, true)
check("pre-existing buffer Esc restored", esc_restored.desc == "user-esc", vim.inspect(esc_restored))
vim.keymap.del("n", "<Esc>", { buffer = tbuf })

watch.review(tbuf)
local rev_tab2 = vim.api.nvim_get_current_tabpage()
check("tab review reopens for a/R", rev_tab2 ~= before_tab)
local right_win, left_win
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(rev_tab2)) do
	if vim.api.nvim_win_get_config(w).relative == "" then
		local wb = vim.api.nvim_win_get_buf(w)
		if wb == tbuf then
			right_win = w
		elseif vim.api.nvim_buf_get_name(wb):find("(before agent)", 1, true) then
			left_win = w
		end
	end
end
check("tab review diff windows found", right_win ~= nil and left_win ~= nil)
if right_win and left_win then
	local th = watch.hunks(tf)
	-- unchanged line 5: no hunk under cursor notifies
	vim.api.nvim_set_current_win(right_win)
	vim.api.nvim_win_set_cursor(right_win, { 5, 0 })
	local pre_n = #watch.hunks(tf)
	press("R")
	check(
		"tab R with no hunk under cursor notifies",
		watch.snapshot(tbuf) ~= nil
			and #watch.hunks(tf) == pre_n
			and table.concat(notified, "\n"):find("no hunk under cursor", 1, true) ~= nil
	)
	-- R on changed line 1 (hunk 1) reverts + writes disk
	vim.api.nvim_win_set_cursor(right_win, { th[1][3], 0 })
	press("R")
	check("tab R reverts hunk under cursor (writes disk)", vim.fn.readfile(tf)[1] == "alpha one", tostring(vim.fn.readfile(tf)[1]))
	check(
		"tab stays open with 1 hunk remaining",
		vim.api.nvim_get_current_tabpage() == rev_tab2 and #watch.hunks(tf) == 1,
		#watch.hunks(tf)
	)
	-- a on the last hunk applies + closes the review (round complete)
	local rh = watch.hunks(tf)
	vim.api.nvim_win_set_cursor(right_win, { rh[1][3], 0 })
	press("a")
	check("tab a applies last hunk and clears snapshot", watch.snapshot(tbuf) == nil)
	check("tab review closes when round completes", vim.api.nvim_get_current_tabpage() == before_tab)
	check("no floats left after tab review", #editor_floats() == 0, #editor_floats())
end

-- E) stop tears down open float review + help
vim.api.nvim_set_current_buf(tbuf)
local stop_lines = vim.api.nvim_buf_get_lines(tbuf, 0, -1, false)
local stop_plus = vim.deepcopy(stop_lines)
stop_plus[#stop_plus + 1] = "alpha twelve"
vim.fn.writefile(stop_plus, tf)
local ok_stopw = vim.wait(5000, function()
	return vim.deep_equal(vim.api.nvim_buf_get_lines(tbuf, 0, -1, false), stop_plus)
end, 50)
check("stop fixture write reloaded", ok_stopw)
watch.review_float(tbuf)
local sf = find_float("herdr review")
check(
	"float open before stop (no help float)",
	sf ~= nil and find_float(" keys ") == nil and #editor_floats() == 1,
	#editor_floats()
)
watch.stop()
check(
	"stop closes float review and help",
	(sf == nil or not vim.api.nvim_win_is_valid(sf)) and #editor_floats() == 0,
	#editor_floats()
)
os.remove(tf)

-- =====================================================================
-- 3-way auto-merge on modified buffers (git merge-file)
-- =====================================================================
local function fresh_watch(extra)
	watch.setup(vim.tbl_deep_extend("force", {
		debounce_ms = 60,
		interval = 120,
		highlight_ms = 5000,
		notify = true,
	}, extra or {}))
end

local function new_tmp(prefix, lines)
	local p = vim.fn.tempname() .. ".lua"
	vim.fn.writefile(lines, p)
	return p
end

local function new_notify_has(from, needle)
	for i = from + 1, #notified do
		if notified[i]:find(needle, 1, true) then
			return i
		end
	end
	return nil
end

local function new_warn_has(from, needle)
	for i = from + 1, #notified do
		if notified[i]:find(needle, 1, true) and notify_levels[i] == vim.log.levels.WARN then
			return i
		end
	end
	return nil
end

-- M1) saved_content captured on attach; CLEAN merge keeps user + agent edits
watch.stop()
fresh_watch()
local mf1 = new_tmp("m1", {})
local mbase1 = { "one", "two", "three", "four" }
vim.fn.writefile(mbase1, mf1)
vim.cmd("edit! " .. vim.fn.fnameescape(mf1))
local mb1 = vim.api.nvim_get_current_buf()
check(
	"merge: saved_content captured on attach",
	vim.deep_equal(watch.saved_content(mb1), mbase1),
	vim.inspect(watch.saved_content(mb1))
)
-- user edits line 1 unsaved (OURS)
vim.api.nvim_buf_set_lines(mb1, 0, 1, false, { "USER one" })
-- agent edits line 4 on disk (THEIRS)
vim.fn.writefile({ "one", "two", "three", "AGENT four" }, mf1)
local n_m1 = #notified
local ch_m1 = #watch.changes()
local ok_m1 = vim.wait(5000, function()
	local l = vim.api.nvim_buf_get_lines(mb1, 0, -1, false)
	return l[1] == "USER one" and l[4] == "AGENT four"
end, 50)
check(
	"merge: clean merge combines user + agent edits",
	ok_m1,
	vim.inspect(vim.api.nvim_buf_get_lines(mb1, 0, -1, false))
)
local ml1 = vim.api.nvim_buf_get_lines(mb1, 0, -1, false)
check(
	"merge: clean merge result exact",
	vim.deep_equal(ml1, { "USER one", "two", "three", "AGENT four" }),
	vim.inspect(ml1)
)
check("merge: clean merge keeps buffer modified", vim.bo[mb1].modified == true)
check("merge: clean merge has no conflict markers", table.concat(ml1, "\n"):find("<<<<<<<", 1, true) == nil)
check("merge: clean merge notify fired", new_notify_has(n_m1, "merged agent changes") ~= nil)
check(
	"merge: clean merge does not change saved_content",
	vim.deep_equal(watch.saved_content(mb1), mbase1),
	vim.inspect(watch.saved_content(mb1))
)
vim.wait(300, function()
	return false
end)
check(
	"merge: no extra external-change record beyond the merge",
	#watch.changes() == ch_m1 + 1,
	tostring(#watch.changes() - ch_m1)
)
check("merge: clean merge entry flagged merged", watch.changes()[1].merged == true, vim.inspect(watch.changes()[1]))
check(
	"merge: clean merge does not write disk",
	vim.deep_equal(vim.fn.readfile(mf1), { "one", "two", "three", "AGENT four" }),
	vim.inspect(vim.fn.readfile(mf1))
)
-- save: saved_content advances to the just-saved merged lines (force: the
-- agent changed the file on disk since this buffer was read)
vim.cmd("write!")
local ml1_saved = vim.api.nvim_buf_get_lines(mb1, 0, -1, false)
check(
	"merge: saved_content captured on save",
	vim.deep_equal(watch.saved_content(mb1), ml1_saved),
	vim.inspect(watch.saved_content(mb1))
)
check("merge: disk matches after user save", vim.deep_equal(vim.fn.readfile(mf1), ml1_saved))
watch.stop()
os.remove(mf1)

-- M2) CONFLICT merge: markers labeled, buffer stays modified, WARN notify
fresh_watch()
local mf2 = new_tmp("m2", {})
local mbase2 = { "one", "two", "three" }
vim.fn.writefile(mbase2, mf2)
vim.cmd("edit! " .. vim.fn.fnameescape(mf2))
local mb2 = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(mb2, 1, 2, false, { "USER two" })
local m_theirs2 = { "one", "AGENT two", "three" }
vim.fn.writefile(m_theirs2, mf2)
local n_m2 = #notified
local ch_m2 = #watch.changes()
local ok_m2 = vim.wait(5000, function()
	return table.concat(vim.api.nvim_buf_get_lines(mb2, 0, -1, false), "\n"):find("<<<<<<< your edits", 1, true) ~= nil
end, 50)
check("merge: conflict merge writes markers", ok_m2, vim.inspect(vim.api.nvim_buf_get_lines(mb2, 0, -1, false)))
local ml2 = table.concat(vim.api.nvim_buf_get_lines(mb2, 0, -1, false), "\n")
check(
	"merge: conflict markers labeled both sides",
	ml2:find("<<<<<<< your edits", 1, true) ~= nil
		and ml2:find(">>>>>>> agent changes", 1, true) ~= nil
		and ml2:find("USER two", 1, true) ~= nil
		and ml2:find("AGENT two", 1, true) ~= nil,
	ml2
)
check("merge: conflict merge keeps buffer modified", vim.bo[mb2].modified == true)
check(
	"merge: conflict merge does not write disk",
	vim.deep_equal(vim.fn.readfile(mf2), m_theirs2),
	vim.inspect(vim.fn.readfile(mf2))
)
check("merge: conflict merge notify mentions conflict count", new_warn_has(n_m2, "1 conflict(s)") ~= nil, vim.inspect(notified[#notified]))
check(
	"merge: conflict merge entry records count",
	#watch.changes() == ch_m2 + 1
		and watch.changes()[1].conflict == true
		and watch.changes()[1].merge_conflicts == 1,
	vim.inspect(watch.changes()[1])
)
check(
	"merge: conflict snapshot captured pre-overwrite OURS",
	vim.deep_equal(watch.snapshot(mb2), { "one", "USER two", "three" }),
	vim.inspect(watch.snapshot(mb2))
)
vim.wait(300, function()
	return false
end)
check("merge: conflict merge no extra external-change record", #watch.changes() == ch_m2 + 1, tostring(#watch.changes() - ch_m2))
vim.bo[mb2].modified = false
watch.stop()
os.remove(mf2)

-- M3) FALLBACK no BASE (buffer already modified at setup -> base unknown)
fresh_watch()
local mf3 = new_tmp("m3", {})
local mbase3 = { "one", "two", "three" }
vim.fn.writefile(mbase3, mf3)
vim.cmd("edit! " .. vim.fn.fnameescape(mf3))
local mb3 = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(mb3, 0, 1, false, { "OURS three" })
fresh_watch() -- re-setup while modified: saved_content must stay nil
check("merge: setup leaves saved_content nil for modified buffer", watch.saved_content(mb3) == nil)
vim.wait(100, function()
	return false
end)
local n_m3 = #notified
local ch_m3 = #watch.changes()
vim.fn.writefile({ "AGENT three", "two", "three" }, mf3)
local ok_m3 = vim.wait(5000, function()
	return #watch.changes() > ch_m3
end, 50)
check("merge: no base falls back to conflict entry", ok_m3 and watch.changes()[1].conflict == true, vim.inspect(watch.changes()[1]))
check("merge: no base keeps buffer OURS untouched", vim.deep_equal(vim.api.nvim_buf_get_lines(mb3, 0, -1, false), { "OURS three", "two", "three" }))
check("merge: no base fires ⚠ conflict warning", new_warn_has(n_m3, "buffer has unsaved edits") ~= nil)
vim.bo[mb3].modified = false
watch.stop()
os.remove(mf3)

-- M4) merge=false keeps the old conflict-warning behaviour exactly
fresh_watch({ merge = false })
local mf4 = new_tmp("m4", {})
local mbase4 = { "one", "two", "three" }
vim.fn.writefile(mbase4, mf4)
vim.cmd("edit! " .. vim.fn.fnameescape(mf4))
local mb4 = vim.api.nvim_get_current_buf()
check("merge: saved_content still captured when merge=false", vim.deep_equal(watch.saved_content(mb4), mbase4))
vim.api.nvim_buf_set_lines(mb4, 0, 1, false, { "OURS four" })
local n_m4 = #notified
local ch_m4 = #watch.changes()
vim.fn.writefile({ "AGENT four", "two", "three" }, mf4)
local ok_m4 = vim.wait(5000, function()
	return #watch.changes() > ch_m4
end, 50)
check("merge: merge=false records conflict", ok_m4 and watch.changes()[1].conflict == true, vim.inspect(watch.changes()[1]))
check("merge: merge=false keeps buffer unchanged", vim.deep_equal(vim.api.nvim_buf_get_lines(mb4, 0, -1, false), { "OURS four", "two", "three" }))
check("merge: merge=false warns, never merges", new_warn_has(n_m4, "buffer has unsaved edits") ~= nil and new_notify_has(n_m4, "merged agent changes") == nil)
vim.bo[mb4].modified = false
watch.stop()
os.remove(mf4)

-- M5) deleted file + modified buffer: no crash, falls back to conflict warning
fresh_watch()
local mf5 = new_tmp("m5", {})
local mbase5 = { "one", "two", "three" }
vim.fn.writefile(mbase5, mf5)
vim.cmd("edit! " .. vim.fn.fnameescape(mf5))
local mb5 = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(mb5, 0, 1, false, { "OURS five" })
local n_m5 = #notified
local ch_m5 = #watch.changes()
os.remove(mf5)
local ok_m5 = vim.wait(5000, function()
	return #watch.changes() > ch_m5
end, 50)
check("merge: deleted+modified records conflict", ok_m5 and watch.changes()[1].conflict == true, vim.inspect(watch.changes()[1]))
check("merge: deleted+modified keeps buffer untouched", vim.deep_equal(vim.api.nvim_buf_get_lines(mb5, 0, -1, false), { "OURS five", "two", "three" }))
check("merge: deleted+modified fires warning", new_warn_has(n_m5, "buffer has unsaved edits") ~= nil)
vim.bo[mb5].modified = false
watch.stop()

-- M6/M7) git merge-file error paths must never wipe the user's buffer:
-- git reports errors as exit 255 + empty stdout (and an empty stdout for a
-- non-empty buffer is never a legitimate merge result either).
local function with_fake_merge(result, body)
	local saved_system = vim.system
	vim.system = function(cmd, opts)
		if cmd[1] == "git" and cmd[2] == "merge-file" then
			return {
				wait = function()
					return result
				end,
			}
		end
		return saved_system(cmd, opts)
	end
	local ok, err = pcall(body)
	-- Always restore, even when the body threw.
	vim.system = saved_system
	if not ok then
		error(err)
	end
end

local function run_merge_error_case(tag, fake_result, expect_conflicts_msg, expect_code_msg)
	fresh_watch()
	local mf = new_tmp(tag, {})
	local base = { "one", "two", "three" }
	vim.fn.writefile(base, mf)
	vim.cmd("edit! " .. vim.fn.fnameescape(mf))
	local mb = vim.api.nvim_get_current_buf()
	vim.api.nvim_buf_set_lines(mb, 1, 2, false, { "OURS " .. tag })
	local ours = vim.api.nvim_buf_get_lines(mb, 0, -1, false)
	local n0 = #notified
	local ch0 = #watch.changes()
	with_fake_merge(fake_result, function()
		vim.fn.writefile({ "one", "AGENT " .. tag, "three" }, mf)
		local okw = vim.wait(5000, function()
			return #watch.changes() > ch0
		end, 50)
		check("merge: " .. tag .. " records conflict", okw and watch.changes()[1].conflict == true, vim.inspect(watch.changes()[1]))
		check(
			"merge: " .. tag .. " does not wipe buffer",
			vim.deep_equal(vim.api.nvim_buf_get_lines(mb, 0, -1, false), ours),
			vim.inspect(vim.api.nvim_buf_get_lines(mb, 0, -1, false))
		)
		check("merge: " .. tag .. " keeps buffer modified", vim.bo[mb].modified == true)
		check("merge: " .. tag .. " fires warning", new_warn_has(n0, expect_conflicts_msg) ~= nil, vim.inspect(notified[#notified]))
		check(
			"merge: " .. tag .. " never falls into merge-success path",
			watch.changes()[1].merged == nil
				and watch.changes()[1].merge_conflicts == nil
				and new_notify_has(n0, expect_code_msg) == nil
		)
	end)
	vim.bo[mb].modified = false
	watch.stop()
	os.remove(mf)
end

run_merge_error_case(
	"git-error-255",
	{ code = 255, stdout = "", stderr = "error: Cannot merge binary files" },
	"buffer has unsaved edits",
	"merged agent changes"
)
run_merge_error_case(
	"empty-stdout",
	{ code = 1, stdout = "", stderr = "" },
	"buffer has unsaved edits",
	"merged with"
)

-- E444: a sidebar must never close the tabpage's last window, and opening a
-- file from the feed must not hijack the feed window when it is the only one.
local function nonfloat_in_tab(tp)
	local n = 0
	for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tp)) do
		if vim.api.nvim_win_get_config(w).relative == "" then
			n = n + 1
		end
	end
	return n
end

local function find_feed_in_tab(tp)
	for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tp)) do
		local b = vim.api.nvim_win_get_buf(w)
		if vim.bo[b].filetype == "herdrchanges" then
			return w, b
		end
	end
	return nil, nil
end

-- E1) toggle_feed close with the feed as the only non-float window
fresh_watch()
vim.cmd("tabnew")
local e1_tab = vim.api.nvim_get_current_tabpage()
watch.toggle_feed()
local e1_feed_win, e1_feed_buf = find_feed_in_tab(e1_tab)
vim.cmd("only") -- feed has focus after toggle_feed; leave it as the sole window
check("e444: feed is the only non-float window", e1_feed_win ~= nil and nonfloat_in_tab(e1_tab) == 1, tostring(nonfloat_in_tab(e1_tab)))
local st_e1 = watch._state()
local ok_e1, err_e1 = pcall(watch.toggle_feed)
check("e444: closing feed as last window does not error", ok_e1, err_e1)
check("e444: last window stays valid", e1_feed_win ~= nil and vim.api.nvim_win_is_valid(e1_feed_win))
local e1_after = e1_feed_win and vim.api.nvim_win_is_valid(e1_feed_win) and vim.api.nvim_win_get_buf(e1_feed_win)
check(
	"e444: last window left on an empty usable buffer",
	e1_after ~= nil
		and vim.api.nvim_buf_get_name(e1_after) == ""
		and vim.bo[e1_after].buftype == ""
		and vim.bo[e1_after].filetype ~= "herdrchanges",
	e1_after and (vim.bo[e1_after].buftype .. "/" .. vim.bo[e1_after].filetype) or "no buf"
)
check("e444: feed state cleared after last-window close", st_e1.feed.win == nil and st_e1.feed.buf == nil)
check("e444: old feed buffer wiped", e1_feed_buf ~= nil and not vim.api.nvim_buf_is_valid(e1_feed_buf))
vim.cmd("tabclose")
watch.stop()

-- E2) open_entry from the feed as the only window (e and <CR> fallback)
fresh_watch()
local e2_main_tab = vim.api.nvim_get_current_tabpage()
local e2_tmp = new_tmp("e444e", {})
vim.fn.writefile({ "alpha", "beta", "gamma" }, e2_tmp)
vim.cmd("edit! " .. vim.fn.fnameescape(e2_tmp))
vim.wait(200, function()
	return false
end)
local ch_e2 = #watch.changes()
vim.fn.writefile({ "alpha", "BETA agent", "gamma" }, e2_tmp)
local ok_e2 = vim.wait(5000, function()
	return #watch.changes() > ch_e2
end, 50)
local e2_entry = watch.changes()[1]
check(
	"e444: fixture change recorded with first_line",
	ok_e2 and e2_entry.path == e2_tmp and e2_entry.first_line ~= nil,
	vim.inspect(e2_entry)
)
local e2_first = e2_entry.first_line or 2

vim.cmd("tabnew")
local e2_tab = vim.api.nvim_get_current_tabpage()
watch.toggle_feed()
local e2_feed_win, e2_feed_buf = find_feed_in_tab(e2_tab)
vim.cmd("only")
check("e444: e2 feed is the only non-float window", e2_feed_win ~= nil and nonfloat_in_tab(e2_tab) == 1)

local function e2_entry_row()
	local disp = vim.fn.fnamemodify(e2_tmp, ":~:.")
	for i, l in ipairs(vim.api.nvim_buf_get_lines(e2_feed_buf, 0, -1, false)) do
		if l:find(disp, 1, true) then
			return i
		end
	end
	return nil
end

local e2_row = e2_entry_row()
check("e444: e2 feed lists the file entry", e2_row ~= nil)
vim.api.nvim_set_current_win(e2_feed_win)
vim.api.nvim_win_set_cursor(e2_feed_win, { e2_row or 1, 0 })
press("e")
local e2_win1 = vim.api.nvim_get_current_win()
local e2_buf1 = vim.api.nvim_get_current_buf()
check(
	"e444: e from sole feed opens file in a new window",
	e2_win1 ~= e2_feed_win
		and nonfloat_in_tab(e2_tab) == 2
		and vim.api.nvim_buf_get_name(e2_buf1) == e2_tmp,
	tostring(nonfloat_in_tab(e2_tab)) .. " " .. vim.api.nvim_buf_get_name(e2_buf1)
)
check(
	"e444: e keeps feed window on the feed buffer",
	vim.api.nvim_win_is_valid(e2_feed_win) and vim.api.nvim_win_get_buf(e2_feed_win) == e2_feed_buf
)
check(
	"e444: e jump lands on first changed line",
	vim.api.nvim_win_get_cursor(e2_win1)[1] == e2_first,
	tostring(vim.api.nvim_win_get_cursor(e2_win1)[1]) .. " vs " .. tostring(e2_first)
)

-- now test the <CR> no-snapshot fallback in the same sole-feed situation
vim.api.nvim_win_close(e2_win1, true)
check("e444: closing file window leaves feed only", nonfloat_in_tab(e2_tab) == 1 and vim.api.nvim_win_is_valid(e2_feed_win))
check("e444: mark_reviewed clears snapshot for <CR> fallback", watch.mark_reviewed(e2_tmp) == true)
e2_row = e2_entry_row()
vim.api.nvim_set_current_win(e2_feed_win)
vim.api.nvim_win_set_cursor(e2_feed_win, { e2_row or 1, 0 })
press("<CR>")
local e2_win2 = vim.api.nvim_get_current_win()
local e2_buf2 = vim.api.nvim_get_current_buf()
check(
	"e444: <CR> fallback from sole feed opens file in a new window",
	e2_win2 ~= e2_feed_win
		and nonfloat_in_tab(e2_tab) == 2
		and vim.api.nvim_buf_get_name(e2_buf2) == e2_tmp,
	tostring(nonfloat_in_tab(e2_tab)) .. " " .. vim.api.nvim_buf_get_name(e2_buf2)
)
check(
	"e444: <CR> fallback keeps feed window on the feed buffer",
	vim.api.nvim_win_is_valid(e2_feed_win) and vim.api.nvim_win_get_buf(e2_feed_win) == e2_feed_buf
)
check(
	"e444: <CR> fallback lands on first changed line",
	vim.api.nvim_win_get_cursor(e2_win2)[1] == e2_first,
	tostring(vim.api.nvim_win_get_cursor(e2_win2)[1]) .. " vs " .. tostring(e2_first)
)

-- cleanup: close feed normally (2 non-float windows), close the temp tab
vim.api.nvim_set_current_win(e2_feed_win)
watch.toggle_feed()
vim.api.nvim_set_current_tabpage(e2_main_tab)
for i, tp in ipairs(vim.api.nvim_list_tabpages()) do
	if tp == e2_tab then
		pcall(vim.cmd, i .. "tabclose")
	end
end
watch.stop()
os.remove(e2_tmp)

print(failures == 0 and "WATCH ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end