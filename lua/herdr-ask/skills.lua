-- Agent slash-command and skill discovery: read the target agent's own files
-- (no templates of our own) so the ask input can complete `/name` commands and
-- `@skill-id` skills (opencode's manual invocation spelling).
--
-- Sources (deduped by insert; global dirs are scanned first so project entries
-- override global ones, and compat/legacy dirs before the agent's own dir):
--   opencode commands  .opencode/commands (legacy command/), ~/.config/opencode/...
--   opencode skills    .opencode/skills, ~/.config/opencode/skills, plus the
--                      compatibility dirs .claude/skills and .agents/skills
--   claude commands    .claude/commands (nested dirs become `team:review`)
--   claude skills      the same six skill dirs, invoked as `/skill-id`
--   codex prompts      ~/.codex/prompts/*.md
--   gemini commands    .gemini/commands/*.toml, ~/.gemini/commands/*.toml
-- Hidden entries and node_modules are skipped; scanning is depth-capped.
local context = require("herdr-ask.context")

local M = {}

local uv = vim.uv or vim.loop
local MAX_DEPTH = 6
local MAX_FRONTMATTER_LINES = 40

local function join(dir, name)
	if not dir or dir == "" then
		return nil
	end
	if dir:sub(-1) == "/" then
		return dir .. name
	end
	return dir .. "/" .. name
end

-- Recursively scan `dir` for files ending in `ext`. Hidden entries and
-- node_modules are skipped; absent dirs yield an empty list. Returns
-- { { rel, path }, ... } with rel using "/" separators.
local function scan(dir, ext, recursive)
	local out = {}
	local function walk(abs, rel, depth)
		local handle = uv.fs_scandir(abs)
		if not handle then
			return
		end
		while true do
			local name, typ = uv.fs_scandir_next(handle)
			if not name then
				break
			end
			if name:sub(1, 1) ~= "." and name ~= "node_modules" then
				local child_abs = join(abs, name)
				if not typ then
					local st = uv.fs_stat(child_abs)
					typ = st and st.type or nil
				end
				local child_rel = rel == "" and name or (rel .. "/" .. name)
				if typ == "directory" then
					if recursive and depth < MAX_DEPTH then
						walk(child_abs, child_rel, depth + 1)
					end
				elseif typ == "file" and name:sub(-#ext) == ext then
					out[#out + 1] = { rel = child_rel, path = child_abs }
				end
			end
		end
	end
	if dir then
		walk(dir, "", 0)
	end
	return out
end

local function strip_quotes(s)
	local n = #s
	if n >= 2 then
		local first, last = s:sub(1, 1), s:sub(n, n)
		if (first == '"' and last == '"') or (first == "'" and last == "'") then
			return s:sub(2, n - 1)
		end
	end
	return s
end

-- `description:` from a leading YAML frontmatter block (first --- to next ---).
-- nil when absent. Only the first lines are read: frontmatter sits at the top.
local function frontmatter_desc(path)
	local ok, lines = pcall(vim.fn.readfile, path, "", MAX_FRONTMATTER_LINES)
	if not ok or type(lines) ~= "table" or lines[1] ~= "---" then
		return nil
	end
	for i = 2, #lines do
		local line = lines[i]
		if line == "---" then
			return nil -- frontmatter closed without a description
		end
		local val = line:match("^description:%s*(.-)%s*$")
		if val then
			val = strip_quotes(val)
			return val ~= "" and val or nil
		end
	end
	return nil
end

-- `description = "..."` line in a TOML command file.
local function toml_desc(path)
	local ok, lines = pcall(vim.fn.readfile, path, "", MAX_FRONTMATTER_LINES)
	if not ok or type(lines) ~= "table" then
		return nil
	end
	for _, line in ipairs(lines) do
		local val = line:match("^%s*description%s*=%s*(.-)%s*$")
		if val then
			val = strip_quotes(val)
			return val ~= "" and val or nil
		end
	end
	return nil
end

-- Project root for a file: its git root, else the file's own directory.
local function root_of(path)
	local dir = (path and path ~= "") and vim.fs.dirname(path) or uv.cwd()
	if not dir or dir == "" then
		dir = uv.cwd()
	end
	return context.git_root(dir) or dir
end

local function list_commands(map, dir, sep)
	for _, f in ipairs(scan(dir, ".md", true)) do
		local stem = f.rel:sub(1, -4) -- drop ".md"
		local name = sep and stem:gsub("/", sep) or stem
		map["/" .. name .. " "] = {
			name = name,
			insert = "/" .. name .. " ",
			desc = frontmatter_desc(f.path),
			source = "command",
		}
	end
end

-- Skills: root-level *.md (id = basename) or nested SKILL.md (id = immediate
-- parent directory name). `prefix` is "@" for opencode, "/" for claude.
local function list_skills(map, dir, prefix)
	for _, f in ipairs(scan(dir, ".md", true)) do
		local base = vim.fs.basename(f.rel)
		local id
		if f.rel:find("/", 1, true) then
			if base == "SKILL.md" then
				id = vim.fs.basename(vim.fs.dirname(f.rel))
			end
		else
			id = base:sub(1, -4)
		end
		if id and id ~= "" then
			map[prefix .. id .. " "] = {
				name = id,
				insert = prefix .. id .. " ",
				desc = frontmatter_desc(f.path),
				source = "skill",
			}
		end
	end
end

-- Shared skill dirs (project and global). Compatibility dirs first so the
-- agent's own dir wins on an id collision; globals are scanned before
-- projects in every builder so project entries overwrite global ones.
local GLOBAL_SKILLS = { ".claude/skills", ".agents/skills", ".config/opencode/skills" }
local PROJECT_SKILLS = { ".claude/skills", ".agents/skills", ".opencode/skills" }

local function add_skill_dirs(map, home, root, prefix)
	for _, sub in ipairs(GLOBAL_SKILLS) do
		list_skills(map, join(home, sub), prefix)
	end
	for _, sub in ipairs(PROJECT_SKILLS) do
		list_skills(map, join(root, sub), prefix)
	end
end

local builders = {}

function builders.opencode(map, root, home)
	-- legacy singular "command" first so "commands" wins within a scope
	for _, sub in ipairs({ ".config/opencode/command", ".config/opencode/commands" }) do
		list_commands(map, join(home, sub), nil)
	end
	for _, sub in ipairs({ ".opencode/command", ".opencode/commands" }) do
		list_commands(map, join(root, sub), nil)
	end
	add_skill_dirs(map, home, root, "@")
end

function builders.claude(map, root, home)
	list_commands(map, join(home, ".claude/commands"), ":")
	list_commands(map, join(root, ".claude/commands"), ":")
	add_skill_dirs(map, home, root, "/")
end

function builders.codex(map, root, home)
	for _, f in ipairs(scan(join(home, ".codex/prompts"), ".md", false)) do
		local name = vim.fs.basename(f.rel):sub(1, -4)
		map["/" .. name .. " "] = {
			name = name,
			insert = "/" .. name .. " ",
			desc = frontmatter_desc(f.path),
			source = "command",
		}
	end
end

function builders.gemini(map, root, home)
	for _, dir in ipairs({ join(home, ".gemini/commands"), join(root, ".gemini/commands") }) do
		for _, f in ipairs(scan(dir, ".toml", false)) do
			local name = vim.fs.basename(f.rel):sub(1, -6) -- drop ".toml"
			map["/" .. name .. " "] = {
				name = name,
				insert = "/" .. name .. " ",
				desc = toml_desc(f.path),
				source = "command",
			}
		end
	end
end

-- List the agent's commands and skills for the project containing `path`.
-- Returns { { name, insert, desc, source = "command"|"skill" }, ... } sorted
-- by insert and deduped by insert (project overrides global). `home` overrides
-- vim.env.HOME (tests).
function M.list(kind, path, home)
	local build = builders[kind]
	if not build then
		return {}
	end
	home = home or vim.env.HOME or ""
	local map = {}
	build(map, root_of(path), home)
	local out = vim.tbl_values(map)
	table.sort(out, function(a, b)
		return a.insert < b.insert
	end)
	return out
end

-- Completion closure for vim.ui.input: computes the list once, then offers
-- the inserts matching an arglead that starts with "/" (commands) or "@"
-- (opencode skills); anything else completes nothing.
function M.complete(kind, path, home)
	local items = M.list(kind, path, home)
	return function(arglead, _cmdline, _cursorpos)
		local lead = arglead or ""
		local first = lead:sub(1, 1)
		if first ~= "/" and first ~= "@" then
			return {}
		end
		local out = {}
		for _, it in ipairs(items) do
			if vim.startswith(it.insert, lead) then
				out[#out + 1] = it.insert
			end
		end
		return out
	end
end

return M
