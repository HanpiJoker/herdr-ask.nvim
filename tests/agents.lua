-- Headless unit tests: nvim -l tests/agents.lua   (from the plugin root)
-- Agent kinds discovery, installed filter, model flags, persisted model store.
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

-- Redirect the data dir BEFORE requiring modules so models.json stays isolated.
local data_dir = vim.fn.tempname()
vim.env.XDG_DATA_HOME = data_dir

local agents = require("herdr-ask.agents")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

local function eq(a, b)
	return vim.deep_equal(a, b)
end

local function await(get)
	vim.wait(500, function()
		return get() ~= nil
	end, 20)
end

local function contains(list, item)
	for _, v in ipairs(list or {}) do
		if v == item then
			return true
		end
	end
	return false
end

check("STATIC_KINDS has 24 kinds", #agents.STATIC_KINDS == 24, #agents.STATIC_KINDS)
check("STATIC_KINDS includes opencode", contains(agents.STATIC_KINDS, "opencode"))
check("STATIC_KINDS includes cursor", contains(agents.STATIC_KINDS, "cursor"))

-- supported_kinds: mock vim.system (real help output shape, leading spaces)
local HELP_LINE = "          [possible values: pi, claude, codex, gemini, cursor, devin, agy, cline, omp, mastracode, opencode, copilot, kimi, kiro, droid, amp, grok, hermes, kilo, qodercli, qwen, letta, maki, muse]"
local saved_system = vim.system
local spawns = 0
local last_argv, last_opts
local mode

vim.system = function(argv, opts, cb)
	spawns = spawns + 1
	last_argv, last_opts = argv, opts
	if mode == "throw" then
		error("cannot spawn herdr")
	elseif mode == "fail" then
		cb({ code = 1, stdout = "" })
	elseif mode == "garbage" then
		cb({ code = 0, stdout = "Usage: herdr agent start [OPTIONS]\nno values here\n" })
	else
		cb({
			code = 0,
			stdout = "Usage: herdr agent start [OPTIONS]\n\nArguments:\n  <KIND>\n\nOptions:\n        --kind <KIND>\n"
				.. HELP_LINE
				.. "\n",
		})
	end
end

-- spawn failure -> fallback, not cached
mode = "throw"
local got
agents.supported_kinds(function(k)
	got = k
end)
await(function()
	return got
end)
check("supported_kinds spawn failure -> STATIC_KINDS", eq(got, agents.STATIC_KINDS), vim.inspect(got))

-- non-zero exit -> fallback
mode = "fail"
got = nil
agents.supported_kinds(function(k)
	got = k
end)
await(function()
	return got
end)
check("supported_kinds non-zero exit -> STATIC_KINDS", eq(got, agents.STATIC_KINDS), vim.inspect(got))

-- unparseable help -> fallback
mode = "garbage"
got = nil
agents.supported_kinds(function(k)
	got = k
end)
await(function()
	return got
end)
check("supported_kinds unparseable help -> STATIC_KINDS", eq(got, agents.STATIC_KINDS), vim.inspect(got))

-- successful parse (fallback was not cached, so this spawns again)
mode = "help"
spawns = 0
got = nil
agents.supported_kinds(function(k)
	got = k
end)
await(function()
	return got
end)
check("supported_kinds parses 24 kinds", type(got) == "table" and #got == 24, vim.inspect(got))
check("supported_kinds includes opencode", contains(got, "opencode"))
check("supported_kinds order from help", got and got[1] == "pi" and got[24] == "muse")
check("supported_kinds one spawn", spawns == 1, spawns)
check(
	"supported_kinds argv",
	eq(last_argv, { "herdr", "agent", "start", "--help" }) and last_opts and last_opts.text == true,
	vim.inspect(last_argv)
)

-- second call uses cache without spawning
local got_cached
agents.supported_kinds(function(k)
	got_cached = k
end)
await(function()
	return got_cached
end)
check("supported_kinds cached result", eq(got_cached, got))
check("supported_kinds cache avoids spawn", spawns == 1, spawns)

-- executable name mapping
check("executable cursor", agents.executable("cursor") == "cursor-agent", agents.executable("cursor"))
check("executable opencode", agents.executable("opencode") == "opencode", agents.executable("opencode"))

-- installed_kinds with injected checker (uses cached kinds; no spawn)
local checked = {}
local installed_mock
agents.installed_kinds(function(k)
	installed_mock = k
end, function(exe)
	checked[#checked + 1] = exe
	return exe == "claude" or exe == "cursor-agent" or exe == "opencode"
end)
await(function()
	return installed_mock
end)
check(
	"installed_kinds injected keeps order",
	eq(installed_mock, { "claude", "cursor", "opencode" }),
	vim.inspect(installed_mock)
)
check("installed_kinds checks canonical executable", checked[5] == "cursor-agent", checked[5])
check("installed_kinds checks all supported kinds", #checked == 24, #checked)

-- real default checker (membership only: stays portable across machines)
local installed_real
agents.installed_kinds(function(k)
	installed_real = k
end)
await(function()
	return installed_real
end)
check("real installed_kinds returns a list", type(installed_real) == "table", vim.inspect(installed_real))
check(
	"real installed_kinds includes opencode/claude/codex",
	contains(installed_real, "opencode") and contains(installed_real, "claude") and contains(installed_real, "codex"),
	vim.inspect(installed_real)
)
check("real installed_kinds excludes gemini", not contains(installed_real, "gemini"), vim.inspect(installed_real))
check("real installed_kinds used cache (no spawn)", spawns == 1, spawns)

vim.system = saved_system

-- model_args: built-in verified flags only
check("model_args opencode", eq(agents.model_args("opencode", "m"), { "--model", "m" }))
check("model_args claude", eq(agents.model_args("claude", "m"), { "--model", "m" }))
check("model_args codex", eq(agents.model_args("codex", "m"), { "--model", "m" }))
check("model_args gemini unverified", agents.model_args("gemini", "m") == nil)
check("model_args unknown kind", agents.model_args("mystery", "m") == nil)
check("model_args nil model", agents.model_args("opencode", nil) == nil)
check("model_args empty model", agents.model_args("opencode", "") == nil)
check("model_args override disables", agents.model_args("opencode", "m", { opencode = false }) == nil)
check("model_args override disables unverified", agents.model_args("gemini", "m", { gemini = false }) == nil)

local ov = { opencode = { "-m", "$MODEL" } }
check("model_args override wins over built-in", eq(agents.model_args("opencode", "x", ov), { "-m", "x" }))
check("model_args override not mutated", eq(ov.opencode, { "-m", "$MODEL" }), vim.inspect(ov.opencode))
check(
	"model_args override adds kind",
	eq(agents.model_args("gemini", "g", { gemini = { "--model", "$MODEL" } }), { "--model", "g" })
)
check(
	"model_args override substitutes every $MODEL",
	eq(agents.model_args("claude", "z", { claude = { "$MODEL", "a", "$MODEL" } }), { "z", "a", "z" })
)
check(
	"model_args truthy non-list override ignored",
	eq(agents.model_args("opencode", "m", { opencode = true }), { "--model", "m" })
)

-- models store (XDG_DATA_HOME redirected to a fresh temp dir)
check(
	"models_path under redirected data dir",
	agents.models_path() == data_dir .. "/nvim/herdr-ask/models.json",
	agents.models_path()
)
check("load_models missing file -> {}", eq(agents.load_models(), {}))

-- opts fallback when nothing persisted
check("get_model opts fallback", agents.get_model("opencode", { opencode = "opt-m" }) == "opt-m")
check("get_model no opts no persisted", agents.get_model("opencode", nil) == nil)
check("get_model opts missing kind", agents.get_model("opencode", { claude = "c" }) == nil)

-- set/get roundtrip; persisted wins over opts
check("set_model returns true", agents.set_model("opencode", "m1") == true)
check("load_models persisted", agents.load_models().opencode == "m1", vim.inspect(agents.load_models()))
check("get_model persisted", agents.get_model("opencode", nil) == "m1")
check("get_model persisted wins over opts", agents.get_model("opencode", { opencode = "opt-m" }) == "m1")
check("set_model second key keeps first", agents.set_model("claude", "c1") == true)
check("get_model second key", agents.get_model("claude") == "c1")
check("get_model opencode intact", agents.get_model("opencode") == "m1")

-- delete via "" and nil
check("set_model empty deletes", agents.set_model("claude", "") == true)
check("deleted key gone", agents.get_model("claude") == nil)
check("deleted key falls back to opts", agents.get_model("claude", { claude = "opt-c" }) == "opt-c")
check("set_model nil deletes", agents.set_model("opencode", nil) == true)
check("nil-deleted key gone", agents.get_model("opencode") == nil)
check("store empty after deletes", eq(agents.load_models(), {}))

-- corrupt file tolerated; later writes recover
vim.fn.mkdir(vim.fs.dirname(agents.models_path()), "p")
vim.fn.writefile({ "{not json" }, agents.models_path())
check("corrupt models -> {}", eq(agents.load_models(), {}))
check("corrupt models opts fallback", agents.get_model("gemini", { gemini = "g-opt" }) == "g-opt")
check("set_model recovers corrupt store", agents.set_model("codex", "x2") == true)
check("recovered read", agents.get_model("codex") == "x2")

-- write failure reports false, not nil/throw
local blocker = vim.fn.tempname()
vim.fn.writefile({ "x" }, blocker)
vim.env.XDG_DATA_HOME = blocker
check("set_model write failure -> false", agents.set_model("opencode", "m") == false)
vim.env.XDG_DATA_HOME = data_dir
check("store intact after failed write", agents.get_model("codex") == "x2")

-- default kind store (kind.json under redirected data dir; cleaned up at end)
check(
	"kind_path under redirected data dir",
	agents.kind_path() == data_dir .. "/nvim/herdr-ask/kind.json",
	agents.kind_path()
)
check(
	"get_default_kind missing file opts fallback",
	agents.get_default_kind("opencode") == "opencode",
	agents.get_default_kind("opencode")
)
check("set_default_kind codex", agents.set_default_kind("codex") == true)
check(
	"get_default_kind persisted wins over opts",
	agents.get_default_kind("opencode") == "codex",
	agents.get_default_kind("opencode")
)
check("get_default_kind nil opts uses persisted", agents.get_default_kind(nil) == "codex")
check("set_default_kind empty clears", agents.set_default_kind("") == true)
check(
	"empty clear falls back to opts",
	agents.get_default_kind("opencode") == "opencode",
	agents.get_default_kind("opencode")
)
check("set_default_kind nil clears", agents.set_default_kind(nil) == true)
check("nil clear idempotent", agents.get_default_kind("opencode") == "opencode")
vim.fn.mkdir(vim.fs.dirname(agents.kind_path()), "p")
vim.fn.writefile({ "{not json" }, agents.kind_path())
check(
	"corrupt kind file falls back to opts",
	agents.get_default_kind("opencode") == "opencode",
	agents.get_default_kind("opencode")
)
check("corrupt kind cleanup", agents.set_default_kind(nil) == true)
check("kind store left clean", vim.fn.filereadable(agents.kind_path()) == 0, agents.kind_path())

vim.fn.delete(blocker, "rf")
vim.fn.delete(data_dir, "rf")
print(failures == 0 and "ALL PASS" or (failures .. " FAILURES"))
if failures > 0 then
	vim.cmd("cquit 1")
end
