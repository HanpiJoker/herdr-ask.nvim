-- Live file watch: while herdr agents edit files on disk, keep nvim buffers in
-- sync and make the changes visible.
--
-- Detection (patterns from gitsigns.nvim's repo watcher and live-autoread.nvim):
-- one libuv fs_event per *directory* of loaded file buffers — the directory
-- inode is stable across atomic writes (write-temp + rename), so no watcher
-- restarts are needed. Events are filtered by a stat fingerprint (ino, size,
-- mtime; atime excluded so mere reads never trigger), trailing-debounced, and
-- handled on the main loop via vim.schedule. If fs_event fails (inotify
-- limits, network fs), fall back to mtime polling. Unmodified buffers reload
-- automatically; modified buffers are never clobbered — a conflict entry is
-- recorded instead.
--
-- Visibility: vim.diff between pre/post-reload contents highlights changed
-- lines (add/change/delete), a notification summarizes +a -r, gitsigns is
-- refreshed, and a live feed (:HerdrChanges) streams every external change.
-- Review baseline (CodeCompanion.nvim round semantics, content snapshots):
-- one frozen per-path snapshot is captured at the FIRST external change of a
-- review round — on the normal path it holds the pre-change buffer content, on
-- the conflict path it captures the user's current (possibly unsaved) edits —
-- and survives saves, buffer close and reopen. It advances only when the round
-- is explicitly completed (mark_reviewed, or watch.stop). :HerdrDiff opens a
-- native side-by-side diff review (claudecode.nvim style) against that frozen
-- baseline. Honest scope: the diff shows ALL changes since the baseline, not
-- per-line AI authorship (including any user edits made mid-round).
local M = {}

local ns = vim.api.nvim_create_namespace("herdr-ask-watch")
local unpack = table.unpack or unpack
local uv = vim.uv

local state = {
	backend = nil, -- "fs_event" | "fs_poll"
	handles = {}, -- dir -> fs_event handle
	timer = nil, -- persistent debounce one-shot (fs_event)
	poll = nil, -- repeating poll timer (fs_poll); separate slot so a queued
	-- debounce callback can never close the poll timer
	baseline = {}, -- buf -> fingerprint string | false (false = absent)
	snapshots = {}, -- path -> lines frozen at the first external change of the review round (survives saves and buffer close; advanced only by mark_reviewed)
	changes = {}, -- newest first: { path, buf, time, added, removed, first_line, conflict }
	feed = { buf = nil, win = nil },
	hl_timers = {}, -- buf -> pending highlight-clear timer
	saved_q = {}, -- buf -> pre-review buffer-local q mapping (maparg dict)
	reloading = {}, -- buf -> true while checktime runs (BufReadPost must not
	-- overwrite the baseline mid-reload)
	review_tab = nil,
	prev_autoread = nil,
	opts = nil,
	group = nil,
}

local schedule_check -- forward: on_external_change reschedules unstable reloads

-- gitsigns-style fingerprint: everything but atime, so read-only access does
-- not look like a change. ino catches atomic replacement even when size and
-- mtime happen to match.
local function fingerprint(path)
	local st = uv.fs_stat(path)
	if not st then
		return false
	end
	return table.concat({ st.type, st.ino, st.size, st.mtime.sec, st.mtime.nsec }, ":")
end

local function watched_buffers()
	local out = {}
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buflisted and vim.bo[buf].buftype == "" then
			local path = vim.api.nvim_buf_get_name(buf)
			if path ~= "" and path:sub(1, 1) == "/" then
				out[#out + 1] = { buf = buf, path = path }
			end
		end
	end
	return out
end

-- One histogram diff per change, shared by highlights and counts (two diffs
-- with different algorithms could disagree). Indices: {start_a, count_a,
-- start_b, count_b}.
local function diff_indices(old, new)
	local a = table.concat(old, "\n") .. "\n"
	local b = table.concat(new, "\n") .. "\n"
	local ok, idx = pcall(vim.diff, a, b, { result_type = "indices", algorithm = "histogram" })
	if not ok or type(idx) ~= "table" then
		return {}
	end
	return idx
end

-- Pure: vim.diff indices -> highlight ranges { l1, l2, kind }.
local function hunks_from_indices(idx, new)
	local out = {}
	for _, h in ipairs(idx) do
		local sa, ca, sb, cb = unpack(h)
		if cb > 0 then
			out[#out + 1] = {
				l1 = sb,
				l2 = sb + cb - 1,
				kind = ca == 0 and "add" or "change",
			}
		elseif ca > 0 then
			out[#out + 1] = { l1 = math.min(sb, math.max(#new, 1)), l2 = math.min(sb, math.max(#new, 1)), kind = "delete" }
		end
	end
	return out
end

function M.diff_hunks(old, new)
	return hunks_from_indices(diff_indices(old, new), new)
end

local hl = { add = "DiffAdd", change = "DiffChange", delete = "DiffDelete" }

local function highlight(buf, hunks)
	pcall(vim.api.nvim_buf_clear_namespace, buf, ns, 0, -1)
	for _, h in ipairs(hunks) do
		pcall(vim.api.nvim_buf_set_extmark, buf, ns, h.l1 - 1, 0, {
			end_row = h.l2, -- exclusive: covers l1..l2
			line_hl_group = hl[h.kind],
			hl_eol = true,
		})
	end
	-- One clear-timer per buffer: a new change replaces the old timer instead
	-- of stacking (an old timer would wipe the new highlights early).
	local prev = state.hl_timers[buf]
	if prev then
		pcall(function()
			prev:stop()
			prev:close()
		end)
	end
	state.hl_timers[buf] = vim.defer_fn(function()
		state.hl_timers[buf] = nil
		if vim.api.nvim_buf_is_valid(buf) then
			pcall(vim.api.nvim_buf_clear_namespace, buf, ns, 0, -1)
		end
	end, state.opts.highlight_ms)
end

local function feed_redraw()
	local f = state.feed
	-- Only redraw a visible feed; a hidden buffer is rebuilt on open.
	if not (f.buf and vim.api.nvim_buf_is_valid(f.buf) and f.win and vim.api.nvim_win_is_valid(f.win)) then
		return
	end
	local lines = { "Herdr changes (live) — <CR> review · e file · r reviewed · q close", "" }
	for _, c in ipairs(state.changes) do
		if c.conflict then
			lines[#lines + 1] = string.format("%s  ⚠ conflict  %s", c.time, c.display)
		else
			lines[#lines + 1] = string.format("%s  +%d -%d  %s", c.time, c.added, c.removed, c.display)
		end
	end
	if #state.changes == 0 then
		lines[#lines + 1] = "(no external changes seen yet)"
	end
	vim.bo[f.buf].modifiable = true
	vim.api.nvim_buf_set_lines(f.buf, 0, -1, false, lines)
	vim.bo[f.buf].modifiable = false
end

local function record(entry)
	entry.display = vim.fn.fnamemodify(entry.path, ":~:.")
	table.insert(state.changes, 1, entry)
	if #state.changes > 100 then
		table.remove(state.changes)
	end
	feed_redraw()
	if state.opts.notify then
		if entry.conflict then
			vim.notify(
				("herdr-ask: ⚠ %s changed on disk; buffer has unsaved edits (not reloaded)"):format(entry.display),
				vim.log.levels.WARN
			)
		else
			vim.notify(("herdr-ask: +%d -%d %s (reloaded)"):format(entry.added, entry.removed, entry.display))
		end
	end
end

local function on_external_change(buf, path, deleted)
	if vim.bo[buf].modified then
		-- Conflict: keep the user's edits and do not reload. Their current
		-- (possibly unsaved) content is the review baseline so subsequent
		-- agent writes diff against what the user actually had.
		if state.snapshots[path] == nil then
			state.snapshots[path] = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		end
		state.baseline[buf] = fingerprint(path)
		record({
			path = path,
			buf = buf,
			time = os.date("%H:%M:%S"),
			conflict = true,
		})
		return
	end
	local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	-- Frozen per-path round baseline for :HerdrDiff review: captured on the
	-- first external change and NOT reset by saves (the agent delta accumulates
	-- until the round is explicitly marked reviewed).
	if state.snapshots[path] == nil then
		state.snapshots[path] = old
	end
	if deleted then
		state.baseline[buf] = false
		record({ path = path, buf = buf, time = os.date("%H:%M:%S"), added = 0, removed = #old, first_line = 1 })
		return
	end
	-- Reload, then diff pre/post contents. Stat before AND after the reload:
	-- if the agent writes again mid-reload, the buffer may hold an intermediate
	-- version — adopting the new fingerprint would make it permanently stale.
	-- Keep the old baseline and recheck instead.
	local fp_before = fingerprint(path)
	state.reloading[buf] = true
	vim.cmd("checktime " .. buf)
	state.reloading[buf] = nil
	local fp_after = fingerprint(path)
	if fp_before ~= fp_after then
		if state.backend == "fs_event" then
			schedule_check()
		end
		return
	end
	state.baseline[buf] = fp_after
	local new = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local idx = diff_indices(old, new)
	local hunks = hunks_from_indices(idx, new)
	local added, removed, first = 0, 0, nil
	for _, h in ipairs(idx) do
		added = added + h[4]
		removed = removed + h[2]
		first = first or h[3]
	end
	if #hunks > 0 then
		highlight(buf, hunks)
	end
	pcall(function()
		require("gitsigns").refresh(buf)
	end)
	record({
		path = path,
		buf = buf,
		time = os.date("%H:%M:%S"),
		added = added,
		removed = removed,
		first_line = first or 1,
	})
end

-- Compare fingerprints of all watched buffers; first sight only baselines.
local function check_all()
	for _, b in ipairs(watched_buffers()) do
		local fp = fingerprint(b.path)
		local base = state.baseline[b.buf]
		if base == nil then
			state.baseline[b.buf] = fp
		elseif base ~= fp then
			on_external_change(b.buf, b.path, fp == false)
		end
	end
end

local function close_timer()
	for _, t in ipairs({ state.timer, state.poll }) do
		if t then
			pcall(function()
				t:stop()
				t:close()
			end)
		end
	end
	state.timer, state.poll = nil, nil
end

local function close_handles()
	for dir, h in pairs(state.handles) do
		pcall(function()
			h:stop()
			h:close()
		end)
		state.handles[dir] = nil
	end
end

-- fs_poll fallback (gitsigns does the same when fs_event is unavailable).
-- The poll timer lives in its own slot: a queued debounce callback must not
-- be able to close it.
local function fallback_to_poll(err)
	if state.backend == "fs_poll" then
		return
	end
	state.backend = "fs_poll"
	close_handles()
	if state.timer then
		state.timer:stop()
	end
	state.poll = uv.new_timer()
	state.poll:start(state.opts.interval, state.opts.interval, vim.schedule_wrap(check_all))
	vim.schedule(function()
		vim.notify("herdr-ask: fs_event unavailable (" .. tostring(err) .. "); watching via poll", vim.log.levels.WARN)
	end)
end

-- Trailing debounce: bursts of events (agent writing many files) collapse
-- into one check shortly after the burst settles. One persistent timer is
-- restarted per burst instead of allocating a handle per event.
schedule_check = function()
	if state.backend ~= "fs_event" or not state.timer then
		return
	end
	state.timer:stop()
	state.timer:start(state.opts.debounce_ms, 0, vim.schedule_wrap(function()
		if state.backend == "fs_event" then
			check_all()
		end
	end))
end

local function start_dir(dir)
	local h = uv.new_fs_event()
	if not h then
		fallback_to_poll("new_fs_event failed")
		return
	end
	state.handles[dir] = h
	local ok, err = pcall(function()
		h:start(dir, {}, function(werr)
			if werr then
				vim.schedule(function()
					if state.handles[dir] == h then
						fallback_to_poll(werr)
					end
				end)
				return
			end
			vim.schedule(schedule_check)
		end)
	end)
	if not ok then
		state.handles[dir] = nil
		pcall(function()
			h:close()
		end)
		fallback_to_poll(err)
	end
end

-- Reconcile directory watchers with the current set of loaded file buffers.
local function sync_watches()
	if state.backend ~= "fs_event" then
		return
	end
	local want = {}
	for _, b in ipairs(watched_buffers()) do
		want[vim.fs.dirname(b.path)] = true
	end
	for dir in pairs(state.handles) do
		if not want[dir] then
			local h = state.handles[dir]
			pcall(function()
				h:stop()
				h:close()
			end)
			state.handles[dir] = nil
		end
	end
	for dir in pairs(want) do
		if not state.handles[dir] then
			start_dir(dir)
			if state.backend ~= "fs_event" then
				return
			end
		end
	end
end

function M.toggle_feed()
	if not state.opts then
		vim.notify("herdr-ask: watch is disabled (opts.watch.enabled = false)", vim.log.levels.WARN)
		return
	end
	local f = state.feed
	if f.win and vim.api.nvim_win_is_valid(f.win) then
		vim.api.nvim_win_close(f.win, true)
		f.win = nil
		return
	end
	if not (f.buf and vim.api.nvim_buf_is_valid(f.buf)) then
		f.buf = vim.api.nvim_create_buf(false, true)
		vim.bo[f.buf].buftype = "nofile"
		vim.bo[f.buf].bufhidden = "hide"
		vim.bo[f.buf].swapfile = false
		vim.bo[f.buf].filetype = "herdrchanges"
		vim.keymap.set("n", "q", function()
			M.toggle_feed()
		end, { buffer = f.buf })
		local function entry_under_cursor()
			local row = vim.api.nvim_win_get_cursor(0)[1]
			return state.changes[row - 2] -- header + blank line
		end
		-- gitsigns' vs-git signs mix user+agent edits; the feed review uses
		-- the frozen pre-agent baseline instead. With no baseline yet, both
		-- review and open fall back to jumping to the file.
		local function open_entry(c, want_review)
			local b = vim.fn.bufnr(c.path)
			if b == -1 then
				b = c.buf
			end
			if want_review and state.snapshots[c.path] and vim.api.nvim_buf_is_valid(b) then
				M.review(b)
				return
			end
			-- jump to the file in the previous window
			vim.cmd("wincmd p")
			vim.cmd.edit(vim.fn.fnameescape(c.path))
			if not c.conflict and c.first_line then
				pcall(vim.api.nvim_win_set_cursor, 0, { c.first_line, 0 })
			end
		end
		vim.keymap.set("n", "<CR>", function()
			local c = entry_under_cursor()
			if c then
				open_entry(c, true)
			end
		end, { buffer = f.buf })
		vim.keymap.set("n", "e", function()
			local c = entry_under_cursor()
			if c then
				open_entry(c, false)
			end
		end, { buffer = f.buf })
		vim.keymap.set("n", "d", function()
			local c = entry_under_cursor()
			if c then
				open_entry(c, true)
			end
		end, { buffer = f.buf })
		vim.keymap.set("n", "r", function()
			local c = entry_under_cursor()
			if c then
				M.mark_reviewed(c.path)
			end
		end, { buffer = f.buf })
	end
	f.win = vim.api.nvim_open_win(f.buf, true, { split = "left", width = state.opts.feed_width })
	vim.wo[f.win].number = false
	vim.wo[f.win].relativenumber = false
	vim.wo[f.win].signcolumn = "no"
	feed_redraw()
end

-- The review maps q in both diff windows, including the user's real file
-- buffer. Those mappings are temporary: save any pre-existing buffer-local q
-- and restore it on every close route (q handler or external :tabclose), so
-- macro recording and the user's own mappings keep working afterwards.
local function restore_review_maps()
	for b, prev in pairs(state.saved_q) do
		if vim.api.nvim_buf_is_valid(b) then
			pcall(vim.keymap.del, "n", "q", { buffer = b })
			if prev and prev.buffer == 1 and not vim.tbl_isempty(prev) then
				pcall(vim.api.nvim_buf_call, b, function()
					vim.fn.mapset("n", false, prev)
				end)
			end
		end
	end
	state.saved_q = {}
end

-- Native diff review (claudecode.nvim style): pre-agent snapshot vs the live
-- file, side by side in a new tab. q closes the review tab.
function M.review(buf)
	if not state.opts then
		vim.notify("herdr-ask: watch is disabled (opts.watch.enabled = false)", vim.log.levels.WARN)
		return
	end
	buf = buf or vim.api.nvim_get_current_buf()
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	local path = vim.api.nvim_buf_get_name(buf)
	local snap = state.snapshots[path]
	if not snap then
		vim.notify("herdr-ask: no agent changes recorded for " .. vim.fn.fnamemodify(path, ":~:."))
		return
	end
	restore_review_maps() -- a previous review's mappings, if still installed
	local origin_tab = vim.api.nvim_get_current_tabpage()
	local old = vim.api.nvim_create_buf(false, true)
	vim.bo[old].buftype = "nofile"
	vim.bo[old].bufhidden = "wipe"
	vim.bo[old].swapfile = false
	vim.api.nvim_buf_set_name(old, path .. " (before agent)")
	vim.api.nvim_buf_set_lines(old, 0, -1, false, snap)
	vim.bo[old].modifiable = false
	vim.bo[old].filetype = vim.bo[buf].filetype
	vim.cmd("tabnew")
	local scratch = vim.api.nvim_get_current_buf() -- tabnew's empty buffer
	local review_tab = vim.api.nvim_get_current_tabpage()
	state.review_tab = review_tab
	vim.api.nvim_win_set_buf(0, old)
	vim.api.nvim_buf_delete(scratch, { force = true })
	vim.cmd("diffthis")
	vim.cmd("rightbelow vsplit")
	vim.api.nvim_win_set_buf(0, buf)
	vim.cmd("diffthis")
	local function close_review()
		if vim.api.nvim_tabpage_is_valid(review_tab) then
			vim.api.nvim_set_current_tabpage(review_tab)
			vim.cmd("tabclose")
		end
		restore_review_maps()
		if vim.api.nvim_tabpage_is_valid(origin_tab) then
			vim.api.nvim_set_current_tabpage(origin_tab)
		end
	end
	for _, b in ipairs({ old, buf }) do
		state.saved_q[b] = vim.fn.maparg("q", "n", false, true)
		vim.keymap.set("n", "q", close_review, { buffer = b })
	end
	vim.notify("herdr-ask: reviewing agent changes — ]c/[c hunks · q close")
end

-- The ONLY way the frozen baseline advances during a round (besides
-- watch.stop): mark the current content as reviewed, so the next external
-- change starts a fresh round.
function M.mark_reviewed(path)
	if not state.opts then
		return false
	end
	if state.snapshots[path] == nil then
		return false
	end
	state.snapshots[path] = nil
	feed_redraw()
	vim.notify("herdr-ask: marked reviewed — baseline advanced to current content for " .. vim.fn.fnamemodify(path, ":~:."))
	return true
end

function M.setup(opts)
	M.stop()
	state.opts = vim.tbl_deep_extend("force", {
		debounce_ms = 150, -- trailing debounce for fs_event bursts
		interval = 500, -- fs_poll fallback interval (ms)
		highlight_ms = 10000,
		notify = true,
		feed_width = 48,
		autoread = true, -- set 'autoread' (restored on stop)
	}, opts or {})
	state.backend = "fs_event"
	state.timer = uv.new_timer() -- persistent debounce timer
	state.prev_autoread = vim.o.autoread
	if state.opts.autoread then
		vim.o.autoread = true
	end
	state.group = vim.api.nvim_create_augroup("HerdrAskWatch", { clear = true })
	-- Watch commands exist only while the watch is set up: with
	-- watch.enabled=false they would index nil options.
	vim.api.nvim_create_user_command("HerdrChanges", function()
		M.toggle_feed()
	end, { desc = "Toggle the live feed of external (agent) file changes" })
	vim.api.nvim_create_user_command("HerdrDiff", function(o)
		local b = o.args ~= "" and vim.fn.bufnr(o.args) or nil
		M.review(b ~= -1 and b or nil)
	end, { nargs = "?", complete = "file", desc = "Review agent changes to a file as a native diff" })
	-- Seed the baseline when a buffer attaches: without it, the first fs event
	-- only baselines and the first external edit is silently missed.
	local function attach(ev)
		if not state.reloading[ev.buf] then
			local path = vim.api.nvim_buf_get_name(ev.buf)
			if path ~= "" and path:sub(1, 1) == "/" and vim.bo[ev.buf].buftype == "" then
				state.baseline[ev.buf] = fingerprint(path)
			end
		end
		sync_watches()
	end
	vim.api.nvim_create_autocmd("BufWritePost", {
		group = state.group,
		callback = function(ev)
			-- Own writes must not look external. The frozen review baseline
			-- SURVIVES saves (round semantics — the agent delta accumulates
			-- until explicitly marked reviewed).
			state.baseline[ev.buf] = fingerprint(vim.api.nvim_buf_get_name(ev.buf))
			sync_watches() -- :write may target a newly watched directory
		end,
	})
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufFilePost" }, {
		group = state.group,
		callback = attach,
	})
	vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
		group = state.group,
		callback = function(ev)
			state.baseline[ev.buf] = nil
			-- Snapshots are path-keyed and must survive buffer close/reopen.
			local t = state.hl_timers[ev.buf]
			if t then
				pcall(function()
					t:stop()
					t:close()
				end)
				state.hl_timers[ev.buf] = nil
			end
			sync_watches()
		end,
	})
	-- Review tab closed by any route (q, :tabclose): restore the q mappings.
	vim.api.nvim_create_autocmd("TabClosed", {
		group = state.group,
		callback = function()
			if state.review_tab and not vim.api.nvim_tabpage_is_valid(state.review_tab) then
				state.review_tab = nil
				restore_review_maps()
			end
		end,
	})
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = state.group,
		callback = function()
			M.stop()
		end,
	})
	sync_watches()
	check_all() -- baseline buffers already loaded before setup
end

function M.stop()
	close_handles()
	close_timer()
	for _, t in pairs(state.hl_timers) do
		pcall(function()
			t:stop()
			t:close()
		end)
	end
	state.hl_timers = {}
	restore_review_maps()
	state.review_tab = nil
	if state.prev_autoread ~= nil then
		vim.o.autoread = state.prev_autoread
		state.prev_autoread = nil
	end
	if state.group then
		pcall(vim.api.nvim_del_augroup_by_id, state.group)
		state.group = nil
	end
	pcall(vim.api.nvim_del_user_command, "HerdrChanges")
	pcall(vim.api.nvim_del_user_command, "HerdrDiff")
	state.baseline = {}
	state.snapshots = {}
	state.backend = nil
	state.opts = nil
end

-- Introspection for tests/statusline.
function M.changes()
	return state.changes
end

function M.backend()
	return state.backend
end

function M.snapshot(buf)
	local b = buf or vim.api.nvim_get_current_buf()
	if not vim.api.nvim_buf_is_valid(b) then
		return nil
	end
	local path = vim.api.nvim_buf_get_name(b)
	return state.snapshots[path]
end

return M