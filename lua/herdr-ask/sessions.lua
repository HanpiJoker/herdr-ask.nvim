-- Session memory: after a successful ask, record the agent's session identity
-- (herdr `agent get` → agent_session, reported by the agent's herdr
-- integration) keyed by project. When a later ask finds no live agent and
-- would launch one, the recorded session is resumed instead — the previous
-- context wakes up even if the pane/session was closed. Explicit :HerdrAskNew
-- never resumes (a fresh session is the point), but still records afterwards.
--
-- Resume support is per agent kind: only kinds whose CLI can reopen a session
-- by id are resumed; everything else falls back to a fresh launch. Agents
-- without a herdr integration report no session id, so nothing is recorded.
local herdr = require("herdr-ask.herdr")

local M = {}

-- Verified resume spellings (CLI help, 2026-12): opencode --session <id>,
-- claude --resume <id>, codex resume <id>. "$ID" is substituted. Override or
-- extend via setup({ resume_args = { kind = { "..." , "$ID" } | false } }).
local DEFAULT_ARGS = {
	opencode = { "--session", "$ID" },
	claude = { "--resume", "$ID" },
	codex = { "resume", "$ID" },
}

-- Storage dir (overridable for tests).
M.dir = vim.fn.stdpath("data") .. "/herdr-ask"

local function db_path()
	return M.dir .. "/sessions.json"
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

-- Project key: the git root when known, else the file's directory.
function M.key(path, git)
	if git and git.root then
		return git.root
	end
	return vim.fs.dirname(path)
end

-- Resume argv for a kind, or nil when unsupported/disabled. `overrides` is
-- the user's resume_args table (false disables a kind).
function M.resume_args(kind, session_id, overrides)
	if not session_id or session_id == "" then
		return nil
	end
	local tpl = DEFAULT_ARGS[kind]
	if overrides and overrides[kind] ~= nil then
		tpl = overrides[kind]
	end
	if not tpl then
		return nil
	end
	local out = {}
	for _, a in ipairs(tpl) do
		out[#out + 1] = a == "$ID" and session_id or a
	end
	return out
end

-- The recorded session for a project+kind, or nil.
function M.lookup(path, kind, git)
	local e = read_db()[M.key(path, git)]
	if e and e.kind == kind and e.session_id and e.session_id ~= "" then
		return e
	end
	return nil
end

function M.save(path, kind, session_id, name, pane_id, git)
	local db = read_db()
	db[M.key(path, git)] = {
		kind = kind,
		session_id = session_id,
		name = name,
		pane_id = pane_id,
		updated_at = os.time(),
	}
	write_db(db)
end

-- Query the agent's session identity and record it. The integration may
-- report slightly after the first prompt, so one delayed retry is allowed.
function M.record(path, kind, agent, git, retried)
	herdr.agent_get(agent.pane_id, function(a)
		local s = a and a.agent_session
		if s and s.kind == "id" and s.value and s.value ~= "" then
			M.save(path, kind, s.value, agent.name, agent.pane_id, git)
		elseif not retried then
			vim.defer_fn(function()
				M.record(path, kind, agent, git, true)
			end, 2000)
		end
	end)
end

return M