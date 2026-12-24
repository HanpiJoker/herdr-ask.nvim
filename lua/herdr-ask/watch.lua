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
-- automatically; modified buffers are never clobbered — when a merge base is
-- known and git is available, agent changes are 3-way auto-merged into the
-- buffer (keeping the user's unsaved edits); otherwise a conflict entry is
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
-- per-line AI authorship (including any user edits made mid-round). Hunk-level
-- acceptance advances the frozen baseline; revert restores the live buffer and
-- writes it through BufWritePost so the watcher's own write never looks like
-- an external change. Review surfaces: a focused hunk float (primary), the
-- live feed sidebar and the full side-by-side tab (:HerdrDiff); a corner help
-- float lists the context's keys.
local M = {}

local ns = vim.api.nvim_create_namespace("herdr-ask-watch")
local unpack = table.unpack or unpack
local uv = vim.uv
local ESC = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
local REVIEW_KEYS = { "q", "<Esc>" }

local state = {
	backend = nil, -- "fs_event" | "fs_poll"
	handles = {}, -- dir -> fs_event handle
	timer = nil, -- persistent debounce one-shot (fs_event)
	poll = nil, -- repeating poll timer (fs_poll); separate slot so a queued
	-- debounce callback can never close the poll timer
	baseline = {}, -- buf -> fingerprint string | false (false = absent)
	snapshots = {}, -- path -> lines frozen at the first external change of the review round (survives saves and buffer close; advanced only by mark_reviewed)
	saved_content = {}, -- path -> lines at the last point where buffer == disk (3-way merge base)
	changes = {}, -- newest first: { path, buf, time, added, removed, first_line, conflict }
	feed = { buf = nil, win = nil },
	hl_timers = {}, -- buf -> pending highlight-clear timer
	saved_maps = {}, -- buf -> { q = maparg dict, ["<Esc>"] = maparg dict }
	float_review = nil, -- { buf, win, path, idx, origin, file_buf }
	help = { buf = nil, win = nil, context = nil },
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
	-- Serialize empty lists as "" (not "\n"): an empty buffer is zero lines,
	-- whereas "\n" would look like one blank line and shift every index.
	local a = #old == 0 and "" or table.concat(old, "\n") .. "\n"
	local b = #new == 0 and "" or table.concat(new, "\n") .. "\n"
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

-- Pure splice: replace the 1-based range [start, start+count-1] with
-- `replacement` (list of lines) and return a new table. The empty-range
-- convention matches vim.diff's "indices": when count == 0 this is an
-- insertion AFTER line `start` (start == 0 inserts at the very beginning).
-- Input is never mutated.
function M._replace_range(lines, start, count, replacement)
	start = math.max(0, math.min(start or 0, #lines))
	count = math.max(count or 0, 0)
	local out = {}
	-- count == 0 inserts AFTER line start; otherwise replace [start, start+count-1].
	local prefix_end = count == 0 and start or (start - 1)
	for i = 1, prefix_end do
		out[#out + 1] = lines[i]
	end
	for _, l in ipairs(replacement or {}) do
		out[#out + 1] = l
	end
	local suffix_start = count == 0 and (start + 1) or (start + count)
	for i = suffix_start, #lines do
		out[#out + 1] = lines[i]
	end
	return out
end

local function slice(lines, start, count)
	local out = {}
	for i = start, start + (count or 0) - 1 do
		out[#out + 1] = lines[i]
	end
	return out
end

-- Exact-path lookup (bufnr() pattern matching would mis-hit odd filenames).
local function buffer_for_path(path)
	for _, b in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == path then
			return b
		end
	end
	return nil
end

local function display_path(path)
	return vim.fn.fnamemodify(path, ":~:.")
end

-- Current diff hunks (vim.diff indices) between the frozen baseline and the
-- live file buffer; {} when there is nothing to review or no loaded buffer.
function M.hunks(path)
	local snap = state.snapshots[path]
	if not snap then
		return {}
	end
	local b = buffer_for_path(path)
	if not b then
		return {}
	end
	return diff_indices(snap, vim.api.nvim_buf_get_lines(b, 0, -1, false))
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

-- Feed header: title + VERTICAL key list. A horizontal hint line gets
-- clipped in the narrow (36-col) sidebar, so each key gets its own line.
local FEED_KEY_LINES = {
	"<CR>/d  review (float)",
	"e       open file",
	"r       mark reviewed",
	"?       toggle help",
	"q       close",
}
local FEED_HEADER_LINES = 1 + #FEED_KEY_LINES + 1 -- title + keys + blank

local function feed_redraw()
	local f = state.feed
	-- Only redraw a visible feed; a hidden buffer is rebuilt on open.
	if not (f.buf and vim.api.nvim_buf_is_valid(f.buf) and f.win and vim.api.nvim_win_is_valid(f.win)) then
		return
	end
	local lines = { "Herdr changes" }
	for _, kl in ipairs(FEED_KEY_LINES) do
		lines[#lines + 1] = kl
	end
	lines[#lines + 1] = ""
	for _, c in ipairs(state.changes) do
		if c.conflict then
			if c.merge_conflicts then
				lines[#lines + 1] = string.format("⚠ %s  conflict (%d)  %s", c.display, c.merge_conflicts, c.time)
			else
				lines[#lines + 1] = string.format("⚠ %s  conflict  %s", c.display, c.time)
			end
		else
			-- Icon reflects whether a review round is still pending for this
			-- path; the hunk count is only meaningful with a loaded buffer.
			local pending = state.snapshots[c.path] ~= nil
			local line = string.format(
				"%s %s  +%d -%d",
				pending and "●" or "✓",
				c.display,
				c.added,
				c.removed
			)
			if pending and buffer_for_path(c.path) then
				line = line .. string.format("  · %d hunks", #M.hunks(c.path))
			end
			lines[#lines + 1] = line .. "  " .. c.time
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
		if entry.conflict and entry.merge_conflicts then
			vim.notify(
				("herdr-ask: merged with %d conflict(s) in %s — resolve <<<<<<< markers"):format(
					entry.merge_conflicts,
					entry.display
				),
				vim.log.levels.WARN
			)
		elseif entry.merged then
			vim.notify(("herdr-ask: merged agent changes into %s (your edits kept)"):format(entry.display))
		elseif entry.conflict then
			vim.notify(
				("herdr-ask: ⚠ %s changed on disk; buffer has unsaved edits (not reloaded)"):format(entry.display),
				vim.log.levels.WARN
			)
		else
			vim.notify(("herdr-ask: +%d -%d %s (reloaded)"):format(entry.added, entry.removed, entry.display))
		end
	end
end

-- Apply hunk i of the diff to the FROZEN baseline. The live file/buffer is
-- never touched: accepting an agent hunk advances the review baseline toward
-- the current content. When no hunks remain the round is complete (snapshot
-- cleared, like mark_reviewed) so the next external change starts fresh.
function M.apply_hunk(path, i)
	if not state.opts then
		return false, "watch is not running"
	end
	local snap = state.snapshots[path]
	if not snap then
		return false, "no agent changes recorded"
	end
	local b = buffer_for_path(path)
	if not b then
		return false, "buffer not loaded"
	end
	local cur = vim.api.nvim_buf_get_lines(b, 0, -1, false)
	local idx = diff_indices(snap, cur)
	if type(i) ~= "number" or i < 1 or i > #idx then
		return false, "invalid hunk index"
	end
	local sa, ca, sb, cb = unpack(idx[i])
	local nb = M._replace_range(snap, sa, ca, slice(cur, sb, cb))
	state.snapshots[path] = nb
	local display = display_path(path)
	if #diff_indices(nb, cur) == 0 then
		state.snapshots[path] = nil
		feed_redraw()
		vim.notify(("herdr-ask: applied hunk %d/%d — %s (round complete)"):format(i, #idx, display))
		return true
	end
	feed_redraw()
	vim.notify(("herdr-ask: applied hunk %d/%d — %s"):format(i, #idx, display))
	return true
end

-- Revert hunk i: rewrite the live buffer toward the frozen baseline and write
-- the file. Refuses on a modified buffer so unsaved user edits are never
-- clobbered. The write goes through the buffer so BufWritePost updates the
-- watch fingerprint (our own write must not look like an external change).
function M.revert_hunk(path, i)
	if not state.opts then
		return false, "watch is not running"
	end
	local snap = state.snapshots[path]
	if not snap then
		return false, "no agent changes recorded"
	end
	local b = buffer_for_path(path)
	if not b then
		return false, "buffer not loaded"
	end
	local cur = vim.api.nvim_buf_get_lines(b, 0, -1, false)
	local idx = diff_indices(snap, cur)
	if type(i) ~= "number" or i < 1 or i > #idx then
		return false, "invalid hunk index"
	end
	if vim.bo[b].modified then
		return false, "buffer has unsaved edits"
	end
	local sa, ca, sb, cb = unpack(idx[i])
	local nc = M._replace_range(cur, sb, cb, slice(snap, sa, ca))
	vim.api.nvim_buf_set_lines(b, 0, -1, false, nc)
	local ok, werr = pcall(vim.api.nvim_buf_call, b, function()
		vim.cmd("write")
	end)
	if not ok then
		return false, "write failed: " .. tostring(werr)
	end
	feed_redraw()
	vim.notify(("herdr-ask: reverted hunk %d/%d — %s"):format(i, #idx, display_path(path)))
	return true
end

-- Conflict fallback: keep the user's edits, never reload, warn as before.
-- Their current (possibly unsaved) content is the review baseline so
-- subsequent agent writes diff against what the user actually had.
local function fallback_conflict(buf, path)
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
end

local function on_external_change(buf, path, deleted)
	if vim.bo[buf].modified then
		local base = state.saved_content[path]
		-- No merge possible (deleted, disabled, no git, unknown base): keep the
		-- exact old conflict-warning behaviour and never clobber.
		if deleted or not state.opts.merge or vim.fn.executable("git") ~= 1 or base == nil then
			fallback_conflict(buf, path)
			return
		end
		local ours = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		local theirs = vim.fn.readfile(path)
		-- Capture the review baseline BEFORE overwriting the buffer.
		if state.snapshots[path] == nil then
			state.snapshots[path] = ours
		end
		local f_ours = vim.fn.tempname()
		local f_base = vim.fn.tempname()
		local f_theirs = vim.fn.tempname()
		vim.fn.writefile(ours, f_ours)
		vim.fn.writefile(base, f_base)
		vim.fn.writefile(theirs, f_theirs)
		-- git merge-file works outside repos too and is synchronous here (small
		-- text files): exit 0 = clean, >0 = number of conflicts. Errors (binary
		-- or unreadable inputs) exit 255 with EMPTY stdout; vim.system reports
		-- unsigned exit codes, so `< 0` never fires. Treat >= 128 as a git error
		-- (real conflict counts stay far below) and never accept an empty
		-- merge result for a non-empty buffer — misreading that as a conflict
		-- would split "" into {} and wipe the user's unsaved buffer.
		local ok_run, res = pcall(function()
			return vim
				.system({
					"git",
					"merge-file",
					"-p",
					"-L",
					"your edits",
					"-L",
					"last saved",
					"-L",
					"agent changes",
					f_ours,
					f_base,
					f_theirs,
				}, { text = true })
				:wait()
		end)
		pcall(vim.fn.delete, f_ours)
		pcall(vim.fn.delete, f_base)
		pcall(vim.fn.delete, f_theirs)
		if
			not ok_run
			or not res
			or res.stdout == nil
			or res.code == nil
			or res.code < 0
			or res.code >= 128
			or (res.signal or 0) ~= 0
			or (res.stdout == "" and #ours > 0)
		then
			fallback_conflict(buf, path)
			return
		end
		local merged = vim.split(res.stdout, "\n", { plain = true })
		if merged[#merged] == "" then
			table.remove(merged) -- drop trailing-newline element (like readfile)
		end
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, merged)
		-- Buffer intentionally stays modified; disk is NOT written (the user
		-- saves when ready). Adopt the disk fingerprint so re-running the check
		-- does not repeatedly re-merge this same external change.
		state.baseline[buf] = fingerprint(path)
		pcall(function()
			require("gitsigns").refresh(buf)
		end)
		if res.code == 0 then
			local idx = diff_indices(ours, merged)
			local added, removed, first = 0, 0, nil
			for _, h in ipairs(idx) do
				added = added + h[4]
				removed = removed + h[2]
				first = first or h[3]
			end
			record({
				path = path,
				buf = buf,
				time = os.date("%H:%M:%S"),
				added = added,
				removed = removed,
				first_line = first or 1,
				merged = true,
			})
		else
			record({
				path = path,
				buf = buf,
				time = os.date("%H:%M:%S"),
				conflict = true,
				merge_conflicts = res.code,
			})
		end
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
	-- Buffer == disk again after the reload: this is the new merge base.
	state.saved_content[path] = new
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

-- Corner help float: keeps the active surface's keys visible without ever
-- taking focus/keys (focusable=false). Context picks the key list. The hunk
-- float embeds its keys as a footer instead (a corner float would overlap it).
local HELP_LINES = {
	feed = FEED_KEY_LINES,
	tab = {
		"q/Esc  close review",
		"a      apply hunk at cursor",
		"R      revert hunk at cursor",
		"?      toggle help",
	},
}

local function close_help()
	local h = state.help
	if h.win and vim.api.nvim_win_is_valid(h.win) then
		pcall(vim.api.nvim_win_close, h.win, true)
	end
	if h.buf and vim.api.nvim_buf_is_valid(h.buf) then
		pcall(vim.api.nvim_buf_delete, h.buf, { force = true })
	end
	state.help = { buf = nil, win = nil, context = nil }
end

local function open_help(context)
	close_help() -- close any existing help first so toggles never leak
	local lines = HELP_LINES[context]
	if not lines then
		return
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	local cols = vim.o.columns
	local win = vim.api.nvim_open_win(buf, false, {
		relative = "editor",
		anchor = "NE",
		row = 1,
		col = cols - 1,
		width = math.min(46, math.max(cols - 2, 10)),
		height = #lines,
		border = "rounded",
		title = " keys ",
		focusable = false,
		style = "minimal",
	})
	state.help = { buf = buf, win = win, context = context }
end

local function toggle_help(context)
	if state.help.win and vim.api.nvim_win_is_valid(state.help.win) then
		close_help()
		return
	end
	open_help(context)
end

-- Non-float windows in the tabpage of `win`: only these are real splits the
-- user can close; a float never counts toward "last window" (E444).
local function nonfloat_win_count(win)
	local n = 0
	for _, w in ipairs(vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(win))) do
		if vim.api.nvim_win_get_config(w).relative == "" then
			n = n + 1
		end
	end
	return n
end

function M.toggle_feed()
	if not state.opts then
		vim.notify("herdr-ask: watch is disabled (opts.watch.enabled = false)", vim.log.levels.WARN)
		return
	end
	local f = state.feed
	if f.win and vim.api.nvim_win_is_valid(f.win) then
		-- E444: a sidebar must never close the tabpage's last window. If the
		-- feed is the only non-float window, keep the window but turn it into
		-- a usable empty buffer and drop the feed buffer.
		if nonfloat_win_count(f.win) <= 1 then
			local old_buf = f.buf
			vim.api.nvim_win_call(f.win, function()
				vim.cmd("enew")
			end)
			if old_buf and vim.api.nvim_buf_is_valid(old_buf) then
				pcall(vim.api.nvim_buf_delete, old_buf, { force = true })
			end
			f.win = nil
			f.buf = nil
			if state.help.context == "feed" then
				close_help()
			end
			return
		end
		vim.api.nvim_win_close(f.win, true)
		f.win = nil
		if state.help.context == "feed" then
			close_help()
		end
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
			return state.changes[row - FEED_HEADER_LINES] -- title + keys + blank
		end
		-- gitsigns' vs-git signs mix user+agent edits; the feed review uses
		-- the frozen pre-agent baseline instead. With no baseline yet, both
		-- review and open fall back to jumping to the file.
		local function open_entry(c, want_review)
			if want_review and state.snapshots[c.path] then
				local rb = buffer_for_path(c.path)
				if rb then
					M.review_float(rb)
					return
				end
			end
			-- Jump to the file in another window. If the feed is the only
			-- non-float window, wincmd p would stay in the feed and :edit
			-- would hijack the sidebar; open a real window first instead.
			if nonfloat_win_count(vim.api.nvim_get_current_win()) > 1 then
				vim.cmd("wincmd p")
			else
				vim.cmd("rightbelow new")
			end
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
		vim.keymap.set("n", "?", function()
			toggle_help("feed")
		end, { buffer = f.buf })
	end
	f.win = vim.api.nvim_open_win(f.buf, true, { split = "left", width = state.opts.feed_width })
	vim.wo[f.win].number = false
	vim.wo[f.win].relativenumber = false
	vim.wo[f.win].signcolumn = "no"
	feed_redraw()
end

-- The review maps q and <Esc> in both diff windows, including the user's real
-- file buffer. Those mappings are temporary: save any pre-existing
-- buffer-local maps and restore them on every close route (close handler or
-- external :tabclose), so macro recording and the user's own mappings keep
-- working afterwards.
local function restore_review_maps()
	for b, prev in pairs(state.saved_maps) do
		if vim.api.nvim_buf_is_valid(b) then
			for _, key in ipairs(REVIEW_KEYS) do
				pcall(vim.keymap.del, "n", key, { buffer = b })
				local saved = prev and prev[key]
				if saved and saved.buffer == 1 and not vim.tbl_isempty(saved) then
					pcall(vim.api.nvim_buf_call, b, function()
						vim.fn.mapset("n", false, saved)
					end)
				end
			end
		end
	end
	state.saved_maps = {}
end

-- Close the hunk float, restoring focus to the origin window (the feed when
-- it was opened from there). No help child: the float embeds its own keys.
local function close_float_review()
	local r = state.float_review
	state.float_review = nil
	if not r then
		return
	end
	if r.win and vim.api.nvim_win_is_valid(r.win) then
		pcall(vim.api.nvim_win_close, r.win, true)
	end
	if r.buf and vim.api.nvim_buf_is_valid(r.buf) then
		pcall(vim.api.nvim_buf_delete, r.buf, { force = true })
	end
	local target
	if r.origin and vim.api.nvim_win_is_valid(r.origin) then
		target = r.origin
	elseif state.feed.win and vim.api.nvim_win_is_valid(state.feed.win) then
		target = state.feed.win
	end
	if target then
		pcall(vim.api.nvim_set_current_win, target)
	else
		pcall(vim.cmd, "wincmd p")
	end
end

-- Embedded key footer for the hunk float: compact aligned columns that fit
-- inside the narrow float (no separate help window to overlap it).
-- One key per line: a two-column footer gets clipped in narrow floats
-- (herdr panes), and vertical reads better than truncated horizontal.
local FLOAT_KEY_LINES = {
	"]c/[c  next/prev hunk",
	"a      apply hunk",
	"R      revert (writes disk)",
	"D      full diff",
	"q/Esc  back",
	"?      hide keys",
}

-- Render only the current hunk: baseline (a-side) and current (b-side) slices
-- with a little context, changed lines highlighted DiffDelete/DiffAdd, plus
-- the toggleable keys footer. Kept narrow so it reads well in the float.
local function render_float()
	local r = state.float_review
	if not r then
		return
	end
	if not (r.win and vim.api.nvim_win_is_valid(r.win) and r.buf and vim.api.nvim_buf_is_valid(r.buf)) then
		return
	end
	if r.show_keys == nil then
		r.show_keys = true
	end
	local snap = state.snapshots[r.path]
	local b = buffer_for_path(r.path)
	if not snap or not b then
		close_float_review()
		return
	end
	local cur = vim.api.nvim_buf_get_lines(b, 0, -1, false)
	local idx = diff_indices(snap, cur)
	if #idx == 0 then
		close_float_review()
		return
	end
	if r.idx < 1 then
		r.idx = 1
	end
	if r.idx > #idx then
		r.idx = #idx
	end
	local sa, ca, sb, cb = unpack(idx[r.idx])
	-- When the footer is hidden keep `? keys` discoverable in the header.
	local hint = r.show_keys and "" or "  · ? keys"
	local lines = {
		("%s — hunk %d/%d  (+%d -%d)%s"):format(display_path(r.path), r.idx, #idx, cb, ca, hint),
	}
	local hl_marks = {}
	local ctx = 2
	lines[#lines + 1] = "── before (agent baseline) ──"
	local a_end = (ca > 0 and (sa + ca - 1) or sa) + ctx
	for l = math.max(1, sa - ctx), math.min(#snap, a_end) do
		lines[#lines + 1] = "  " .. snap[l]
		if ca > 0 and l >= sa and l <= sa + ca - 1 then
			hl_marks[#hl_marks + 1] = { #lines, "DiffDelete" }
		end
	end
	lines[#lines + 1] = "── after (current) ──"
	local b_end = (cb > 0 and (sb + cb - 1) or sb) + ctx
	for l = math.max(1, sb - ctx), math.min(#cur, b_end) do
		lines[#lines + 1] = "  " .. cur[l]
		if cb > 0 and l >= sb and l <= sb + cb - 1 then
			hl_marks[#hl_marks + 1] = { #lines, "DiffAdd" }
		end
	end
	if r.show_keys then
		lines[#lines + 1] = "── keys ──"
		for _, kl in ipairs(FLOAT_KEY_LINES) do
			lines[#lines + 1] = kl
		end
	end
	-- Resize the float to fit header + hunk + footer, capped; taller content
	-- scrolls inside the window.
	local max_h = math.max(3, math.min(30, vim.o.lines - 6))
	local h = math.max(3, math.min(max_h, #lines))
	local row = math.max(0, math.floor((vim.o.lines - h) / 2) - 1)
	-- Reconfiguring a float requires relative + row/col to be valid; keep the
	-- existing column so the horizontal position never jumps.
	local cfg = vim.api.nvim_win_get_config(r.win)
	pcall(vim.api.nvim_win_set_config, r.win, {
		relative = "editor",
		row = row,
		col = cfg.col or 0,
		height = h,
	})
	vim.bo[r.buf].modifiable = true
	vim.api.nvim_buf_set_lines(r.buf, 0, -1, false, lines)
	vim.bo[r.buf].modifiable = false
	pcall(vim.api.nvim_buf_clear_namespace, r.buf, ns, 0, -1)
	for _, m in ipairs(hl_marks) do
		pcall(vim.api.nvim_buf_set_extmark, r.buf, ns, m[1] - 1, 0, {
			end_row = m[1],
			line_hl_group = m[2],
			hl_eol = true,
		})
	end
	pcall(vim.api.nvim_win_set_cursor, r.win, { 1, 0 })
end

-- Primary preview surface: a focused float showing one hunk at a time with
-- apply/revert actions; D drops to the full side-by-side tab.
function M.review_float(buf)
	if not state.opts then
		vim.notify("herdr-ask: watch is disabled (opts.watch.enabled = false)", vim.log.levels.WARN)
		return
	end
	buf = buf or vim.api.nvim_get_current_buf()
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	local path = vim.api.nvim_buf_get_name(buf)
	local display = display_path(path)
	local snap = state.snapshots[path]
	if not snap then
		vim.notify("herdr-ask: no agent changes recorded for " .. display)
		return
	end
	if #M.hunks(path) == 0 then
		vim.notify("herdr-ask: no pending changes for " .. display)
		return
	end
	close_float_review() -- never leak a previous float
	close_help() -- a leftover feed/tab help float would overlap; float embeds its keys
	local origin = vim.api.nvim_get_current_win()
	local fbuf = vim.api.nvim_create_buf(false, true)
	vim.bo[fbuf].buftype = "nofile"
	vim.bo[fbuf].bufhidden = "wipe"
	vim.bo[fbuf].swapfile = false
	vim.bo[fbuf].filetype = vim.bo[buf].filetype
	local width = math.max(20, math.min(100, vim.o.columns - 8))
	local height = math.max(6, math.min(30, vim.o.lines - 6))
	local row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
	local col = math.max(0, math.floor((vim.o.columns - width) / 2))
	local fwin = vim.api.nvim_open_win(fbuf, true, {
		relative = "editor",
		row = row,
		col = col,
		width = width,
		height = height,
		border = "rounded",
		title = " herdr review ",
	})
	vim.wo[fwin].wrap = false
	vim.wo[fwin].number = false
	vim.wo[fwin].relativenumber = false
	vim.wo[fwin].signcolumn = "no"
	vim.wo[fwin].cursorline = true
	state.float_review = {
		buf = fbuf,
		win = fwin,
		path = path,
		idx = 1,
		origin = origin,
		file_buf = buf,
		show_keys = true, -- embedded keys footer visible by default
	}
	render_float()
	local function step(delta)
		local r = state.float_review
		if not r then
			return
		end
		local n = #M.hunks(r.path)
		if n == 0 then
			close_float_review()
			return
		end
		r.idx = math.max(1, math.min(n, r.idx + delta))
		render_float()
	end
	vim.keymap.set("n", "]c", function()
		step(1)
	end, { buffer = fbuf })
	vim.keymap.set("n", "[c", function()
		step(-1)
	end, { buffer = fbuf })
	vim.keymap.set("n", "a", function()
		local r = state.float_review
		if not r then
			return
		end
		local ok, err = M.apply_hunk(r.path, r.idx)
		if not ok then
			if err then
				vim.notify("herdr-ask: " .. tostring(err), vim.log.levels.WARN)
			end
			return
		end
		if state.snapshots[r.path] == nil then
			close_float_review() -- round complete: back to the feed
		else
			render_float()
		end
	end, { buffer = fbuf })
	vim.keymap.set("n", "R", function()
		local r = state.float_review
		if not r then
			return
		end
		local ok, err = M.revert_hunk(r.path, r.idx)
		if not ok then
			if err then
				vim.notify("herdr-ask: " .. tostring(err), vim.log.levels.WARN)
			end
			return
		end
		if #M.hunks(r.path) == 0 then
			close_float_review()
		else
			render_float()
		end
	end, { buffer = fbuf })
	vim.keymap.set("n", "D", function()
		local r = state.float_review
		if not r then
			return
		end
		local fb = r.file_buf
		if not (fb and vim.api.nvim_buf_is_valid(fb)) then
			fb = buffer_for_path(r.path)
		end
		close_float_review()
		if fb then
			M.review(fb)
		end
	end, { buffer = fbuf })
	vim.keymap.set("n", "q", close_float_review, { buffer = fbuf })
	vim.keymap.set("n", "<Esc>", close_float_review, { buffer = fbuf })
	vim.keymap.set("n", "?", function()
		local r = state.float_review
		if not r then
			return
		end
		-- Toggle the embedded footer only; never open a separate help window.
		r.show_keys = not r.show_keys
		render_float()
	end, { buffer = fbuf })
end

-- Native diff review (claudecode.nvim style): pre-agent snapshot vs the live
-- file, side by side in a new tab. q/Esc close; a/R act on the hunk under
-- the cursor (right window uses the b-range, left uses the a-range).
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
		vim.notify("herdr-ask: no agent changes recorded for " .. display_path(path))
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
		close_help()
		if vim.api.nvim_tabpage_is_valid(review_tab) then
			vim.api.nvim_set_current_tabpage(review_tab)
			vim.cmd("tabclose")
		end
		restore_review_maps()
		if state.review_tab == review_tab then
			state.review_tab = nil
		end
		if vim.api.nvim_tabpage_is_valid(origin_tab) then
			vim.api.nvim_set_current_tabpage(origin_tab)
		end
	end
	local function hunk_under_cursor()
		local snap_now = state.snapshots[path]
		if not snap_now then
			return nil
		end
		local cur_win = vim.api.nvim_get_current_win()
		local cur_buf = vim.api.nvim_win_get_buf(cur_win)
		local cursor_line = vim.api.nvim_win_get_cursor(cur_win)[1]
		local live = buffer_for_path(path) or buf
		if not vim.api.nvim_buf_is_valid(live) then
			return nil
		end
		local live_lines = vim.api.nvim_buf_get_lines(live, 0, -1, false)
		local idx = diff_indices(snap_now, live_lines)
		local side_a = cur_buf == old
		local best, best_dist
		for i, h in ipairs(idx) do
			local sa, ca, sb, cb = unpack(h)
			local start, count
			if side_a then
				start, count = sa, ca
			else
				start, count = sb, cb
			end
			if count > 0 then
				if cursor_line >= start and cursor_line <= start + count - 1 then
					return i
				end
			else
				-- Empty range (insertion/delete on one side): nearest start.
				local dist = math.abs(cursor_line - start)
				if not best_dist or dist < best_dist then
					best, best_dist = i, dist
				end
			end
		end
		return best
	end
	local function refresh_old()
		if vim.api.nvim_buf_is_valid(old) then
			vim.bo[old].modifiable = true
			vim.api.nvim_buf_set_lines(old, 0, -1, false, state.snapshots[path] or {})
			vim.bo[old].modifiable = false
		end
		pcall(vim.cmd, "diffupdate")
	end
	local function act(fn)
		local hi = hunk_under_cursor()
		if not hi then
			vim.notify("herdr-ask: no hunk under cursor", vim.log.levels.WARN)
			return
		end
		local ok, err = fn(path, hi)
		if not ok then
			if err then
				vim.notify("herdr-ask: " .. tostring(err), vim.log.levels.WARN)
			end
			return
		end
		if state.snapshots[path] == nil then
			close_review()
			return
		end
		refresh_old()
	end
	for _, b in ipairs({ old, buf }) do
		local saved = {}
		for _, key in ipairs(REVIEW_KEYS) do
			local lhs = key == "<Esc>" and ESC or key
			saved[key] = vim.fn.maparg(lhs, "n", false, true)
		end
		state.saved_maps[b] = saved
		vim.keymap.set("n", "q", close_review, { buffer = b })
		vim.keymap.set("n", "<Esc>", close_review, { buffer = b })
		vim.keymap.set("n", "?", function()
			toggle_help("tab")
		end, { buffer = b })
		vim.keymap.set("n", "a", function()
			act(M.apply_hunk)
		end, { buffer = b })
		vim.keymap.set("n", "R", function()
			act(M.revert_hunk)
		end, { buffer = b })
	end
	open_help("tab")
	vim.notify("herdr-ask: reviewing — ]c/[c hunks · a apply · R revert · ? help · q/Esc close")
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
		feed_width = 36,
		merge = true, -- 3-way git merge-file on modified buffers (false = warn only)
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
				-- Freshly read == disk: the merge base for this buffer.
				state.saved_content[path] = vim.api.nvim_buf_get_lines(ev.buf, 0, -1, false)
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
			local path = vim.api.nvim_buf_get_name(ev.buf)
			state.baseline[ev.buf] = fingerprint(path)
			-- The just-saved content now equals disk: new merge base.
			if path ~= "" then
				state.saved_content[path] = vim.api.nvim_buf_get_lines(ev.buf, 0, -1, false)
			end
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
	-- Review tab closed by any route (q/Esc, :tabclose): restore maps + help.
	vim.api.nvim_create_autocmd("TabClosed", {
		group = state.group,
		callback = function()
			if state.review_tab and not vim.api.nvim_tabpage_is_valid(state.review_tab) then
				state.review_tab = nil
				restore_review_maps()
				if state.help.context == "tab" then
					close_help()
				end
			end
		end,
	})
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = state.group,
		callback = function()
			M.stop()
		end,
	})
	-- Merge base for buffers already loaded before setup: only trust it when
	-- the buffer is clean (current == disk); a modified buffer's base is
	-- unknown, so merging falls back to the conflict warning.
	for _, b in ipairs(watched_buffers()) do
		if not vim.bo[b.buf].modified then
			state.saved_content[b.path] = vim.api.nvim_buf_get_lines(b.buf, 0, -1, false)
		end
	end
	sync_watches()
	check_all() -- baseline buffers already loaded before setup
end

function M.stop()
	close_float_review()
	close_help()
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
	state.float_review = nil
	state.help = { buf = nil, win = nil, context = nil }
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
	state.saved_content = {}
	state.backend = nil
	state.opts = nil
end

-- Introspection for tests/statusline.
function M._state()
	return state
end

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

-- Merge base (last content where buffer == disk) for a buffer or path.
function M.saved_content(buf)
	local path
	if type(buf) == "string" then
		path = buf
	else
		local b = buf or vim.api.nvim_get_current_buf()
		if not vim.api.nvim_buf_is_valid(b) then
			return nil
		end
		path = vim.api.nvim_buf_get_name(b)
	end
	return state.saved_content[path]
end

return M