-- herdr TUI CLI backend: async vim.system calls, JSON decoded.
-- Agent listing/resolution mirrors herdr-nvim (workspace scope, same-tab
-- preference); launch flow mirrors herdr-context's delegate (split → start →
-- prompt).
local M = {}

local function fail(name, r, decoded)
	local msg
	if decoded and decoded.error then
		msg = decoded.error.message or decoded.error.code
	elseif r.stderr and r.stderr ~= "" then
		local ok, d = pcall(vim.json.decode, r.stderr)
		if ok and type(d) == "table" and d.error then
			msg = d.error.message or d.error.code
		else
			msg = vim.trim(r.stderr)
		end
	end
	vim.notify("herdr-ask: " .. name .. ": " .. (msg or ("exit " .. tostring(r.code))), vim.log.levels.ERROR)
end

-- run(argv, on_ok, on_err, opts): callbacks run scheduled on the main loop.
-- on_ok(result_table); on_err(raw_result, decoded_json_or_nil).
-- opts.quiet: skip the default error notification (caller handles the error,
-- e.g. the expected agent_not_ready during launch).
-- opts.raw: exit 0 with empty stdout is success (some CLI verbs, e.g.
-- `pane send-text`, print nothing on success); on_ok receives {}.
function M.run(argv, on_ok, on_err, opts)
	-- First three words only: a failed `prompt` must not dump the payload.
	local name = table.concat(argv, " ", 1, math.min(3, #argv))
	local quiet = opts and opts.quiet
	local ok_sys, err = pcall(vim.system, argv, { text = true }, function(r)
		vim.schedule(function()
			local decoded
			if r.stdout and r.stdout ~= "" then
				local ok, d = pcall(vim.json.decode, r.stdout)
				if ok and type(d) == "table" then
					decoded = d
				end
			end
			-- herdr prints error JSON to STDERR (stdout stays empty on
			-- failure); without this every error code collapsed to "" and
			-- callers saw an opaque "error" (incl. the expected not_ready).
			if not decoded and r.stderr and r.stderr ~= "" then
				local ok, d = pcall(vim.json.decode, r.stderr)
				if ok and type(d) == "table" then
					decoded = d
				end
			end
			if r.code ~= 0 then
				if not quiet then
					fail(name, r, decoded)
				end
				if on_err then
					on_err(r, decoded)
				end
				return
			end
			if not decoded then
				if opts and opts.raw then
					on_ok({})
					return
				end
				vim.notify("herdr-ask: unparseable JSON from " .. name, vim.log.levels.ERROR)
				if on_err then
					on_err(r, nil)
				end
				return
			end
			on_ok(decoded.result or decoded)
		end)
	end)
	if not ok_sys then
		vim.notify("herdr-ask: cannot run herdr CLI: " .. tostring(err), vim.log.levels.ERROR)
		if on_err then
			vim.schedule(function()
				on_err({ code = -1, stderr = tostring(err) }, nil)
			end)
		end
	end
end

-- This workspace's agents (every one when HERDR_WORKSPACE_ID is unset),
-- sorted by title: { pane_id, tab_id, same_tab, kind, status, name, cwd, title }.
function M.agents(cb)
	M.run({ "herdr", "agent", "list" }, function(res)
		local here, tab = vim.env.HERDR_WORKSPACE_ID, vim.env.HERDR_TAB_ID
		local out = {}
		for _, a in ipairs(res.agents or {}) do
			if not here or a.workspace_id == here then
				out[#out + 1] = {
					pane_id = a.pane_id,
					tab_id = a.tab_id,
					same_tab = tab ~= nil and a.tab_id == tab,
					kind = a.agent or "unknown",
					status = a.agent_status or "unknown",
					name = a.name,
					cwd = a.cwd or "",
					title = a.terminal_title_stripped or a.terminal_title or a.agent or "agent",
				}
			end
		end
		table.sort(out, function(x, y)
			return x.title < y.title
		end)
		cb(out)
	end, function()
		cb(nil)
	end)
end

-- Narrowest unambiguous match, or nil (caller shows a picker):
-- lone agent in the workspace, else lone agent in the current tab.
function M.resolve(list)
	if #list == 1 then
		return list[1]
	end
	local in_tab = vim.tbl_filter(function(a)
		return a.same_tab
	end, list)
	if #in_tab == 1 then
		return in_tab[1]
	end
	return nil
end

-- Agents ready for input: idle/done. working/blocked/unknown are busy —
-- prompting them queues behind the current turn (or is refused), so targeting
-- prefers ready agents to avoid delaying or derailing ongoing work.
function M.ready(list)
	return vim.tbl_filter(function(a)
		return a.status == "idle" or a.status == "done"
	end, list)
end

-- First free "<prefix>-<n>" among live agent names and in-flight reservations
-- (`reserved` set: concurrent launches must not allocate the same name).
function M.unique_name(agents, prefix, reserved)
	local taken = {}
	for _, a in ipairs(agents or {}) do
		if a.name then
			taken[a.name] = true
		end
	end
	for n in pairs(reserved or {}) do
		taken[n] = true
	end
	local i = 1
	while taken[prefix .. "-" .. i] do
		i = i + 1
	end
	return prefix .. "-" .. i
end

-- Split a sibling of the calling pane, unfocused; cb(pane_id|nil).
function M.split(opts, cb)
	local argv = {
		"herdr", "pane", "split", "--current",
		"--direction", opts.direction or "right",
		"--cwd", opts.cwd,
		"--no-focus",
	}
	if opts.ratio then
		argv[#argv + 1] = "--ratio"
		argv[#argv + 1] = tostring(opts.ratio)
	end
	M.run(argv, function(res)
		cb(res.pane and res.pane.pane_id or nil)
	end, function()
		cb(nil)
	end)
end

-- Tab layout snapshot of the current pane's tab; cb(layout|nil). layout has
-- area / panes (with rects) / zoomed. Quiet: the auto-direction heuristic
-- falls back silently when the CLI is unreachable. Uses --current (same pane
-- semantics as split); the caller matches its own rect by HERDR_PANE_ID.
function M.layout(cb)
	M.run({ "herdr", "pane", "layout", "--current" }, function(res)
		cb(res.layout)
	end, function()
		cb(nil)
	end, { quiet = true })
end

-- Start an agent in a pane; extra_args (after "--") go to the agent CLI
-- (session resume / model). cb(true, nil) on ready; cb(false, error_code,
-- error_detail) otherwise. agent_not_ready keeps the name reserved for
-- wait/prompt; it is an expected flow step, so the default error notification
-- is suppressed.
-- NOTE: herdr shell-encodes extra_args, so payloads with code fences/newlines
-- are rejected (invalid_agent_argument) — never pass a question payload here;
-- deliver it via agent prompt / pane send-text after the agent is ready.
function M.start(name, kind, pane_id, cb, extra_args)
	local argv = { "herdr", "agent", "start", name, "--kind", kind, "--pane", pane_id }
	if extra_args and #extra_args > 0 then
		argv[#argv + 1] = "--"
		vim.list_extend(argv, extra_args)
	end
	M.run(argv, function()
		cb(true, nil)
	end, function(r, decoded)
		local err = decoded and decoded.error
		local detail = err and (err.message or err.code) or vim.trim(r.stderr or "")
		cb(false, err and err.code or "", detail ~= "" and detail or nil)
	end, { quiet = true })
end

-- One agent's full record (incl. agent_session identity); cb(agent|nil).
function M.agent_get(target, cb)
	M.run({ "herdr", "agent", "get", target }, function(res)
		cb(res.agent or res)
	end, function()
		cb(nil)
	end, { quiet = true })
end

function M.wait_idle(name, timeout_ms, cb)
	M.run({ "herdr", "agent", "wait", name, "--timeout", tostring(timeout_ms) }, function()
		cb(true)
	end, function()
		cb(false)
	end, { quiet = true })
end

-- Close a pane (cleanup of a split whose launch aborted); cb(ok|nil).
function M.pane_close(pane_id, cb)
	M.run({ "herdr", "pane", "close", pane_id }, function()
		if cb then
			cb(true)
		end
	end, function()
		if cb then
			cb(false)
		end
	end)
end

-- Paste text at the agent's input cursor WITHOUT submitting (staging).
-- send-text prints nothing on success (exit 0, empty stdout) → raw mode.
function M.send_text(pane_id, text, cb)
	M.run({ "herdr", "pane", "send-text", pane_id, text }, function()
		cb(true)
	end, function()
		cb(false)
	end, { raw = true })
end

-- Submit text to an agent (name or pane id); cb(ok).
function M.prompt(target, text, cb)
	M.run({ "herdr", "agent", "prompt", target, text }, function()
		cb(true)
	end, function()
		cb(false)
	end)
end

return M