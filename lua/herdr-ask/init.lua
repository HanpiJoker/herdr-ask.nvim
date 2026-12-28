-- herdr-ask: ask a herdr agent about the code you are looking at.
--
-- Target resolution is SAME-TAB only, then project-scoped (same git root /
-- file inside agent cwd), status-aware, picker when ambiguous; launching
-- follows herdr-context's delegate flow (unfocused split in the file's repo →
-- agent start with a unique name → agent prompt). Annotations (comments,
-- batch send, staging references) port herdr-nvim's review workflow. Pure Lua
-- against the herdr TUI CLI, no dependencies.
local context = require("herdr-ask.context")
local herdr = require("herdr-ask.herdr")
local ui = require("herdr-ask.ui")
local comments = require("herdr-ask.comments")
local skills = require("herdr-ask.skills")
local sessions = require("herdr-ask.sessions")
local history = require("herdr-ask.history")
local agents = require("herdr-ask.agents")

local M = {}

local defaults = {
	kind = "opencode", -- default kind for new agents (:HerdrAgent persists an override; [kind] args win)
	direction = "auto", -- split direction for new agent panes: auto | right | down | ask
	-- auto heuristic (direction="auto"): one `pane layout` snapshot, then
	-- neighbor occupation first, size thresholds, then width/height aspect.
	auto_split = {
		min_cols = 60, -- each resulting column must keep at least this many cols
		min_rows = 12, -- each resulting row must keep at least this many rows
		aspect = 2.0, -- width/height (char cells) above this reads as "wide"
		fallback = "right", -- when the layout query fails / zoomed / too small
	},
	ratio = nil, -- split ratio (nil = herdr default)
	cwd = "git_root", -- git_root | file_dir | cwd
	confirm = true, -- preview the payload before submitting
	on_busy = "ask", -- when no agent is ready: ask (picker) | new (launch) | queue (send anyway)
	on_foreign = "new", -- no same-tab agent in this project: new (launch) | ask (picker incl. foreign)
	wait_timeout = 60000, -- wait for idle after agent_not_ready
	diagnostics = true, -- attach LSP diagnostics in the captured range to the payload
	clear_after_send = true, -- clear annotations after a successful send/submit
	resume = true, -- record agent sessions; a later ask with no live agent resumes
	resume_args = {}, -- per-kind resume argv overrides: { kind = { …, "$ID" } | false }
	models = {}, -- per-kind default model at launch/resume: { kind = "model-id" }
	model_args = {}, -- per-kind model argv overrides: { kind = { …, "$MODEL" } | false }
	-- Watch tuning defaults live in watch.setup (single source); only the
	-- enable switch is needed here.
	watch = { enabled = true },
}

local config
local pending_names = {} -- in-flight launch reservations (concurrent asks)

function M.setup(opts)
	config = vim.tbl_deep_extend("force", defaults, opts or {})
	if vim.env.HERDR_ENV == "1" and config.watch.enabled then
		require("herdr-ask.watch").setup(config.watch)
	end
end

local function cfg()
	if not config then
		M.setup({})
	end
	return config
end

-- Current config without initializing (nil before setup); used by checkhealth.
function M.get_config()
	return config
end

local function notify(msg, level)
	vim.notify("herdr-ask: " .. msg, level or vim.log.levels.INFO)
end

-- Launch-failure notification: include the CLI's error detail when present
-- (an empty code alone reads as opaque "error"); the pane stays open so the
-- full output can be inspected, and the prompt is kept in history.
local function launch_failed(code, detail, pane_id)
	notify(
		("agent start failed (%s%s); pane %s left open for inspection"):format(
			code ~= "" and code or "error",
			detail and detail ~= "" and (": " .. detail) or "",
			pane_id
		),
		vim.log.levels.ERROR
	)
end

-- ask(opts):
--   opts.visual  capture the last visual selection (x-mode mappings)
--   opts.range   {l1, l2} command range
--   opts.new     force a new agent
--   opts.kind    kind for the new agent
--   opts.target  explicit pane id (skips resolution)
--   opts.question prefill the question (command args)
function M.ask(opts)
	opts = opts or {}
	if vim.env.HERDR_ENV ~= "1" then
		notify("not inside a herdr pane", vim.log.levels.WARN)
		return
	end
	-- x-mode mappings call this while Visual mode is still active, and '< / '>
	-- are only committed when it ends: read them now and the PREVIOUS
	-- selection is what gets sent. End Visual mode first.
	if opts.visual and context.visual_active() then
		context.exit_visual()
	end
	local ctx, err = context.capture(opts)
	if not ctx then
		notify(err or "no context", vim.log.levels.WARN)
		return
	end
	if ctx.path == "" then
		notify("buffer has no file name", vim.log.levels.WARN)
		return
	end
	-- Completion offers the agent's OWN slash commands and skills (read from
	-- its files; no templates of ours): /name commands, @skill-id for opencode.
	ui.input({
		prompt = "Ask agent (empty = context only): ",
		default = opts.question,
		completion = skills.complete(cfg().kind, ctx.path),
		history = history.texts(),
	}, function(msg)
		if msg == nil then
			return -- cancelled
		end
		-- Record BEFORE routing: a failed launch/send must not cost the
		-- typed question (:HerdrHistory / <Up> re-asks it).
		history.add(msg, cfg().kind)
		M._route(opts, ctx, msg)
	end)
end

-- Prompt history picker: re-ask a past question. The choice prefills the
-- normal ask input (editable; Enter sends), so routing re-resolves against
-- the CURRENT buffer and agent state — a retry after a failed launch.
function M.history()
	local entries = history.list()
	if #entries == 0 then
		notify("no prompt history yet")
		return
	end
	ui.select(entries, {
		prompt = "Prompt history (newest first): ",
		format_item = function(e)
			local first = vim.split(e.text, "\n")[1]
			if vim.fn.strchars(first) > 60 then
				first = vim.fn.strcharpart(first, 0, 57) .. "…"
			end
			local multiline = e.text:find("\n") and " ⏎" or ""
			return ("%s · %s · %s%s"):format(os.date("%m-%d %H:%M", e.ts), e.kind or "?", first, multiline)
		end,
	}, function(choice)
		if choice then
			M.ask({ question = choice.text })
		end
	end)
end

function M._route(opts, ctx, msg)
	if opts.target then
		herdr.agents(function(list)
			local a = list and vim.iter(list):find(function(x)
				return x.pane_id == opts.target
			end)
			if not a then
				notify("target " .. opts.target .. " not found", vim.log.levels.ERROR)
				return
			end
			M._confirm_send(opts, ctx, msg, a)
		end)
		return
	end
	if opts.new then
		M._launch(opts, ctx, msg)
		return
	end
	herdr.agents(function(list)
		if not list then
			return
		end
		-- Same-tab scope ONLY: an agent in another tab is a different working
		-- context even inside the same repo; asking never reaches across tabs.
		local here = vim.tbl_filter(function(a)
			return a.same_tab
		end, list)
		-- Project-scoped: an agent in another repo/directory has a different
		-- session context; sending there pollutes both sides. Git info is
		-- computed once per ask and threaded through ctx.git.
		local git = context.git_info(ctx.path)
		ctx.git = git
		local root = git and git.root or nil
		local mine = vim.tbl_filter(function(a)
			return context.project_match(ctx.path, root, a.cwd)
		end, here)
		if #mine == 0 then
			if cfg().on_foreign == "ask" and #here > 0 then
				M._pick_foreign(opts, ctx, msg, here)
			else
				M._launch(opts, ctx, msg)
			end
			return
		end
		-- Prefer ready (idle/done) agents: prompting a busy one queues behind
		-- its current turn and mixes topics into its session.
		local ready = herdr.ready(mine)
		if #ready > 0 then
			local a = herdr.resolve(ready)
			if a then
				M._confirm_send(opts, ctx, msg, a)
			else
				M._pick(opts, ctx, msg, ready, false)
			end
			return
		end
		-- Everyone in this project is busy: policy decides.
		local policy = cfg().on_busy
		if policy == "new" then
			M._launch(opts, ctx, msg)
		elseif policy == "queue" then
			-- blocked agents refuse prompts; never auto-pick one (the typed
			-- question would be dropped at the refusal).
			local queueable = vim.tbl_filter(function(a)
				return a.status ~= "blocked"
			end, mine)
			local a = herdr.resolve(queueable)
			if a then
				M._confirm_send(opts, ctx, msg, a)
			else
				M._pick(opts, ctx, msg, mine, true)
			end
		else -- "ask": explicit choice, queue per agent or start new
			M._pick(opts, ctx, msg, mine, true)
		end
	end)
end

-- No same-tab agent in this project; offer same-tab foreign agents
-- (explicit, marked) or new. Other tabs are never considered.
function M._pick_foreign(opts, ctx, msg, list)
	local items = vim.list_extend({}, list)
	items[#items + 1] = { new = true }
	ui.select(items, {
		prompt = "No same-tab agent in this project — send elsewhere or start new?",
		format_item = function(x)
			if x.new then
				return "➕ New agent in this project…"
			end
			return "⚠ " .. ui.display_agent(x)
		end,
	}, function(choice)
		if not choice then
			return
		end
		if choice.new then
			M._launch(opts, ctx, msg)
		else
			M._confirm_send(opts, ctx, msg, choice)
		end
	end)
end

function M._pick(opts, ctx, msg, list, busy)
	local items = vim.list_extend({}, list)
	items[#items + 1] = { new = true }
	ui.select(items, {
		prompt = busy and "All agents busy — queue or start new?" or "Send to agent",
		format_item = function(x)
			if x.new then
				return "➕ New agent…"
			end
			local mark = x.status == "blocked" and "🚫 " or (busy and "⏳ " or "")
			return mark .. ui.display_agent(x)
		end,
	}, function(choice)
		if not choice then
			return
		end
		if choice.new then
			M._launch(opts, ctx, msg)
		elseif choice.status == "blocked" then
			-- Refused targets must not eat the question: offer the choice again.
			notify(("agent %s is blocked at a dialog; pick another target"):format(choice.pane_id), vim.log.levels.WARN)
			M._pick(opts, ctx, msg, list, busy)
		else
			M._confirm_send(opts, ctx, msg, choice)
		end
	end)
end

-- Existing agent: review payload, then submit.
function M._confirm_send(opts, ctx, msg, agent)
	if agent.status == "blocked" then
		-- Reachable via explicit opts.target: keep the question, offer alternatives.
		notify(("agent %s is blocked at a dialog; pick another target"):format(agent.pane_id), vim.log.levels.WARN)
		herdr.agents(function(list)
			if list then
				M._pick(opts, ctx, msg, list, true)
			end
		end)
		return
	end
	local git = ctx.git or context.git_info(ctx.path)
	if cfg().diagnostics then
		ctx.diagnostics = context.diagnostics(ctx)
	end
	local payload, loc = context.payload(ctx, msg, agent.cwd, git)
	-- Explicit cross-project send (opts.target / foreign picker): tell the
	-- agent the file is outside its cwd, and warn in the preview.
	local foreign = not context.project_match(ctx.path, git and git.root or nil, agent.cwd)
	if foreign then
		payload = payload
			.. "\n\nnote: this file is outside your working directory ("
			.. agent.cwd
			.. "); its path above is absolute"
	end
	local function send()
		herdr.prompt(agent.pane_id, payload, function(ok)
			if ok then
				notify(("sent %s → %s (%s)"):format(loc, agent.kind, agent.pane_id))
				if cfg().resume then
					sessions.record(ctx.path, agent.kind, agent, git)
				end
			end
		end)
	end
	if not cfg().confirm then
		send()
		return
	end
	local title = ("→ %s · %s · %s"):format(agent.kind, agent.status, agent.pane_id)
	local lines = vim.split(payload, "\n")
	if foreign then
		table.insert(lines, 1, "⚠ agent works in " .. agent.cwd .. " — different project context")
		table.insert(lines, 2, "")
	end
	if agent.status == "working" then
		table.insert(lines, 1, "⚠ agent is working; the prompt queues after its current turn")
		table.insert(lines, 2, "")
	end
	ui.preview(title, lines, function(choice)
		if choice == "submit" then
			send()
		elseif choice == "edit" then
			ui.input({ prompt = "Ask agent: ", default = msg }, function(m2)
				if m2 == nil then
					return
				end
				M._confirm_send(opts, ctx, m2, agent)
			end)
		end
	end)
end

-- New agent: review payload, then split → start → prompt.
-- Wait for a not-ready agent; on timeout the question is kept and a retry is
-- offered instead of being dropped.
local function wait_and_submit(name, kind, pane_id, payload, loc, timeout, ctx)
	herdr.wait_idle(name, timeout, function(ok)
		pending_names[name] = nil
		if ok then
			M._submit_new(name, kind, pane_id, payload, loc, ctx)
			return
		end
		notify(("agent %s not ready after %ds"):format(name, math.floor(timeout / 1000)), vim.log.levels.WARN)
		ui.select({ "Wait again", "Give up (pane stays open)" }, {
			prompt = ("Agent %s not ready — your question is kept"):format(name),
		}, function(choice)
			if choice == "Wait again" then
				wait_and_submit(name, kind, pane_id, payload, loc, timeout, ctx)
			end
		end)
	end)
end

-- Combined extra argv for `herdr agent start … -- <args>`: resume first,
-- then the per-kind model flag (both optional; nil when neither applies).
local function extra_argv(kind, resume, model)
	local extra = {}
	if resume then
		vim.list_extend(extra, resume)
	end
	vim.list_extend(extra, agents.model_args(kind, model, cfg().model_args) or {})
	return #extra > 0 and extra or nil
end

-- Pure auto-split heuristic (unit-testable without herdr). rect = calling
-- pane, area = tab area. Neighbor occupation wins (never squeeze nvim into a
-- sliver when the other axis has room), then size thresholds, then aspect.
-- ratio: herdr split ratio; the SMALLER side must stay above the thresholds.
function M._auto_direction(rect, area, a, ratio)
	local has_right = rect.x + rect.width < area.x + area.width
	local has_down = rect.y + rect.height < area.y + area.height
	local frac = ratio and math.min(ratio, 1 - ratio) or 0.5
	local can_right = rect.width * frac >= a.min_cols
	local can_down = rect.height * frac >= a.min_rows
	if has_right and can_down then
		return "down", "right neighbor"
	end
	if has_down and not has_right and can_right then
		return "right", "bottom neighbor"
	end
	if can_right and (not can_down or rect.width >= a.aspect * rect.height) then
		return "right", "wide"
	end
	if can_down then
		return "down", "tall"
	end
	if can_right then
		return "right", "fits right"
	end
	return a.fallback, "fallback"
end

-- Resolve the split direction BEFORE the preview so the title shows the
-- actual direction. "auto": one pane-layout snapshot, own rect matched by
-- HERDR_PANE_ID (at ask time nvim's pane is the focused one); no match /
-- zoomed / query failure -> fallback. "ask": interactive picker. Explicit
-- right/down pass through. cb(direction, reason); cancel calls nothing.
local function resolve_direction(c, cb)
	if c.direction == "ask" then
		ui.select({ "down", "right" }, { prompt = "Split direction for the new agent pane:" }, function(choice)
			if choice then
				cb(choice, "ask")
			end
		end)
		return
	end
	if c.direction ~= "auto" then
		cb(c.direction, "")
		return
	end
	herdr.layout(function(lay)
		local a = c.auto_split
		local me = lay and vim.iter(lay.panes or {}):find(function(p)
			return p.pane_id == vim.env.HERDR_PANE_ID
		end)
		if not lay or lay.zoomed or not me or not me.rect then
			cb(a.fallback, "fallback")
			return
		end
		cb(M._auto_direction(me.rect, lay.area, a, c.ratio))
	end)
end

function M._launch(opts, ctx, msg)
	local c = cfg()
	if opts.direction then
		c = vim.tbl_extend("force", c, { direction = opts.direction })
	end
	local kind = opts.kind or agents.get_default_kind(c.kind)
	local git = ctx.git or context.git_info(ctx.path)
	ctx.git = git -- session record/lookup must use the same project key
	local cwd = context.launch_cwd(ctx.path, c.cwd, git)
	if c.diagnostics then
		ctx.diagnostics = context.diagnostics(ctx)
	end
	local payload, loc = context.payload(ctx, msg, cwd, git)
	-- Session resume: a normal ask with no live agent wakes the recorded
	-- session (per-kind support; unsupported kinds launch fresh). Explicit
	-- :HerdrAskNew never resumes — a fresh session is the point.
	local entry, resume
	if not opts.new and c.resume then
		entry = sessions.lookup(ctx.path, kind, git)
		resume = entry and sessions.resume_args(kind, entry.session_id, c.resume_args)
	end
	-- The kind's configured model applies to every launch, fresh or resumed.
	local model = agents.get_model(kind, c.models)
	local extra = extra_argv(kind, resume, model)
	local function do_launch(direction)
		if resume then
			notify(("starting %s agent in %s (resuming %s) …"):format(kind, cwd, entry.session_id))
		else
			notify(("starting %s agent in %s …"):format(kind, cwd))
		end
		herdr.split({ direction = direction, ratio = c.ratio, cwd = cwd }, function(pane_id)
			if not pane_id then
				return -- split already reported the error
			end
			herdr.agents(function(list)
				if not list then
					-- Cannot allocate a safe name; do not leave an orphan pane.
					notify("cannot list agents; closing the new pane", vim.log.levels.ERROR)
					herdr.pane_close(pane_id)
					return
				end
				-- Reserve the name against concurrent launches until the CLI
				-- knows it (start success / failure resolves the reservation).
				local name = herdr.unique_name(list, "ask", pending_names)
				pending_names[name] = true
				herdr.start(name, kind, pane_id, function(ok, code, detail)
					if ok then
						pending_names[name] = nil
						M._submit_new(name, kind, pane_id, payload, loc, ctx)
						return
					end
					if tostring(code):find("not_ready") then
						-- name stays reserved in the CLI; wait for idle, then submit
						wait_and_submit(name, kind, pane_id, payload, loc, c.wait_timeout, ctx)
					else
						pending_names[name] = nil
						launch_failed(code, detail, pane_id)
					end
				end, extra)
			end)
		end)
	end
	resolve_direction(c, function(direction, why)
		if not c.confirm then
			do_launch(direction)
			return
		end
		local title = ("new %s agent · split %s%s · %s%s%s"):format(
			kind,
			direction,
			why ~= "" and (" (" .. why .. ")") or "",
			vim.fn.fnamemodify(cwd, ":~"),
			resume and " · resume" or "",
			model and (" · model " .. model) or ""
		)
		ui.preview(title, vim.split(payload, "\n"), function(choice)
			if choice == "submit" then
				do_launch(direction)
			elseif choice == "edit" then
				ui.input({ prompt = "Ask agent: ", default = msg }, function(m2)
					if m2 == nil then
						return
					end
					M._launch(opts, ctx, m2)
				end)
			end
		end)
	end)
end

function M._submit_new(name, kind, pane_id, payload, loc, ctx)
	herdr.prompt(name, payload, function(ok)
		if ok then
			notify(("sent %s → %s (%s, %s)"):format(loc, name, kind, pane_id))
			if ctx and cfg().resume then
				sessions.record(ctx.path, kind, { pane_id = pane_id, name = name }, ctx.git)
			end
		end
	end)
end

-- ---------------------------------------------------------------------------
-- Default kind & model config: :HerdrAgent switches the default agent kind
-- that ask launches (no pane is started); :HerdrModel changes a kind's
-- default model and can restart a live idle agent with session resume + the
-- new model.

-- Split + unique name + start; on_ready(ok, name, pane_id). Not-ready waits
-- for idle (there is no payload to submit here). Failed starts leave the
-- pane open for inspection, same policy as asking.
local function spawn_agent(kind, cwd, extra, on_ready)
	local c = cfg()
	herdr.split({ direction = c.direction, ratio = c.ratio, cwd = cwd }, function(pane_id)
		if not pane_id then
			on_ready(false)
			return
		end
		herdr.agents(function(list)
			if not list then
				notify("cannot list agents; closing the new pane", vim.log.levels.ERROR)
				herdr.pane_close(pane_id)
				on_ready(false)
				return
			end
			local name = herdr.unique_name(list, "ask", pending_names)
			pending_names[name] = true
			herdr.start(name, kind, pane_id, function(ok, code, detail)
				if ok then
					pending_names[name] = nil
					on_ready(true, name, pane_id)
					return
				end
				if tostring(code):find("not_ready") then
					herdr.wait_idle(name, c.wait_timeout, function(ready)
						pending_names[name] = nil
						on_ready(ready, name, pane_id)
					end)
				else
					pending_names[name] = nil
					launch_failed(code, detail, pane_id)
					on_ready(false)
				end
			end, extra)
		end)
	end)
end

-- set_kind(kind): switch the DEFAULT agent kind for future launches. Nothing
-- is started here — the choice applies to the next new agent (ask /
-- :HerdrAskNew without an explicit kind). Persisted in kind.json (wins over
-- the setup `kind` opt); "" clears back to the setup default. No arg: picker
-- of herdr-supported AND locally installed kinds (live CLI list).
function M.set_kind(kind)
	if vim.env.HERDR_ENV ~= "1" then
		notify("not inside a herdr pane", vim.log.levels.WARN)
		return
	end
	local function apply(k)
		if k == nil then
			return -- cancelled
		end
		if k == "" then
			if not agents.set_default_kind(nil) then
				notify("cannot write " .. agents.kind_path(), vim.log.levels.ERROR)
				return
			end
			notify(("default ask agent reset to %s (setup)"):format(cfg().kind))
			return
		end
		agents.supported_kinds(function(supported)
			if not vim.tbl_contains(supported, k) then
				notify(
					("unknown agent kind %s (herdr supports: %s)"):format(k, table.concat(supported, ", ")),
					vim.log.levels.ERROR
				)
				return
			end
			if not agents.set_default_kind(k) then
				notify("cannot write " .. agents.kind_path(), vim.log.levels.ERROR)
				return
			end
			if vim.fn.executable(agents.executable(k)) ~= 1 then
				notify(("%s is not installed locally; launching it will fail until installed"):format(k), vim.log.levels.WARN)
			end
			notify(("default ask agent → %s (applies to new agents)"):format(k))
		end)
	end
	if kind ~= nil then
		apply(kind)
		return
	end
	agents.installed_kinds(function(kinds)
		if #kinds == 0 then
			notify("no herdr-supported agent is installed locally", vim.log.levels.WARN)
			return
		end
		local current = agents.get_default_kind(cfg().kind)
		ui.select(kinds, { prompt = ("Default ask agent (current: %s):"):format(current) }, function(k)
			apply(k)
		end)
	end)
end

-- change_model(kind, model): interactive when args are missing. Persists the
-- kind's default model (models.json wins over setup opts), then offers to
-- restart a live same-tab agent of that kind — only when idle/done; busy or
-- blocked agents are never interrupted.
function M.change_model(kind, model)
	if vim.env.HERDR_ENV ~= "1" then
		notify("not inside a herdr pane", vim.log.levels.WARN)
		return
	end
	local function with_kind(k)
		local function with_model(m)
			if m == nil then
				return -- cancelled
			end
			m = vim.trim(m)
			if not agents.set_model(k, m ~= "" and m or nil) then
				notify("cannot write " .. agents.models_path(), vim.log.levels.ERROR)
				return
			end
			notify(m ~= "" and ("%s model → %s"):format(k, m) or ("%s model cleared"):format(k))
			M._maybe_restart(k, m ~= "" and m or nil)
		end
		if model ~= nil then
			with_model(model)
			return
		end
		ui.input({
			prompt = ("Model for %s (empty = clear): "):format(k),
			default = agents.get_model(k, cfg().models),
		}, with_model)
	end
	if kind then
		with_kind(kind)
		return
	end
	agents.supported_kinds(function(kinds)
		ui.select(kinds, { prompt = "Configure model for kind:" }, function(k)
			if k then
				with_kind(k)
			end
		end)
	end)
end

function M._maybe_restart(kind, model)
	local tab = vim.env.HERDR_TAB_ID
	herdr.agents(function(list)
		local live = list and vim.iter(list):filter(function(a)
			return a.tab_id == tab and a.agent == kind
		end):totable() or {}
		if #live == 0 then
			return
		end
		local idle = vim.tbl_filter(function(a)
			return a.agent_status == "idle" or a.agent_status == "done"
		end, live)
		if #idle == 0 then
			notify(
				("live %s agent(s) busy/blocked — new model applies to the next launch"):format(kind),
				vim.log.levels.WARN
			)
			return
		end
		local a = idle[1]
		ui.select({ "Restart now (resume session, new model)", "Keep running" }, {
			prompt = ("%s agent %s is idle — apply the new model now?"):format(kind, a.name or a.pane_id),
		}, function(choice)
			if choice == "Restart now (resume session, new model)" then
				M._restart_agent(a, kind, model)
			end
		end)
	end)
end

-- Restart preserves the agent's own cwd and resumes its session when herdr
-- reports one; without a session id the user must explicitly accept a fresh
-- restart (context lost). The new pane is recorded like any successful ask.
function M._restart_agent(a, kind, model)
	herdr.agent_get(a.pane_id, function(info)
		local s = info and info.agent_session
		local sid = s and s.kind == "id" and s.value and s.value ~= "" and s.value or nil
		local function do_restart(resume_id)
			local c = cfg()
			local resume = resume_id and sessions.resume_args(kind, resume_id, c.resume_args)
			if resume_id and not resume then
				notify(("no resume support for %s — restart would lose the session"):format(kind), vim.log.levels.WARN)
				return
			end
			herdr.pane_close(a.pane_id, function(closed)
				if not closed then
					return
				end
				local git = context.git_info(a.cwd)
				spawn_agent(kind, a.cwd, extra_argv(kind, resume, model), function(ok, name, pane_id)
					if not ok then
						return
					end
					notify(
						("restarted %s as %s (%s)%s"):format(
							kind,
							name,
							pane_id,
							resume_id and (" · resumed " .. resume_id) or ""
						)
					)
					if cfg().resume then
						sessions.record(a.cwd, kind, { pane_id = pane_id, name = name }, git)
					end
				end)
			end)
		end
		if sid then
			do_restart(sid)
			return
		end
		ui.select({ "Restart fresh (context lost)", "Keep running" }, {
			prompt = ("no session id reported for %s — restart fresh?"):format(a.name or a.pane_id),
		}, function(choice)
			if choice == "Restart fresh (context lost)" then
				do_restart(nil)
			end
		end)
	end)
end

-- ---------------------------------------------------------------------------
-- Annotations (herdr-nvim workflow): accumulate comments on spans, then send
-- them all as one numbered review list; references paste a bare file:line at
-- the agent's input cursor. Delivery reuses the same-tab project routing and
-- auto-launches an agent when the tab has none (refs excepted — a bare
-- citation never starts an agent).

local function comment_span(span)
	local bufnr = vim.api.nvim_get_current_buf()
	ui.input({ prompt = "Comment: " }, function(text)
		if text and text ~= "" then
			local id = comments.add(bufnr, span, text)
			comments.decorate(id)
		end
	end)
end

function M.comment_range(l1, l2)
	comment_span({ start_line = l1, end_line = l2 })
end

function M.comment_line()
	local l = vim.api.nvim_win_get_cursor(0)[1]
	M.comment_range(l, l)
end

function M.comment_selection()
	if context.visual_active() then
		context.exit_visual()
	end
	local span = context.visual_span()
	if not span then
		notify("no visual selection", vim.log.levels.WARN)
		return
	end
	comment_span({ start_line = span.l1, end_line = span.l2, cols = span.cols })
end

function M.edit_comment(c, on_done)
	ui.input({ prompt = "Edit comment: ", default = c.text }, function(t)
		if t and t ~= "" and t ~= c.text then
			comments.undecorate(c.id)
			comments.edit(c.id, t)
			comments.decorate(c.id)
		end
		if on_done then
			on_done()
		end
	end)
end

local function jump(c)
	if c.file == "" then
		return
	end
	vim.cmd("edit " .. vim.fn.fnameescape(c.file))
	vim.api.nvim_win_set_cursor(0, { c.start_line, 0 })
end

function M.list_comments()
	local list = comments.list()
	if #list == 0 then
		notify("no comments", vim.log.levels.INFO)
		return
	end
	ui.select(list, {
		prompt = "Comments",
		format_item = function(c)
			local range = c.start_line == c.end_line and tostring(c.start_line) or (c.start_line .. "-" .. c.end_line)
			return ("%s:%s  💬 %s"):format(vim.fn.fnamemodify(c.file, ":t"), range, c.text)
		end,
	}, function(c)
		if not c then
			return
		end
		ui.select({ "Jump", "Edit", "Delete" }, { prompt = "Comment action" }, function(action)
			if action == "Jump" then
				jump(c)
			elseif action == "Edit" then
				M.edit_comment(c, M.list_comments)
			elseif action == "Delete" then
				comments.delete(c.id)
				M.list_comments()
			end
		end)
	end)
end

-- Delivery funnel for annotations/references: same-tab + project routing like
-- ask(), picker when ambiguous; blocked targets refuse (send-text into a
-- dialog would type at it). submit=false pastes WITHOUT Enter (staging).
-- No same-tab agent at all: annotations launch one and deliver (a busy agent
-- is NOT a reason to create — routing below handles it); allow_launch=false
-- (refs) keeps the old warn-only behavior.
function M._deliver(path, build_payload, submit, on_sent, allow_launch)
	if vim.env.HERDR_ENV ~= "1" then
		notify("not inside a herdr pane", vim.log.levels.WARN)
		return
	end
	herdr.agents(function(list)
		if not list then
			return
		end
		local here = vim.tbl_filter(function(a)
			return a.same_tab
		end, list)
		if #here == 0 then
			if allow_launch == false then
				notify("no agent in this tab; start one with :HerdrAskNew", vim.log.levels.WARN)
				return
			end
			-- No same-tab agent at all: launch one in the file's project and
			-- deliver to it. (An agent that exists but is busy is NOT a reason to
			-- create — that case falls through to the routing below.)
			local c = cfg()
			local kind = agents.get_default_kind(c.kind)
			local git = context.git_info(path)
			local cwd = context.launch_cwd(path, c.cwd, git)
			local payload = build_payload({ cwd = cwd, kind = kind, status = "idle" })
			local function launch()
				-- Launch fresh, wait idle, then submit (prompt) or stage (send-text).
				-- The payload goes through agent prompt / pane send-text, which
				-- encode arbitrary text safely — NOT `agent start -- <args>`
				-- (herdr shell-encodes those and rejects code fences/newlines).
				spawn_agent(kind, cwd, nil, function(ok, name, pane_id)
					if not ok then
						return
					end
					local a = { cwd = cwd, kind = kind, pane_id = pane_id, name = name, status = "idle" }
					local fn = submit and herdr.prompt or herdr.send_text
					fn(pane_id, payload, function(ok2)
						if ok2 then
							if submit and c.resume then
								sessions.record(path, kind, { pane_id = pane_id, name = name }, git)
							end
							on_sent(a, payload)
						end
					end)
				end)
			end
			if submit and c.confirm then
				ui.preview(
					("new %s agent · %s"):format(kind, vim.fn.fnamemodify(cwd, ":~")),
					vim.split(payload, "\n"),
					function(choice)
						if choice == "submit" then
							launch()
						end
					end
				)
			else
				launch()
			end
			return
		end
		local git = context.git_info(path)
		local root = git and git.root or nil
		local mine = vim.tbl_filter(function(a)
			return context.project_match(path, root, a.cwd)
		end, here)
		local pool = #mine > 0 and mine or here
		local function send(a)
			local payload = build_payload(a)
			local function dispatch()
				local fn = submit and herdr.prompt or herdr.send_text
				fn(a.pane_id, payload, function(ok)
					if ok then
						on_sent(a, payload)
					end
				end)
			end
			if submit and cfg().confirm then
				local title = ("→ %s · %s · %s"):format(a.kind, a.status, a.pane_id)
				ui.preview(title, vim.split(payload, "\n"), function(choice)
					if choice == "submit" then
						dispatch()
					end
				end)
			else
				dispatch()
			end
		end
		local function pick(cands, busy)
			ui.select(cands, {
				prompt = busy and "No ready agent — pick a target" or "Send to agent",
				format_item = function(a)
					local mark = a.status == "blocked" and "🚫 " or (busy and "⏳ " or "")
					local foreign = #mine == 0 and "⚠ " or ""
					return mark .. foreign .. ui.display_agent(a)
				end,
			}, function(choice)
				if not choice then
					return
				end
				if choice.status == "blocked" then
					notify(("agent %s is blocked at a dialog; pick another target"):format(choice.pane_id), vim.log.levels.WARN)
					pick(cands, busy)
				else
					send(choice)
				end
			end)
		end
		local ready = herdr.ready(pool)
		if #ready == 1 then
			send(ready[1])
		elseif #ready > 1 then
			pick(ready, false)
		else
			pick(pool, true)
		end
	end)
end

function M.send_all(opts)
	opts = opts or {}
	local list = comments.list()
	if #list == 0 then
		notify("no comments to send", vim.log.levels.INFO)
		return
	end
	local items = {}
	for _, c in ipairs(list) do
		items[#items + 1] = { comment = c, snippet = comments.snippet(c.id) }
	end
	local git = context.git_info(list[1].file)
	local header = git and ("repo: %s, branch: %s"):format(git.root_name, git.branch) or nil
	M._deliver(list[1].file, function(a)
		return comments.format(items, { header_context = header, cwd = a.cwd })
	end, opts.submit == true, function(a)
		if cfg().clear_after_send then
			for _, c in ipairs(list) do
				comments.delete(c.id)
			end
		end
		notify(("sent %d comment(s) → %s (%s)"):format(#list, a.kind, a.pane_id))
	end)
end

-- Bare file:line citation pasted at the agent's input cursor (never submits),
-- so it lands mid-message. Pending comments are untouched.
function M.ref_range(l1, l2)
	local bufnr = vim.api.nvim_get_current_buf()
	local file = vim.api.nvim_buf_get_name(bufnr)
	if file == "" then
		notify("buffer has no file to reference", vim.log.levels.WARN)
		return
	end
	local item = { file = file, start_line = l1, end_line = l2 }
	M._deliver(file, function(a)
		return comments.format_ref(item, { cwd = a.cwd })
	end, false, function(_, payload)
		notify("referenced " .. vim.trim(payload))
		if vim.bo[bufnr].modified then
			notify("buffer has unsaved changes — the agent reads the file on disk", vim.log.levels.WARN)
		end
	end, false)
end

function M.ref_line()
	local l = vim.api.nvim_win_get_cursor(0)[1]
	M.ref_range(l, l)
end

function M.ref_selection()
	if context.visual_active() then
		context.exit_visual()
	end
	local span = context.visual_span()
	if not span then
		notify("no visual selection", vim.log.levels.WARN)
		return
	end
	M.ref_range(span.l1, span.l2)
end

-- Statusline component: pending annotation count ("" when none).
function M.statusline()
	local n = comments.count()
	return n == 0 and "" or ("● " .. n)
end

return M