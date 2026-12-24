-- Headless unit tests: nvim -l tests/comments.lua   (from the plugin root)
-- Pure unit coverage of the comment store, extmark anchoring, decoration and
-- prompt/location formatting; no herdr CLI calls.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local comments = require("herdr-ask.comments")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

local function marks(buf)
	return #vim.api.nvim_buf_get_extmarks(buf, comments.ns, 0, -1, {})
end

-- Buffers with names chosen so list() sorting (by file, then line) is visible.
local bufA = vim.api.nvim_create_buf(true, true)
vim.api.nvim_buf_set_name(bufA, "/tmp/herdr-ask-comments-a.lua")
vim.api.nvim_buf_set_lines(bufA, 0, -1, false, { "alpha", "bravo", "charlie", "delta", "echo" })

local bufB = vim.api.nvim_create_buf(true, true)
vim.api.nvim_buf_set_name(bufB, "/tmp/herdr-ask-comments-b.lua")
vim.api.nvim_buf_set_lines(bufB, 0, -1, false, { "local abcd = efgh", "second line", "third" })

-- whole-line comment: lines 2-3 of bufA
local idA1 = comments.add(bufA, { start_line = 2, end_line = 3 }, "tighten this")
local c = comments.get(idA1)
check(
	"whole-line add span",
	c and c.start_line == 2 and c.end_line == 3 and c.cols == nil and c.file == "/tmp/herdr-ask-comments-a.lua",
	vim.inspect(c)
)
local s = comments.snippet(idA1)
check("whole-line snippet", s and #s == 2 and s[1] == "bravo" and s[2] == "charlie", vim.inspect(s))

-- extmark tracks an edit above the block: inserting a line at the top shifts
-- start_line 2->3 and end_line 3->4, while the snippet still names the lines.
vim.api.nvim_buf_set_lines(bufA, 0, 0, false, { "zero" })
c = comments.get(idA1)
check("whole-line tracks inserted line", c and c.start_line == 3 and c.end_line == 4, vim.inspect(c))
s = comments.snippet(idA1)
check("whole-line snippet after edit", s and #s == 2 and s[1] == "bravo" and s[2] == "charlie", vim.inspect(s))

-- col-anchored single-line span: bytes [6,10) of "local abcd = efgh" == "abcd"
local idB1 = comments.add(bufB, { start_line = 1, end_line = 1, cols = { 6, 10 } }, "rename this")
c = comments.get(idB1)
check(
	"col span add",
	c and c.start_line == 1 and c.end_line == 1 and c.cols and c.cols[1] == 6 and c.cols[2] == 10,
	vim.inspect(c)
)
s = comments.snippet(idB1)
check("col span snippet exact substring", s and #s == 1 and s[1] == "abcd", vim.inspect(s))

-- right_gravity: inserting text before the span on the same line moves both
-- columns right by the inserted length, keeping the same selected characters.
vim.api.nvim_buf_set_text(bufB, 0, 0, 0, 0, { "XX" })
c = comments.get(idB1)
check("col span shifts on insert before", c and c.cols and c.cols[1] == 8 and c.cols[2] == 12, vim.inspect(c))
s = comments.snippet(idB1)
check("col span snippet stable after insert", s and #s == 1 and s[1] == "abcd", vim.inspect(s))
-- end_right_gravity=false: text inserted exactly at the end column stays
-- outside the span; right_gravity=true at the start likewise does not grow it.
vim.api.nvim_buf_set_text(bufB, 0, 12, 0, 12, { "ZZ" })
c = comments.get(idB1)
s = comments.snippet(idB1)
check(
	"col span boundaries do not absorb inserts at edges",
	c and c.cols and c.cols[1] == 8 and c.cols[2] == 12 and s and s[1] == "abcd",
	vim.inspect(c) .. " " .. vim.inspect(s)
)

-- edit
check("edit returns true", comments.edit(idA1, "reworded") == true)
check("edit changes text", comments.get(idA1).text == "reworded", comments.get(idA1).text)
check("edit unknown id false", comments.edit(999999, "x") == false)

-- add two more comments to exercise list ordering and delete
local idA0 = comments.add(bufA, { start_line = 2, end_line = 2 }, "opening note")
local idA2 = comments.add(bufA, { start_line = 6, end_line = 6 }, "last line note")
local idB2 = comments.add(bufB, { start_line = 3, end_line = 3 }, "bufB third line")

local list = comments.list()
check("list count across buffers", #list == 5, #list)
check(
	"list sorted by file then line",
	list[1].id == idA0
		and list[2].id == idA1
		and list[3].id == idA2
		and list[4].id == idB1
		and list[5].id == idB2
		and list[1].start_line == 2
		and list[2].start_line == 3
		and list[3].start_line == 6,
	vim.inspect(vim.tbl_map(function(x)
		return { id = x.id, file = x.file, line = x.start_line }
	end, list))
)
check("count matches list", comments.count() == #list and comments.count() == 5, comments.count())

-- delete removes the store entry and its extmark
local beforeB = marks(bufB)
check("delete returns true", comments.delete(idB2) == true)
check("delete returns false twice", comments.delete(idB2) == false)
check("delete removes store entry", comments.get(idB2) == nil)
check("delete removes extmark", marks(bufB) == beforeB - 1, tostring(marks(bufB)) .. " vs " .. tostring(beforeB))
list = comments.list()
check("list after delete", #list == 4 and list[4].id == idB1, #list)
check("count after delete", comments.count() == 4, comments.count())

-- decorate / undecorate: rail per line + callout above the first line
local bufC = vim.api.nvim_create_buf(true, true)
vim.api.nvim_buf_set_name(bufC, "/tmp/herdr-ask-comments-c.lua")
vim.api.nvim_buf_set_lines(bufC, 0, -1, false, { "c one", "c two", "c three" })
local idC = comments.add(bufC, { start_line = 1, end_line = 2 }, "decorated note")
check("decorate baseline extmark", marks(bufC) == 1, marks(bufC))
comments.decorate(idC)
check("decorate adds rail + callout", marks(bufC) == 4, marks(bufC)) -- 1 base + 2 bars + 1 callout
comments.undecorate(idC)
check("undecorate removes rail + callout", marks(bufC) == 1, marks(bufC))
comments.decorate(idC)
check("redecorate adds rail + callout", marks(bufC) == 4, marks(bufC))
-- deleting a decorated comment must clean up its decoration too
check("delete decorated returns true", comments.delete(idC) == true)
check("delete decorated cleans up all extmarks", marks(bufC) == 0, marks(bufC))
check("delete decorated store entry gone", comments.get(idC) == nil)

-- clear empties store and removes remaining extmarks
comments.clear()
check("clear empties list", #comments.list() == 0, #comments.list())
check("clear count zero", comments.count() == 0, comments.count())
check("clear removes bufA extmarks", marks(bufA) == 0, marks(bufA))
check("clear removes bufB extmarks", marks(bufB) == 0, marks(bufB))

-- format: numbered items, at most 3 snippet lines, header context, footer
local item1 = {
	comment = { file = "/a/b/f.lua", start_line = 12, end_line = 12, text = "first note" },
	snippet = { "s1", "s2", "s3", "s4", "s5" },
}
local item2 = {
	comment = { file = "/a/b/g.lua", start_line = 3, end_line = 4, text = "second note" },
	snippet = { "t1" },
}
local out = comments.format({ item1, item2 }, { cwd = "/a/b", header_context = "repo @ main" })
local lines = vim.split(out, "\n", { plain = true })
check(
	"format header with context",
	lines[1] == "Code review comments from my editor (repo @ main):",
	lines[1]
)
local numbered = 0
local snippet_lines = 0
local comment_lines = 0
for _, l in ipairs(lines) do
	if l:match("^%d+%. ") then
		numbered = numbered + 1
	end
	if l:sub(1, 5) == "   > " then
		snippet_lines = snippet_lines + 1
	end
	if l:sub(1, 12) == "   Comment: " then
		comment_lines = comment_lines + 1
	end
end
check(
	"format numbering",
	numbered == 2 and lines[3] == "1. f.lua:12" and lines[9] == "2. g.lua:3-4",
	vim.inspect(lines)
)
-- item1 has 5 snippet lines but only the first 3 are emitted; item2 adds 1
check("format caps snippet at 3 lines", snippet_lines == 4, snippet_lines)
check(
	"format snippets truncated",
	lines[4] == "   > s1" and lines[5] == "   > s2" and lines[6] == "   > s3" and lines[7] == "   Comment: first note",
	vim.inspect(lines)
)
check("format does not leak 4th snippet line", out:find("s4", 1, true) == nil and out:find("s5", 1, true) == nil)
check("format comment lines", comment_lines == 2 and lines[11] == "   Comment: second note", vim.inspect(lines))
check(
	"format trailing instruction",
	lines[#lines] == "Please address each comment. Reply with what you changed per item.",
	lines[#lines]
)
local out_plain = comments.format({}, {})
check(
	"format header without context",
	vim.split(out_plain, "\n", { plain = true })[1] == "Code review comments from my editor:"
)

-- location: shortened inside cwd, absolute outside; 1-indexed inclusive cols
check(
	"location single line",
	comments.location({ file = "/a/b/f.lua", start_line = 12, end_line = 12 }, "/a/b") == "f.lua:12"
)
check(
	"location single line cols",
	comments.location({ file = "/a/b/f.lua", start_line = 12, end_line = 12, cols = { 4, 9 } }, "/a/b")
		== "f.lua:12:5-9"
)
check(
	"location multiline",
	comments.location({ file = "/a/b/f.lua", start_line = 12, end_line = 14 }, "/a/b") == "f.lua:12-14"
)
check(
	"location outside cwd absolute",
	comments.location({ file = "/x/f.lua", start_line = 12, end_line = 12 }, "/a/b") == "/x/f.lua:12"
)

-- format_ref: bare location plus one trailing space
local ref = comments.format_ref({ file = "/a/b/f.lua", start_line = 12, end_line = 12 }, { cwd = "/a/b" })
check("format_ref ends with space", ref == "f.lua:12 " and ref:sub(-1) == " ", vim.inspect(ref))
local ref_out = comments.format_ref({ file = "/x/f.lua", start_line = 12, end_line = 14 }, { cwd = "/a/b" })
check("format_ref outside cwd", ref_out == "/x/f.lua:12-14 ", vim.inspect(ref_out))

-- clean up scratch buffers
for _, b in ipairs({ bufA, bufB, bufC }) do
	if vim.api.nvim_buf_is_valid(b) then
		vim.api.nvim_buf_delete(b, { force = true })
	end
end

print(failures == 0 and "ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end
