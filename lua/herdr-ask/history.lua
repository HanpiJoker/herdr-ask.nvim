-- Prompt history: every non-empty question submitted through ask() is
-- recorded (newest first, deduped, capped) so a failed launch/send never
-- costs the typed text — :HerdrHistory / <leader>ah re-asks a past prompt
-- (prefilled, editable input), and <Up>/<Down> in the ask input cycles it.
-- Recording happens at submit time, BEFORE routing, so even a failed
-- agent start keeps the prompt.
local M = {}

-- Storage dir (overridable for tests), same convention as sessions.lua.
M.dir = vim.fn.stdpath("data") .. "/herdr-ask"
M.cap = 100

local function db_path()
	return M.dir .. "/history.json"
end

local function read_db()
	local ok, lines = pcall(vim.fn.readfile, db_path())
	if not ok or #lines == 0 then
		return {}
	end
	local ok2, db = pcall(vim.json.decode, table.concat(lines, "\n"))
	return ok2 and type(db) == "table" and db or {}
end

local function write_db(db)
	vim.fn.mkdir(M.dir, "p")
	vim.fn.writefile({ vim.json.encode(db) }, db_path())
end

-- Newest-first list of { text, kind, ts } entries.
function M.list()
	return read_db()
end

-- Record a submitted question. Empty/whitespace-only text is ignored; an
-- identical older entry is moved to the front instead of duplicated.
function M.add(text, kind)
	if type(text) ~= "string" or vim.trim(text) == "" then
		return
	end
	local db = read_db()
	for i, e in ipairs(db) do
		if e.text == text then
			table.remove(db, i)
			break
		end
	end
	table.insert(db, 1, { text = text, kind = kind, ts = os.time() })
	while #db > M.cap do
		table.remove(db)
	end
	write_db(db)
end

-- Plain text list (newest first) for the input float's <Up>/<Down> cycling.
function M.texts()
	return vim.tbl_map(function(e)
		return e.text
	end, read_db())
end

return M