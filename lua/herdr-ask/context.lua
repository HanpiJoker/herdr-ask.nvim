-- Editor context: selection capture (herdr-nvim semantics: charwise spans keep
-- exact byte columns, linewise/blockwise collapse to whole lines), file:line
-- references shortened against the agent's cwd, payload assembly with git
-- context.
local M = {}

local function line_text(lnum)
	return vim.api.nvim_buf_get_lines(0, lnum - 1, lnum, false)[1] or ""
end

-- getregionpos gives 1-indexed byte columns, 0 for a position past line end.
-- Convert to 0-indexed bytes.
local function regionpos_byte(line, col)
	return col == 0 and #line_text(line) or col - 1
end

-- 0-indexed exclusive byte column just past the character at 0-indexed `col`
-- (keeps a multibyte last character whole).
local function end_exclusive(line, col)
	local text = line_text(line)
	return math.min(col + #vim.fn.strpart(text, col, 1, true), #text)
end

-- Last visual selection as { l1, l2, cols? = {c1, c2}, mode, exclusive? }.
-- cols are 0-indexed bytes, end exclusive; present only for charwise spans
-- that do not collapse to a whole single line. `mode` overrides visualmode()
-- (tests).
function M.visual_span(mode)
	mode = mode or vim.fn.visualmode()
	local opts = { type = mode }
	if mode == "v" and vim.o.selection == "exclusive" then
		local cursor = vim.api.nvim_win_get_cursor(0)
		local m = vim.api.nvim_buf_get_mark(0, "<")
		-- Backwards exclusive selections keep the start character.
		opts.exclusive = not (cursor[1] == m[1] and cursor[2] == m[2])
	end
	local ok, pos = pcall(vim.fn.getregionpos, vim.fn.getpos("'<"), vim.fn.getpos("'>"), opts)
	if not ok or #pos == 0 then
		return nil
	end
	local first, last = pos[1], pos[#pos]
	local span = { l1 = first[1][2], l2 = last[2][2], mode = mode, exclusive = opts.exclusive }
	-- herdr-nvim semantics: columns only describe a single-line span; a
	-- multiline charwise selection collapses to whole lines (file:l1-l2).
	if mode == "v" and span.l1 == span.l2 then
		local c1 = regionpos_byte(span.l1, first[1][3])
		local c2 = end_exclusive(span.l2, regionpos_byte(span.l2, last[2][3]))
		local whole = c2 <= c1 or (c1 == 0 and c2 >= #line_text(span.l1))
		if not whole then
			span.cols = { c1, c2 }
		end
	end
	return span
end

-- True while Visual (or Select) mode is active. Lua-callback mappings in
-- x-mode run before Visual mode ends, so '< / '> are not committed yet.
function M.visual_active()
	local m = vim.fn.mode()
	return m == "v" or m == "V" or m == "\22" or m == "s" or m == "S" or m == "\19"
end

-- End Visual mode now. This commits the selection to the '< / '> marks (read
-- by visual_span) and restores Normal-mode keys for the prompt and the
-- preview float. ":normal!" is not usable here: from inside a <Cmd> callback
-- it leaks the pending typeahead into the buffer. Flags "nx": execute
-- immediately without remapping (a user's Visual-mode <Esc> mapping must not
-- swallow the exit). Note: "x" also drains pending typeahead as Normal-mode
-- keys — the least-bad option given the :normal! leak.
function M.exit_visual()
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
end

-- Capture context from the current buffer.
-- opts.range = {l1, l2} (command range) | opts.visual = true (last visual) |
-- nothing (current line).
-- Returns { path, ft, modified, l1, l2, cols?, text, buf } or nil, err.
function M.capture(opts)
	opts = opts or {}
	local buf = vim.api.nvim_get_current_buf()
	local path = vim.api.nvim_buf_get_name(buf)
	local l1, l2, cols, text
	if opts.range then
		l1, l2 = opts.range[1], opts.range[2]
		text = vim.api.nvim_buf_get_lines(buf, l1 - 1, l2, false)
	elseif opts.visual then
		local span = M.visual_span()
		if not span then
			return nil, "no visual selection"
		end
		l1, l2, cols = span.l1, span.l2, span.cols
		if cols then
			text = vim.fn.getregion(vim.fn.getpos("'<"), vim.fn.getpos("'>"), {
				type = "v",
				exclusive = span.exclusive,
			})
		else
			text = vim.api.nvim_buf_get_lines(buf, l1 - 1, l2, false)
		end
	else
		l1 = vim.fn.line(".")
		l2 = l1
		text = vim.api.nvim_buf_get_lines(buf, l1 - 1, l1, false)
	end
	return {
		path = path,
		ft = vim.bo[buf].filetype,
		modified = vim.bo[buf].modified,
		l1 = l1,
		l2 = l2,
		cols = cols,
		text = text,
		buf = buf,
	}
end

-- Diagnostics FULLY CONTAINED in the captured line range, following
-- avante.nvim's design (utils/lsp.lua get_current_selection_diagnostics):
-- start_line >= range start AND end_line <= range end; every contained
-- diagnostic is sent (no count cap). Each line carries avante's fields —
-- content, start_line, end_line, severity, source — as
-- "line N[-M]: SEV: content [source]", with avante's severity spellings
-- ERROR/WARNING/INFORMATION/HINT. Sorted by position.
function M.diagnostics(ctx)
	if not ctx or ctx.buf == nil or not vim.api.nvim_buf_is_valid(ctx.buf) then
		return {}
	end
	if not ctx.l1 or not ctx.l2 then
		return {}
	end
	local picked = {}
	for i, d in ipairs(vim.diagnostic.get(ctx.buf)) do
		local start_line = d.lnum + 1
		local end_line = (d.end_lnum or d.lnum) + 1
		if start_line >= ctx.l1 and end_line <= ctx.l2 then
			picked[#picked + 1] = { d = d, i = i, end_line = end_line }
		end
	end
	-- Tie-break equal positions on the original order so the output is stable.
	table.sort(picked, function(a, b)
		if a.d.lnum ~= b.d.lnum then
			return a.d.lnum < b.d.lnum
		end
		if (a.d.col or 0) ~= (b.d.col or 0) then
			return (a.d.col or 0) < (b.d.col or 0)
		end
		return a.i < b.i
	end)
	local names = { "ERROR", "WARNING", "INFORMATION", "HINT" }
	local out = {}
	for _, item in ipairs(picked) do
		local d = item.d
		local sev = names[d.severity] or "INFORMATION"
		local msg = vim.trim((d.message or ""):gsub("[\r\n]+", " "))
		local tag = d.source and (" [" .. d.source .. "]") or ""
		local loc = ("line %d"):format(d.lnum + 1)
		if item.end_line > d.lnum + 1 then
			loc = ("line %d-%d"):format(d.lnum + 1, item.end_line)
		end
		out[#out + 1] = string.format("%s: %s: %s%s", loc, sev, msg, tag)
	end
	return out
end

-- Path relative to base when it stays inside base, else absolute.
function M.shorten(path, base)
	if not base or base == "" then
		return path
	end
	local ok, rel = pcall(vim.fs.relpath, base, path)
	if ok and rel and rel ~= "" and not rel:match("^%.%.") then
		return rel
	end
	return path
end

-- Git root of a directory (sync; local and fast). nil outside a repo.
-- Cached per directory: roots don't move mid-session, and routing calls this
-- once per candidate agent. Only definitive results are memoized — a timeout
-- (code 124) may be a slow repo, not an absent one.
local root_cache = {}
function M.git_root(dir)
	local c = root_cache[dir]
	if c ~= nil then
		return c or nil
	end
	local ok, r = pcall(function()
		return vim.system({ "git", "-C", dir, "rev-parse", "--show-toplevel" }, { text = true }):wait(2000)
	end)
	if ok and r.code == 0 then
		local root = vim.trim(r.stdout)
		root_cache[dir] = root
		return root
	end
	if ok and r.code == 128 then
		root_cache[dir] = false -- definitive "not a repository" (locale-independent)
	end
	return nil
end

local function within(path, dir)
	return path == dir or path:sub(1, #dir + 1) == dir .. "/"
end

-- Does an agent at `cwd` share the current file's project?
-- The file lives inside the agent's cwd (cheap string check, no subprocess),
-- or both share a git root (covers repo subdirectories). A foreign cwd means a
-- different session context: targeting it would mix topics and misplace
-- references.
function M.project_match(path, root, cwd)
	if not cwd or cwd == "" then
		return false
	end
	if within(path, cwd) then
		return true
	end
	return root ~= nil and M.git_root(cwd) == root
end

-- Git root/branch for a file. nil outside a repo. Root and branch are queried
-- separately on purpose: a combined `rev-parse --show-toplevel --abbrev-ref
-- HEAD` fails in a repo with no commits, where root-only still succeeds.
function M.git_info(path)
	local dir = vim.fs.dirname(path)
	local root = M.git_root(dir)
	if not root then
		return nil
	end
	local ok, r = pcall(function()
		return vim.system({ "git", "-C", dir, "rev-parse", "--abbrev-ref", "HEAD" }, { text = true }):wait(2000)
	end)
	return {
		root = root,
		root_name = vim.fs.basename(root),
		branch = ok and r.code == 0 and vim.trim(r.stdout) or "?",
	}
end

-- Working directory for a new agent pane. `git` may carry a precomputed
-- git_info to avoid recomputation.
function M.launch_cwd(path, policy, git)
	if policy == "file_dir" then
		return vim.fs.dirname(path)
	end
	if policy == "cwd" then
		return vim.uv.cwd()
	end
	local info = git or M.git_info(path)
	return info and info.root or vim.fs.dirname(path)
end

-- Assemble the prompt payload. Returns payload, loc (the reference string).
function M.payload(ctx, message, agent_cwd, git)
	local ref = M.shorten(ctx.path, agent_cwd)
	local loc
	if ctx.cols and ctx.l1 == ctx.l2 then
		loc = string.format("%s:%d:%d-%d", ref, ctx.l1, ctx.cols[1] + 1, ctx.cols[2])
	elseif ctx.l1 == ctx.l2 then
		loc = string.format("%s:%d", ref, ctx.l1)
	else
		loc = string.format("%s:%d-%d", ref, ctx.l1, ctx.l2)
	end
	local parts = {}
	if message and vim.trim(message) ~= "" then
		parts[#parts + 1] = vim.trim(message)
	end
	parts[#parts + 1] = loc
	parts[#parts + 1] = "```" .. (ctx.ft or "") .. "\n" .. table.concat(ctx.text, "\n") .. "\n```"
	if ctx.modified then
		parts[#parts + 1] = "note: buffer has unsaved changes; the snippet above is from the editor"
	end
	if type(ctx.diagnostics) == "table" and #ctx.diagnostics > 0 then
		parts[#parts + 1] = "diagnostics:\n" .. table.concat(ctx.diagnostics, "\n")
	end
	if git then
		parts[#parts + 1] = string.format("repo: %s @ %s", git.root_name, git.branch)
	end
	return table.concat(parts, "\n\n"), loc
end

return M