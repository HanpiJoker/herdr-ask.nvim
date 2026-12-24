-- Headless unit tests: nvim -l tests/diagnostics.lua   (from the plugin root)
-- Diagnostics follow avante.nvim's design: fully-contained-in-range filter,
-- fields content/start_line/end_line/severity/source, no count cap. Pure unit.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local context = require("herdr-ask.context")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

local ns = vim.api.nvim_create_namespace("herdr-ask-diag-test")
local buf = vim.api.nvim_create_buf(true, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_name(buf, "/tmp/herdr-ask-diag-test.lua")
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "l1", "l2", "l3", "l4", "l5", "l6" })

-- capture carries the buffer number
local ctx = context.capture({ range = { 2, 3 } })
check("capture returns buf", ctx.buf == vim.api.nvim_get_current_buf(), vim.inspect(ctx))

-- range is lines 2-3. avante filter = fully contained:
--   line 2 error (source)            -> in
--   line 3 warning, multiline message -> in (newlines flattened)
--   line 6 information               -> out (outside range)
vim.diagnostic.set(ns, buf, {
	{ lnum = 1, col = 0, severity = 1, message = "bad", source = "lua-ls", code = "E1" },
	{ lnum = 2, col = 4, severity = 2, message = "multi\nline warn" },
	{ lnum = 5, col = 0, severity = 3, message = "outside range" },
})
local lines = context.diagnostics(ctx)
check("diagnostics count in range", #lines == 2, vim.inspect(lines))
check("diagnostics error with source (code dropped)", lines[1] == "line 2: ERROR: bad [lua-ls]", lines[1])
check("diagnostics WARNING + newline flattened", lines[2] == "line 3: WARNING: multi line warn", lines[2])
check("diagnostics outside range excluded", not table.concat(lines, "\n"):find("outside range", 1, true))

-- avante severity spellings and end_line rendering
vim.diagnostic.reset(ns, buf)
vim.diagnostic.set(ns, buf, {
	{ lnum = 1, col = 0, severity = 3, message = "info msg" },
	{ lnum = 1, col = 0, end_lnum = 2, severity = 4, message = "spans 2-3", source = "ts" },
})
local sev = context.diagnostics(ctx)
check("diagnostics INFORMATION spelling", sev[1] == "line 2: INFORMATION: info msg", sev[1])
check("diagnostics HINT + end_line range", sev[2] == "line 2-3: HINT: spans 2-3 [ts]", sev[2])

-- containment: a diagnostic that STARTS in range but ENDS past it is excluded
vim.diagnostic.reset(ns, buf)
vim.diagnostic.set(ns, buf, {
	{ lnum = 2, col = 0, end_lnum = 4, severity = 1, message = "overruns range" }, -- lines 3-5, range 2-3
	{ lnum = 1, col = 0, end_lnum = 2, severity = 1, message = "fits exactly" }, -- lines 2-3
})
local contain = context.diagnostics(ctx)
check("diagnostics overrunning end excluded", #contain == 1, vim.inspect(contain))
check("diagnostics exact-fit kept", contain[1] == "line 2-3: ERROR: fits exactly", contain[1])

-- source-only tag; no source -> no tag (avante carries source, not code)
vim.diagnostic.reset(ns, buf)
vim.diagnostic.set(ns, buf, {
	{ lnum = 1, col = 0, severity = 1, message = "src only", source = "lua-ls" },
	{ lnum = 2, col = 0, severity = 1, message = "code only", code = 42 },
})
local tags = context.diagnostics(ctx)
check("diagnostics source-only tag", tags[1] == "line 2: ERROR: src only [lua-ls]", tags[1])
check("diagnostics code not carried", tags[2] == "line 3: ERROR: code only", tags[2])

-- NO count cap (avante sends every contained diagnostic): 12 in range -> 12
vim.diagnostic.reset(ns, buf)
local many = {}
for i = 1, 12 do
	many[i] = { lnum = 1 + (i % 2), col = i, severity = 2, message = "d" .. i }
end
vim.diagnostic.set(ns, buf, many)
local all = context.diagnostics(ctx)
check("diagnostics uncapped (12 -> 12)", #all == 12, vim.inspect(all))
check("diagnostics no truncation marker", not table.concat(all, "\n"):find("more diagnostics", 1, true))

-- payload: diagnostics block sits before the git repo line, after the note
do
	local pctx = {
		path = "/a/b/c.lua",
		ft = "lua",
		l1 = 2,
		l2 = 3,
		text = { "l2", "l3" },
		modified = true,
		diagnostics = { "line 2: ERROR: bad [lua-ls]", "line 3: WARNING: multi line warn" },
	}
	local p = context.payload(pctx, "", "/a/b", { root_name = "b", branch = "main" })
	local di = p:find("diagnostics:\nline 2: ERROR:", 1, true)
	local notei = p:find("unsaved changes", 1, true)
	local repoi = p:find("repo: b @ main", 1, true)
	check("payload has diagnostics block", di ~= nil, p)
	check("payload diagnostics after note", notei ~= nil and di > notei, p)
	check("payload diagnostics before repo", repoi ~= nil and di < repoi, p)

	local plain = {
		path = "/a/b/c.lua",
		ft = "lua",
		l1 = 2,
		l2 = 3,
		text = { "l2", "l3" },
	}
	local p2 = context.payload(plain, "", "/a/b", { root_name = "b", branch = "main" })
	check("payload without diagnostics has no block", p2:find("diagnostics:", 1, true) == nil, p2)
	local p3 = context.payload(vim.tbl_extend("force", {}, plain, { diagnostics = {} }), "", "/a/b", nil)
	check("payload empty diagnostics has no block", p3:find("diagnostics:", 1, true) == nil, p3)
end

-- nil / invalid buffer and a buffer with no diagnostics -> {}
check("diagnostics nil buf -> empty", #context.diagnostics({ l1 = 1, l2 = 1 }) == 0)
check("diagnostics nil ctx -> empty", #context.diagnostics() == 0)

local clean = vim.api.nvim_create_buf(true, true)
vim.api.nvim_set_current_buf(clean)
vim.api.nvim_buf_set_lines(clean, 0, -1, false, { "a", "b", "c" })
local cctx = context.capture({ range = { 1, 3 } })
local empty = context.diagnostics(cctx)
check("diagnostics empty buffer -> {}", type(empty) == "table" and #empty == 0, vim.inspect(empty))

-- cleanup
vim.diagnostic.reset(ns, buf)
vim.diagnostic.reset(ns, clean)
vim.api.nvim_buf_delete(clean, { force = true })
vim.api.nvim_buf_delete(buf, { force = true })
check("diagnostics deleted buf -> empty", #context.diagnostics({ buf = buf, l1 = 1, l2 = 1 }) == 0)
vim.diagnostic.reset(ns)

print(failures == 0 and "ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end