-- UI helpers: agent display, picker passthrough, and a payload preview float
-- (review-before-submit, after herdr-context's composer).
local M = {}

function M.display_agent(a)
	return string.format("%s · %s · %s · %s", a.kind, a.status, a.name or a.pane_id, vim.fn.fnamemodify(a.cwd, ":t"))
end

function M.select(items, opts, on_choice)
	vim.ui.select(items, opts, on_choice)
end

-- preview(title, lines, on_choice): modal float; <CR>/y submit, e edit the
-- message, q/<Esc> cancel. on_choice("submit"|"edit"|"cancel").
function M.preview(title, lines, on_choice)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].filetype = "markdown"
	local width = math.max(40, math.min(100, vim.o.columns - 8))
	local height = math.max(3, math.min(#lines, vim.o.lines - 8))
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
		col = math.max(0, math.floor((vim.o.columns - width) / 2)),
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " " .. title .. " ",
		title_pos = "center",
	})
	vim.wo[win].wrap = true
	local function done(choice)
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
		on_choice(choice)
	end
	for _, k in ipairs({ "<CR>", "y" }) do
		vim.keymap.set("n", k, function()
			done("submit")
		end, { buffer = buf })
	end
	vim.keymap.set("n", "e", function()
		done("edit")
	end, { buffer = buf })
	for _, k in ipairs({ "q", "<Esc>" }) do
		vim.keymap.set("n", k, function()
			done("cancel")
		end, { buffer = buf })
	end
	return win
end

-- input(opts, on_choice): question input float. Single-line vim.ui.input
-- providers (snacks.input) scroll long text horizontally; this wraps at word
-- boundaries and grows vertically so the whole question stays visible.
-- <CR> submits (lines joined with "\n"), <Esc>/<C-c> cancels (nil) — same
-- contract as vim.ui.input. opts.completion keeps the cmdline-style closure
-- (ArgLead, CmdLine, CursorPos); auto-popped while typing, also <C-x><C-o>.
function M.input(opts, on_choice)
	opts = opts or {}
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	local width = math.max(40, math.min(80, vim.o.columns - 8))
	local max_height = math.max(4, math.min(12, vim.o.lines - 8))
	local function place(height)
		return {
			relative = "editor",
			row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
			col = math.max(0, math.floor((vim.o.columns - width) / 2)),
			width = width,
			height = height,
		}
	end
	local win = vim.api.nvim_open_win(buf, true, vim.tbl_extend("force", place(1), {
		style = "minimal",
		border = "rounded",
		title = " " .. (opts.prompt or "Input"):gsub("%s+$", "") .. " ",
		title_pos = "center",
	}))
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true

	-- Wrapped text height drives the window height; re-center on every change
	-- so the box grows symmetrically instead of drifting down the screen.
	local function resize()
		if not vim.api.nvim_win_is_valid(win) then
			return
		end
		local ok, info = pcall(vim.api.nvim_win_text_height, win, {})
		-- nvim returns { all = <screen lines>, fill, end_row, end_vcol }
		local h = math.max(1, math.min(ok and (info.all or info.height) or 1, max_height))
		vim.api.nvim_win_set_config(win, place(h))
	end

	local closed = false
	local function done(text)
		if closed then
			return
		end
		closed = true
		-- Submit/cancel runs from insert-mode mappings: leaving insert mode
		-- here stops it leaking into the caller's buffer after the float
		-- closes (E21 on the next keystroke in a nomodifiable buffer, stray
		-- edits in a normal one).
		if vim.api.nvim_get_mode().mode:match("^[is]") then
			vim.cmd.stopinsert()
		end
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
		on_choice(text)
	end

	vim.keymap.set("i", "<CR>", function()
		done(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
	end, { buffer = buf })
	for _, k in ipairs({ "<Esc>", "<C-c>" }) do
		vim.keymap.set("i", k, function()
			done(nil)
		end, { buffer = buf })
	end
	-- <Up>/<Down> cycle opts.history (newest first, shell-style: Up = older).
	-- The in-progress draft is saved on the first Up and restored when Down
	-- cycles back past the newest entry. While the completion popup is
	-- visible the keys keep their menu-navigation meaning.
	if opts.history and #opts.history > 0 then
		local idx, draft = 0, nil
		local function set_lines(lines)
			vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
			local last = vim.api.nvim_buf_get_lines(buf, -2, -1, false)[1] or ""
			vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), #last })
			resize()
		end
		local function cycle(step)
			if vim.fn.pumvisible() == 1 then
				local key = step > 0 and "<Up>" or "<Down>"
				vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "n", false)
				return
			end
			if idx == 0 then
				draft = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
			end
			local next_idx = math.max(0, math.min(idx + step, #opts.history))
			if next_idx == idx then
				return
			end
			idx = next_idx
			if idx == 0 then
				set_lines(draft or { "" })
			else
				set_lines(vim.split(opts.history[idx], "\n"))
			end
		end
		vim.keymap.set("i", "<Up>", function()
			cycle(1)
		end, { buffer = buf })
		vim.keymap.set("i", "<Down>", function()
			cycle(-1)
		end, { buffer = buf })
	end
	-- :q / external close must cancel, not leave the callback hanging
	vim.api.nvim_create_autocmd("WinClosed", {
		buffer = buf,
		once = true,
		callback = function()
			done(nil)
		end,
	})

	if opts.completion then
		vim.b[buf].herdr_ask_completion = opts.completion
		vim.bo[buf].omnifunc = "v:lua.require'herdr-ask.ui'._omnifunc"
	end
	vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
		buffer = buf,
		callback = function()
			resize()
			if not opts.completion then
				return
			end
			-- Auto-popup like snacks.input: re-filter on every keystroke. The
			-- closure only matches /@ leads, so plain words stay quiet.
			local line = vim.api.nvim_get_current_line()
			local col = vim.api.nvim_win_get_cursor(win)[2]
			local lead = line:sub(1, col):match("%S*$")
			if lead == "" then
				return
			end
			local matches = opts.completion(lead, "", 0)
			if type(matches) == "table" and #matches > 0 then
				pcall(vim.fn.complete, col - #lead + 1, matches)
			end
		end,
	})

	if opts.default and opts.default ~= "" then
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(opts.default, "\n"))
	end
	resize()
	vim.cmd.startinsert({ bang = true })
	return win, buf
end

-- omnifunc bridge for M.input: the stored closure is cmdline-style, omnifunc
-- is findstart/base-style; translate between the two.
function M._omnifunc(findstart, base)
	local comp = vim.b.herdr_ask_completion
	if not comp then
		return findstart == 1 and -3 or {}
	end
	if findstart == 1 then
		local line = vim.api.nvim_get_current_line()
		local col = vim.api.nvim_win_get_cursor(0)[2]
		local lead = line:sub(1, col):match("%S*$")
		return col - #lead
	end
	return comp(base, "", 0) or {}
end

return M