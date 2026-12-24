-- Live file watch: while herdr agents edit files on disk, keep nvim buffers in
-- sync and make the changes visible.
--
-- Detection: poll mtimes of loaded file buffers (robust against atomic
-- writes/renames, unlike fs_event on a replaced inode). Unmodified buffers
-- reload automatically; modified buffers are never clobbered — a conflict
-- entry is recorded instead.
--
-- Visibility: vim.diff between pre/post-reload contents highlights changed
-- lines (add/change/delete), a notification summarizes +a -r, gitsigns is
-- refreshed, and a live feed (:HerdrChanges) streams every external change;
-- <CR> jumps to the first changed line.
local M = {}

local ns = vim.api.nvim_create_namespace("herdr-ask-watch")
local unpack = table.unpack or unpack

local state = {
	timer = nil,
	baseline = {}, -- buf -> { sec, nsec, size }
	snapshots = {}, -- buf -> lines (pre-reload)
	changes = {}, -- newest first: { path, buf, time, added, removed, first_line, conflict }
	feed = { buf = nil, win = nil },
	opts = nil,
	group = nil,
}

local function stat_key(path)
	local st = vim.uv.fs_stat(path)
	if not st then
		return nil
	end
	return { st.mtime.sec, st.mtime.nsec, st.size }
end

local function same_key(a, b)
	return a and b and a[1] == b[1] and a[2] == b[2] and a[3] == b[3]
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

-- Pure: vim.diff indices -> highlight ranges { l1, l2, kind }.
function M.diff_hunks(old, new)
	local a = table.concat(old, "\n") .. "\n"
	local b = table.concat(new, "\n") .. "\n"
	local ok, hunks = pcall(vim.diff, a, b, { result_type = "indices", algorithm = "histogram" })
	if not ok or type(hunks) ~= "table" then
		return {}
	end
	local out = {}
	for _, h in ipairs(hunks) do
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
	vim.defer_fn(function()
		if vim.api.nvim_buf_is_valid(buf) then
			pcall(vim.api.nvim_buf_clear_namespace, buf, ns, 0, -1)
		end
	end, state.opts.highlight_ms)
end

local function feed_redraw()
	local f = state.feed
	if not (f.buf and vim.api.nvim_buf_is_valid(f.buf)) then
		return
	end
	local lines = { "Herdr changes (live) — <CR> open · q close", "" }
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
	local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	if vim.bo[buf].modified then
		state.baseline[buf] = stat_key(path)
		record({
			path = path,
			buf = buf,
			time = os.date("%H:%M:%S"),
			conflict = true,
		})
		return
	end
	if deleted then
		state.baseline[buf] = nil
		record({ path = path, buf = buf, time = os.date("%H:%M:%S"), added = 0, removed = #old, first_line = 1 })
		return
	end
	-- Reload, then diff pre/post contents.
	vim.cmd("checktime " .. buf)
	state.baseline[buf] = stat_key(path)
	local new = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local hunks = M.diff_hunks(old, new)
	local added, removed, first = 0, 0, nil
	for _, h in ipairs(vim.diff(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n", { result_type = "indices" }) or {}) do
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

local function tick()
	for _, b in ipairs(watched_buffers()) do
		local key = stat_key(b.path)
		local base = state.baseline[b.buf]
		if not base then
			state.baseline[b.buf] = key -- first sight: baseline only
		elseif not same_key(base, key) then
			on_external_change(b.buf, b.path, key == nil)
		end
	end
end

function M.toggle_feed()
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
		vim.keymap.set("n", "<CR>", function()
			local row = vim.api.nvim_win_get_cursor(0)[1]
			local c = state.changes[row - 2] -- header + blank line
			if not c then
				return
			end
			-- jump to the file in the previous window
			vim.cmd("wincmd p")
			vim.cmd.edit(vim.fn.fnameescape(c.path))
			if not c.conflict and c.first_line then
				pcall(vim.api.nvim_win_set_cursor, 0, { c.first_line, 0 })
			end
		end, { buffer = f.buf })
	end
	f.win = vim.api.nvim_open_win(f.buf, true, { split = "left", width = state.opts.feed_width })
	vim.wo[f.win].number = false
	vim.wo[f.win].relativenumber = false
	vim.wo[f.win].signcolumn = "no"
	feed_redraw()
end

function M.setup(opts)
	M.stop()
	state.opts = vim.tbl_deep_extend("force", {
		interval = 500,
		highlight_ms = 10000,
		notify = true,
		feed_width = 48,
	}, opts or {})
	vim.o.autoread = true
	state.group = vim.api.nvim_create_augroup("HerdrAskWatch", { clear = true })
	-- Our own writes must not look external.
	vim.api.nvim_create_autocmd("BufWritePost", {
		group = state.group,
		callback = function(ev)
			state.baseline[ev.buf] = stat_key(vim.api.nvim_buf_get_name(ev.buf))
		end,
	})
	vim.api.nvim_create_autocmd("BufDelete", {
		group = state.group,
		callback = function(ev)
			state.baseline[ev.buf] = nil
		end,
	})
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = state.group,
		callback = function()
			M.stop()
		end,
	})
	state.timer = vim.uv.new_timer()
	state.timer:start(state.opts.interval, state.opts.interval, vim.schedule_wrap(tick))
end

function M.stop()
	if state.timer then
		state.timer:stop()
		state.timer:close()
		state.timer = nil
	end
end

-- Introspection for tests/statusline.
function M.changes()
	return state.changes
end

return M