-- Supported agent kinds and per-kind preferences:
--   * kinds come from `herdr agent start --help` (the CLI's own list, cached
--     after the first successful parse; a hardcoded fallback keeps the UI
--     usable if herdr is missing or its help text changes).
--   * an installed kind is one whose canonical executable is on PATH (herdr
--     names the kind, except cursor which runs as `cursor-agent`).
--   * model flags are only emitted for kinds whose CLI flag was verified;
--     anything else returns nil rather than guessing, and users may override
--     or disable a kind via setup({ model_args = { ... } }).
--   * a chosen model per kind is persisted in the data dir.
local M = {}

-- Fallback when the CLI help cannot be read (24 kinds, 2026-12).
M.STATIC_KINDS = {
	"pi", "claude", "codex", "gemini", "cursor", "devin", "agy", "cline",
	"omp", "mastracode", "opencode", "copilot", "kimi", "kiro", "droid",
	"amp", "grok", "hermes", "kilo", "qodercli", "qwen", "letta", "maki",
	"muse",
}

-- Verified model flags: opencode -m/--model, claude --model, codex --model.
local DEFAULT_MODEL_ARGS = {
	opencode = { "--model", "$MODEL" },
	claude = { "--model", "$MODEL" },
	codex = { "--model", "$MODEL" },
}

-- Successful help parses only; never the fallback, so a later call retries.
local cached_kinds

-- Executable name herdr expects on PATH for a kind.
function M.executable(kind)
	if kind == "cursor" then
		return "cursor-agent"
	end
	return kind
end

-- Extract the kinds list from `herdr agent start --help` stdout, or nil.
local function parse_kinds(stdout)
	if type(stdout) ~= "string" then
		return nil
	end
	for line in stdout:gmatch("[^\r\n]+") do
		local body = line:match("%[possible values:%s*(.-)%]")
		if body then
			local out = {}
			for item in body:gmatch("[^,]+") do
				local k = vim.trim(item)
				if k ~= "" then
					out[#out + 1] = k
				end
			end
			if #out > 0 then
				return out
			end
		end
	end
	return nil
end

-- Async: cb(list) with the CLI's supported kinds, or STATIC_KINDS on failure.
function M.supported_kinds(cb)
	if cached_kinds then
		cb(cached_kinds)
		return
	end
	local ok_sys = pcall(vim.system, { "herdr", "agent", "start", "--help" }, { text = true }, function(r)
		vim.schedule(function()
			local kinds = (r and r.code == 0) and parse_kinds(r.stdout) or nil
			if kinds then
				cached_kinds = kinds
				cb(kinds)
			else
				cb(M.STATIC_KINDS)
			end
		end)
	end)
	if not ok_sys then
		vim.schedule(function()
			cb(M.STATIC_KINDS)
		end)
	end
end

-- Async: cb(list) of supported kinds whose executable exists. `exe_check`
-- defaults to vim.fn.executable and is injectable for tests.
function M.installed_kinds(cb, exe_check)
	exe_check = exe_check or function(exe)
		return vim.fn.executable(exe) == 1
	end
	M.supported_kinds(function(kinds)
		local out = {}
		for _, kind in ipairs(kinds) do
			if exe_check(M.executable(kind)) then
				out[#out + 1] = kind
			end
		end
		cb(out)
	end)
end

-- Model argv for a kind, or nil when unsupported/disabled/empty. `overrides`
-- maps kind -> list ("$MODEL" substituted) or false to disable.
function M.model_args(kind, model, overrides)
	if model == nil or model == "" then
		return nil
	end
	local tpl = DEFAULT_MODEL_ARGS[kind]
	if overrides and overrides[kind] ~= nil then
		local o = overrides[kind]
		if o == false then
			return nil
		elseif type(o) == "table" then
			tpl = o
		end
		-- other truthy non-list values are ignored: built-in flags still apply
	end
	if not tpl then
		return nil
	end
	local out = {}
	for _, a in ipairs(tpl) do
		out[#out + 1] = a == "$MODEL" and model or a
	end
	return out
end

function M.models_path()
	return vim.fn.stdpath("data") .. "/herdr-ask/models.json"
end

-- Persisted kind -> model map; any missing/unreadable/corrupt file is {}.
function M.load_models()
	local ok, lines = pcall(vim.fn.readfile, M.models_path())
	if not ok or type(lines) ~= "table" or #lines == 0 then
		return {}
	end
	local ok2, data = pcall(vim.json.decode, table.concat(lines, "\n"))
	if not ok2 or type(data) ~= "table" then
		return {}
	end
	local out = {}
	for k, v in pairs(data) do
		if type(k) == "string" and type(v) == "string" then
			out[k] = v
		end
	end
	return out
end

-- Chosen model for a kind: persisted value wins, else opts_models[kind].
function M.get_model(kind, opts_models)
	local persisted = M.load_models()[kind]
	if type(persisted) == "string" and persisted ~= "" then
		return persisted
	end
	local opt = opts_models and opts_models[kind]
	if type(opt) == "string" and opt ~= "" then
		return opt
	end
	return nil
end

-- Persist (or with nil/"" clear) a kind's model. true on success.
function M.set_model(kind, model)
	local models = M.load_models()
	if model == nil or model == "" then
		models[kind] = nil
	else
		models[kind] = model
	end
	local path = M.models_path()
	local ok = pcall(function()
		vim.fn.mkdir(vim.fs.dirname(path), "p")
		if vim.fn.writefile({ vim.json.encode(models) }, path) ~= 0 then
			error("writefile failed")
		end
	end)
	return ok
end

-- Default ask kind store: a single persisted kind string (kind.json). The
-- persisted choice wins over the setup `kind` opt; clearing falls back to it.
function M.kind_path()
	return vim.fn.stdpath("data") .. "/herdr-ask/kind.json"
end

function M.get_default_kind(opts_kind)
	local ok, lines = pcall(vim.fn.readfile, M.kind_path())
	if ok and type(lines) == "table" and #lines > 0 then
		local ok2, k = pcall(vim.json.decode, table.concat(lines, "\n"))
		if ok2 and type(k) == "string" and k ~= "" then
			return k
		end
	end
	return opts_kind
end

-- Persist (or with nil/"" clear) the default ask kind. true on success.
function M.set_default_kind(kind)
	local path = M.kind_path()
	local ok = pcall(function()
		vim.fn.mkdir(vim.fs.dirname(path), "p")
		if kind == nil or kind == "" then
			vim.fn.delete(path) -- absent file is already "cleared"
		elseif vim.fn.writefile({ vim.json.encode(kind) }, path) ~= 0 then
			error("writefile failed")
		end
	end)
	return ok
end

return M
