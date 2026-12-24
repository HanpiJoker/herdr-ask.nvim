-- Headless unit tests: nvim -l tests/skills.lua   (from the plugin root)
-- Covers agent command/skill discovery (pure filesystem reads, no CLI).
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local skills = require("herdr-ask.skills")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

local function write(path, lines)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
end

local function by_insert(items, insert)
	for _, it in ipairs(items) do
		if it.insert == insert then
			return it
		end
	end
end

local function inserts(items)
	local out = {}
	for _, it in ipairs(items) do
		out[#out + 1] = it.insert
	end
	return out
end

local proj = vim.fn.tempname()
local home = vim.fn.tempname()
vim.fn.mkdir(proj, "p")
vim.fn.mkdir(home, "p")
local main = proj .. "/main.lua"

-- opencode fixtures ---------------------------------------------------------
write(proj .. "/.opencode/commands/review.md", {
	"---",
	'description: "Project code review"',
	"---",
	"",
	"Review the diff.",
})
write(proj .. "/.opencode/commands/team/audit.md", {
	"---",
	"description: Team audit",
	"---",
	"audit body",
})
write(proj .. "/.opencode/command/legacy.md", {
	"---",
	"description: Legacy command",
	"---",
	"legacy body",
})
write(proj .. "/.opencode/commands/.hidden.md", { "hidden" })
write(proj .. "/.opencode/commands/node_modules/tool.md", { "tool" })
write(home .. "/.config/opencode/commands/globalcmd.md", {
	"---",
	"description: 'Single quoted global'",
	"---",
	"global",
})
write(home .. "/.config/opencode/command/oldglobal.md", { "old global" })
write(home .. "/.config/opencode/commands/review.md", {
	"---",
	"description: Global review",
	"---",
	"global review",
})
write(proj .. "/.opencode/skills/git-release/SKILL.md", {
	"---",
	"description: Release helper",
	"---",
	"# git-release",
})
write(proj .. "/.opencode/skills/quick.md", { "# quick skill" })
write(proj .. "/.opencode/skills/.secret.md", { "# hidden skill" })
write(proj .. "/.opencode/skills/.hidden/SKILL.md", { "# hidden dir skill" })
write(proj .. "/.opencode/skills/node_modules/pkg/SKILL.md", { "# pkg" })
write(proj .. "/.claude/skills/compat/SKILL.md", {
	"---",
	"description: Compat skill",
	"---",
	"# compat",
})

local oc = skills.list("opencode", main, home)
check(
	"opencode insert list",
	vim.deep_equal(inserts(oc), {
		"/globalcmd ",
		"/legacy ",
		"/oldglobal ",
		"/review ",
		"/team/audit ",
		"@compat ",
		"@git-release ",
		"@quick ",
	}),
	vim.inspect(inserts(oc))
)

local sorted = true
for i = 2, #oc do
	if oc[i - 1].insert > oc[i].insert then
		sorted = false
	end
end
check("opencode sorted by insert", sorted)

local review = by_insert(oc, "/review ")
check(
	"opencode project command + frontmatter desc",
	review
		and review.name == "review"
		and review.insert == "/review "
		and review.desc == "Project code review"
		and review.source == "command",
	vim.inspect(review)
)
check(
	"opencode project overrides global review (no duplicate)",
	review ~= nil and review.desc == "Project code review" and #vim.tbl_filter(function(it)
		return it.insert == "/review "
	end, oc) == 1
)
local audit = by_insert(oc, "/team/audit ")
check(
	"opencode nested command name keeps slash",
	audit and audit.name == "team/audit" and audit.desc == "Team audit",
	vim.inspect(audit)
)
local legacy = by_insert(oc, "/legacy ")
check("opencode legacy command dir", legacy and legacy.name == "legacy" and legacy.desc == "Legacy command", vim.inspect(legacy))
local globalcmd = by_insert(oc, "/globalcmd ")
check(
	"opencode global command + single-quoted desc",
	globalcmd and globalcmd.name == "globalcmd" and globalcmd.desc == "Single quoted global",
	vim.inspect(globalcmd)
)
local oldglobal = by_insert(oc, "/oldglobal ")
check("opencode global legacy command dir", oldglobal and oldglobal.desc == nil, vim.inspect(oldglobal))

local skill = by_insert(oc, "@git-release ")
check(
	"opencode SKILL.md skill",
	skill
		and skill.name == "git-release"
		and skill.insert == "@git-release "
		and skill.desc == "Release helper"
		and skill.source == "skill",
	vim.inspect(skill)
)
local quick = by_insert(oc, "@quick ")
check("opencode root skill file", quick and quick.name == "quick" and quick.desc == nil and quick.source == "skill", vim.inspect(quick))
local compat = by_insert(oc, "@compat ")
check(
	"opencode compat .claude/skills discovered",
	compat and compat.name == "compat" and compat.desc == "Compat skill" and compat.source == "skill",
	vim.inspect(compat)
)
check(
	"opencode hidden entries skipped",
	by_insert(oc, "/.hidden ") == nil and by_insert(oc, "@.secret ") == nil and by_insert(oc, "@.hidden ") == nil
)
check("opencode node_modules skipped", by_insert(oc, "/node_modules/tool ") == nil and by_insert(oc, "@pkg ") == nil)

-- complete() ----------------------------------------------------------------
local complete = skills.complete("opencode", main, home)
check("complete /re -> review", vim.deep_equal(complete("/re", "", 0), { "/review " }), vim.inspect(complete("/re", "", 0)))
check(
	"complete @ -> only skill inserts",
	vim.deep_equal(complete("@", "", 0), { "@compat ", "@git-release ", "@quick " }),
	vim.inspect(complete("@", "", 0))
)
check("complete @qu -> quick", vim.deep_equal(complete("@qu", "", 0), { "@quick " }), vim.inspect(complete("@qu", "", 0)))
check("complete plain word -> empty", vim.deep_equal(complete("hello", "", 0), {}), vim.inspect(complete("hello", "", 0)))
check(
	"complete / -> all command inserts",
	vim.deep_equal(complete("/", "", 0), { "/globalcmd ", "/legacy ", "/oldglobal ", "/review ", "/team/audit " }),
	vim.inspect(complete("/", "", 0))
)

-- claude fixtures -----------------------------------------------------------
write(proj .. "/.claude/commands/team/review.md", {
	"---",
	"description: Claude team review",
	"---",
	"body",
})
local cl = skills.list("claude", main, home)
check(
	"claude insert list",
	vim.deep_equal(inserts(cl), { "/compat ", "/git-release ", "/quick ", "/team:review " }),
	vim.inspect(inserts(cl))
)
local team = by_insert(cl, "/team:review ")
check(
	"claude nested command uses colon separator",
	team
		and team.name == "team:review"
		and team.insert == "/team:review "
		and team.desc == "Claude team review"
		and team.source == "command",
	vim.inspect(team)
)
check("claude no slash-separated nested command", by_insert(cl, "/team/review ") == nil)
local cskill = by_insert(cl, "/git-release ")
check("claude skill uses slash insert", cskill and cskill.name == "git-release" and cskill.source == "skill", vim.inspect(cskill))

-- codex fixtures ------------------------------------------------------------
write(home .. "/.codex/prompts/fix.md", {
	"---",
	"description: Fix the bug",
	"---",
	"fix body",
})
write(home .. "/.codex/prompts/sub/nested.md", { "nested should be ignored" })
local cx = skills.list("codex", main, home)
check("codex prompt insert list", vim.deep_equal(inserts(cx), { "/fix " }), vim.inspect(inserts(cx)))
local fix = by_insert(cx, "/fix ")
check("codex prompt fields", fix and fix.name == "fix" and fix.desc == "Fix the bug" and fix.source == "command", vim.inspect(fix))

-- gemini fixtures -----------------------------------------------------------
write(proj .. "/.gemini/commands/run.toml", {
	'description = "Run the project"',
	'prompt = "go"',
})
write(home .. "/.gemini/commands/hello.toml", {
	"description = 'Hello global'",
})
local gm = skills.list("gemini", main, home)
check("gemini insert list", vim.deep_equal(inserts(gm), { "/hello ", "/run " }), vim.inspect(inserts(gm)))
local run = by_insert(gm, "/run ")
check(
	"gemini project command + description line",
	run and run.name == "run" and run.desc == "Run the project" and run.source == "command",
	vim.inspect(run)
)
local hello = by_insert(gm, "/hello ")
check("gemini global command desc", hello and hello.name == "hello" and hello.desc == "Hello global", vim.inspect(hello))

-- unknown kind and missing dirs ---------------------------------------------
check("unknown kind -> empty", #skills.list("aider", main, home) == 0, vim.inspect(skills.list("aider", main, home)))
local unknown_complete = skills.complete("aider", main, home)
check("unknown kind complete -> empty", #unknown_complete("/", "", 0) == 0)

local empty = vim.fn.tempname()
vim.fn.mkdir(empty, "p")
local missing_home = empty .. "/nohome"
for _, kind in ipairs({ "opencode", "claude", "codex", "gemini" }) do
	local got = skills.list(kind, empty .. "/file.lua", missing_home)
	check("missing dirs -> empty (" .. kind .. ")", #got == 0, vim.inspect(got))
end

vim.fn.delete(proj, "rf")
vim.fn.delete(home, "rf")
vim.fn.delete(empty, "rf")

print(failures == 0 and "ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end
