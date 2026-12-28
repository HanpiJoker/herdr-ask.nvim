-- Headless unit tests: nvim -l tests/ui.lua   (from the plugin root)
-- Wrapping question input float: vertical growth on long text, submit/cancel
-- contract (same as vim.ui.input), completion bridge. Buffer-local mapping
-- callbacks are invoked directly — deterministic without a real UI.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local ui = require("herdr-ask.ui")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

local function keymap_cb(buf, lhs)
	for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "i")) do
		-- nvim normalizes <C-c> to <C-C>; compare case-insensitively
		if m.lhs:lower() == lhs:lower() and m.callback then
			return m.callback
		end
	end
	return nil
end

-- long default text wraps and grows the window vertically (not horizontally)
do
	local got = "unset"
	local long = string.rep("word ", 60) -- ~300 chars, wider than the box
	local win, buf = ui.input({ prompt = "Ask: ", default = long }, function(text)
		got = text
	end)
	check("input: window opened", vim.api.nvim_win_is_valid(win))
	local h = vim.api.nvim_win_get_height(win)
	check("input: long text grows height", h > 1, h)
	check("input: wrap + linebreak on", vim.wo[win].wrap and vim.wo[win].linebreak)
	local w = vim.api.nvim_win_get_config(win).width
	check("input: width stays bounded", w <= 80, w)
	local submit = keymap_cb(buf, "<CR>")
	check("input: <CR> mapping present", submit ~= nil)
	submit()
	check("input: submit returns full text", got == vim.trim(long) or got == long, got and got:sub(1, 40))
	check("input: window closed after submit", not vim.api.nvim_win_is_valid(win))
end

-- height is capped; multi-line content joins with \n on submit
do
	local got
	local win, buf = ui.input({ prompt = "Ask: " }, function(text)
		got = text
	end)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "first line", "second line" })
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { string.rep("x", 5000) })
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
	local h = vim.api.nvim_win_get_height(win)
	check("input: height capped", h <= math.min(12, vim.o.lines - 8), h)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b" })
	keymap_cb(buf, "<CR>")()
	check("input: multiline joins with newline", got == "a\nb", vim.inspect(got))
end

-- Esc / C-c cancel with nil; external window close also cancels
do
	local got = "unset"
	local win, buf = ui.input({ prompt = "Ask: " }, function(text)
		got = text
	end)
	keymap_cb(buf, "<Esc>")()
	check("input: Esc cancels (nil)", got == vim.NIL or got == nil, vim.inspect(got))
	check("input: closed after cancel", not vim.api.nvim_win_is_valid(win))

	local got2 = "unset"
	local win2 = ui.input({ prompt = "Ask: " }, function(text)
		got2 = text
	end)
	vim.api.nvim_win_close(win2, true)
	check("input: external close cancels (nil)", got2 == vim.NIL or got2 == nil, vim.inspect(got2))
end

-- completion: cmdline-style closure bridged to omnifunc; /@ leads only
do
	local seen = {}
	local comp = function(lead)
		seen[#seen + 1] = lead
		if lead == "/re" then
			return { "/review", "/refactor" }
		end
		return {}
	end
	local win, buf = ui.input({ prompt = "Ask: ", completion = comp }, function() end)
	check("input: omnifunc wired", vim.bo[buf].omnifunc ~= "")
	vim.api.nvim_set_current_win(win)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "ask /re" })
	vim.api.nvim_win_set_cursor(win, { 1, 7 })
	local base = ui._omnifunc(1, "")
	check("input: omnifunc findstart at lead", base == 4, base)
	local matches = ui._omnifunc(0, "/re")
	check("input: omnifunc returns matches", vim.deep_equal(matches, { "/review", "/refactor" }), vim.inspect(matches))
	-- non-slash lead completes nothing
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "plain words" })
	vim.api.nvim_win_set_cursor(win, { 1, 11 })
	check("input: plain lead no matches", vim.deep_equal(ui._omnifunc(0, "words"), {}))
	keymap_cb(buf, "<C-c>")()
end

-- history cycling: Up = older, Down = newer, draft restored past newest
do
	local hist = { "newest", "older\nline2", "oldest" }
	local win, buf = ui.input({ prompt = "Ask: ", history = hist }, function() end)
	vim.api.nvim_set_current_win(win)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "my draft" })
	local up, down = keymap_cb(buf, "<Up>"), keymap_cb(buf, "<Down>")
	check("input: history <Up>/<Down> mapped", up ~= nil and down ~= nil)
	local function lines()
		return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	end
	up()
	check("input: Up recalls newest", lines()[1] == "newest", vim.inspect(lines()))
	up()
	check("input: Up again multiline entry", vim.deep_equal(lines(), { "older", "line2" }), vim.inspect(lines()))
	down()
	check("input: Down back to newest", lines()[1] == "newest", vim.inspect(lines()))
	down()
	check("input: Down past newest restores draft", vim.deep_equal(lines(), { "my draft" }), vim.inspect(lines()))
	up()
	up()
	up()
	up()
	check("input: Up clamps at oldest", lines()[1] == "oldest", vim.inspect(lines()))
	keymap_cb(buf, "<C-c>")()
end

-- no history opts: <Up>/<Down> keep their default meaning (no mapping)
do
	local _, buf = ui.input({ prompt = "Ask: " }, function() end)
	check("input: no history no Up map", keymap_cb(buf, "<Up>") == nil)
	keymap_cb(buf, "<C-c>")()
end

if failures > 0 then
	print(("ui: %d FAILURES"):format(failures))
	vim.cmd("cq")
else
	print("ui: ALL PASS")
end