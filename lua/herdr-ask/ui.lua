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

return M