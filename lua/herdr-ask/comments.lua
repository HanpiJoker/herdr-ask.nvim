-- Code-review comments: store + extmark anchoring (herdr-nvim semantics) plus
-- rendering (sign-column rail, line tint, callout above the first line), and
-- the prompt/location formatting shared with references.
local M = {}

local context = require("herdr-ask.context")

M.ns = vim.api.nvim_create_namespace("herdr-ask-comments")
local store = {} -- id -> { bufnr, extmark, text, created_at, has_cols }
local next_id = 1

-- An annotated block is drawn as three cooperating layers:
--   * a solid rail in the SIGN COLUMN, one cell per line of the block
--   * a subtle full-width background tint over those same lines
--   * a callout above the first line naming the comment
--
-- The rail lives in the sign column rather than as inline virt_text on purpose:
-- inline text shifts the annotated code sideways, so a block visibly jumps out
-- of alignment with the rest of the file the moment you comment on it.
--
-- Override any of these highlights to retheme.
vim.api.nvim_set_hl(0, "HerdrAskCommentSign", { default = true, link = "Special" })
vim.api.nvim_set_hl(0, "HerdrAskCommentText", { default = true, link = "Comment" })
-- Tint stays deliberately quiet -- the rail carries the colour.
vim.api.nvim_set_hl(0, "HerdrAskCommentLine", { default = true, link = "CursorLine" })

local decorations = {} -- comment id -> { bars, callout, bufnr }

-- span is { start_line = n, end_line = n, cols = { start_col, end_col }? }.
-- Columns are 0-indexed bytes and end-exclusive.
function M.add(bufnr, span, text)
	local id = next_id
	next_id = next_id + 1
	local has_cols = span.cols ~= nil
	local extmark
	if has_cols then
		-- Anchor to the exact selected columns so the span tracks edits, not the line.
		-- end_row here is the 0-indexed inclusive end line (not the exclusive-next-line
		-- form the whole-line branch uses), paired with a real end_col.
		extmark = vim.api.nvim_buf_set_extmark(bufnr, M.ns, span.start_line - 1, span.cols[1], {
			end_row = span.end_line - 1,
			end_col = span.cols[2],
			right_gravity = true,
			end_right_gravity = false,
		})
	else
		extmark = vim.api.nvim_buf_set_extmark(bufnr, M.ns, span.start_line - 1, 0, {
			end_row = span.end_line,
			end_col = 0,
			right_gravity = false,
			end_right_gravity = true,
		})
	end
	store[id] = { bufnr = bufnr, extmark = extmark, text = text, created_at = os.time(), has_cols = has_cols }
	return id
end

local function resolve(id)
	local e = store[id]
	if not e or not vim.api.nvim_buf_is_valid(e.bufnr) then
		return nil
	end
	local pos = vim.api.nvim_buf_get_extmark_by_id(e.bufnr, M.ns, e.extmark, { details = true })
	if not pos or #pos == 0 then
		return nil
	end
	local start_line = pos[1] + 1
	local cols, end_line
	if e.has_cols then
		-- A column span stores end_row as the 0-indexed inclusive end line and a
		-- real end_col; keep both so the snippet is the exact selected text.
		end_line = (pos[3] and pos[3].end_row or pos[1]) + 1
		cols = { pos[2], pos[3] and pos[3].end_col or pos[2] }
	else
		-- pos[3].end_row is 0-indexed and exclusive; numerically that equals the
		-- 1-indexed inclusive end line, so no conversion is needed here.
		end_line = pos[3] and pos[3].end_row or (pos[1] + 1)
	end
	if end_line < start_line then
		end_line = start_line
	end
	return {
		id = id,
		bufnr = e.bufnr,
		file = vim.api.nvim_buf_get_name(e.bufnr),
		start_line = start_line,
		end_line = end_line,
		cols = cols,
		text = e.text,
		created_at = e.created_at,
	}
end

function M.get(id)
	return resolve(id)
end

function M.list()
	local out = {}
	for id in pairs(store) do
		local c = resolve(id)
		if c then
			table.insert(out, c)
		end
	end
	table.sort(out, function(a, b)
		if a.file ~= b.file then
			return a.file < b.file
		end
		return a.start_line < b.start_line
	end)
	return out
end

function M.edit(id, new_text)
	if not store[id] then
		return false
	end
	store[id].text = new_text
	return true
end

function M.snippet(id)
	local c = resolve(id)
	if not c then
		return nil
	end
	if c.cols then
		-- Exact selected text across the span (partial first/last line included).
		return vim.api.nvim_buf_get_text(c.bufnr, c.start_line - 1, c.cols[1], c.end_line - 1, c.cols[2], {})
	end
	return vim.api.nvim_buf_get_lines(c.bufnr, c.start_line - 1, c.end_line, false)
end

-- The callout rendered ABOVE the first annotated line. Above, not below: a note
-- sitting under its block reads as a label for whatever code follows it.
-- The corner opens downward (╭─) into the rail beneath it.
local function callout_lines(text)
	return { { { "╭─ ", "HerdrAskCommentSign" }, { "💬 " .. text, "HerdrAskCommentText" } } }
end

function M.decorate(id)
	local c = M.get(id)
	if not c then
		return
	end
	local ns = M.ns
	-- 1. Rail + tint on every line of the block. ▌ (half block) fills the sign
	--    cell solidly, so the rail reads as one continuous stripe down the block
	--    instead of a dotted column of glyphs.
	local bars = {}
	for line = c.start_line, c.end_line do
		bars[#bars + 1] = vim.api.nvim_buf_set_extmark(c.bufnr, ns, line - 1, 0, {
			sign_text = "▌",
			sign_hl_group = "HerdrAskCommentSign",
			line_hl_group = "HerdrAskCommentLine",
			right_gravity = false,
		})
	end

	-- 2. Callout above the first line, opening into the rail below it.
	local callout = vim.api.nvim_buf_set_extmark(c.bufnr, ns, c.start_line - 1, 0, {
		virt_lines = callout_lines(c.text),
		virt_lines_above = true,
	})
	decorations[id] = { bars = bars, callout = callout, bufnr = c.bufnr }
end

function M.undecorate(id)
	local marks = decorations[id]
	if marks and vim.api.nvim_buf_is_valid(marks.bufnr) then
		for _, bar in ipairs(marks.bars) do
			vim.api.nvim_buf_del_extmark(marks.bufnr, M.ns, bar)
		end
		vim.api.nvim_buf_del_extmark(marks.bufnr, M.ns, marks.callout)
	end
	decorations[id] = nil
end

function M.delete(id)
	local e = store[id]
	if not e then
		return false
	end
	M.undecorate(id)
	if vim.api.nvim_buf_is_valid(e.bufnr) then
		vim.api.nvim_buf_del_extmark(e.bufnr, M.ns, e.extmark)
	end
	store[id] = nil
	return true
end

function M.clear()
	for id in pairs(store) do
		M.delete(id)
	end
end

function M.count()
	return #M.list()
end

-- The one spelling of a location, shared by comments and references: the path
-- shortened against `cwd`, and a single line collapsed to `path:12`.
function M.location(item, cwd)
	local path = context.shorten(item.file, cwd)
	if item.start_line == item.end_line then
		if item.cols then
			-- Single-line sub-span: 1-indexed inclusive byte columns (path:12:5-20).
			return string.format("%s:%d:%d-%d", path, item.start_line, item.cols[1] + 1, item.cols[2])
		end
		return string.format("%s:%d", path, item.start_line)
	end
	return string.format("%s:%d-%d", path, item.start_line, item.end_line)
end

function M.format(items, opts)
	opts = opts or {}
	local header = "Code review comments from my editor"
	if opts.header_context then
		header = header .. " (" .. opts.header_context .. ")"
	end
	local lines = { header .. ":", "" }
	for i, item in ipairs(items) do
		local c = item.comment
		table.insert(lines, string.format("%d. %s", i, M.location(c, opts.cwd)))
		for j = 1, math.min(3, #(item.snippet or {})) do
			table.insert(lines, "   > " .. item.snippet[j])
		end
		table.insert(lines, "   Comment: " .. c.text)
		table.insert(lines, "")
	end
	table.insert(lines, "Please address each comment. Reply with what you changed per item.")
	return table.concat(lines, "\n")
end

-- A bare file:line citation for dropping into a half-typed message: no header,
-- no code, no git context. Ends with a space so the sentence carries on where
-- the reference stops.
function M.format_ref(item, opts)
	opts = opts or {}
	return M.location(item, opts.cwd) .. " "
end

return M
