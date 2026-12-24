-- herdr-ask: ask a herdr agent about the code you are looking at.
--
-- Target resolution follows herdr-nvim (workspace scope, same-tab preference,
-- picker when ambiguous); launching follows herdr-context's delegate flow
-- (unfocused split in the file's repo → agent start with a unique name →
-- agent prompt). Pure Lua against the herdr TUI CLI, no dependencies.
local context = require("herdr-ask.context")
local herdr = require("herdr-ask.herdr")
local ui = require("herdr-ask.ui")

local M = {}

local defaults = {
	kind = "opencode", -- default kind for new agents (:HerdrAskNew [kind] overrides)
	direction = "right", -- split direction for new agent panes
	ratio = nil, -- split ratio (nil = herdr default)
	cwd = "git_root", -- git_root | file_dir | cwd
	confirm = true, -- preview the payload before submitting
	on_busy = "ask", -- when no agent is ready: ask (picker) | new (launch) | queue (send anyway)
	on_foreign = "new", -- when no agent works in this project: new (launch) | ask (picker incl. foreign)
	wait_timeout = 60000, -- wait for idle after agent_not_ready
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

-- ask(opts):
--   opts.visual  capture the last visual selection (x-mode mappings)
--   opts.range   {l1, l2} command range
--   opts.new     force a new agent
--   opts.kind    kind for the new agent
--   opts.target  explicit pane id (skips resolution)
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
	vim.ui.input({ prompt = "Ask agent (empty = context only): " }, function(msg)
		if msg == nil then
			return -- cancelled
		end
		M._route(opts, ctx, msg)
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
		-- Project-scoped: an agent in another repo/directory has a different
		-- session context; sending there pollutes both sides. Git info is
		-- computed once per ask and threaded through ctx.git.
		local git = context.git_info(ctx.path)
		ctx.git = git
		local root = git and git.root or nil
		local mine = vim.tbl_filter(function(a)
			return context.project_match(ctx.path, root, a.cwd)
		end, list)
		if #mine == 0 then
			if cfg().on_foreign == "ask" and #list > 0 then
				M._pick_foreign(opts, ctx, msg, list)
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

-- No agent in this project; offer foreign agents (explicit, marked) or new.
function M._pick_foreign(opts, ctx, msg, list)
	local items = vim.list_extend({}, list)
	items[#items + 1] = { new = true }
	ui.select(items, {
		prompt = "No agent in this project — send elsewhere or start new?",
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
			vim.ui.input({ prompt = "Ask agent: ", default = msg }, function(m2)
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
local function wait_and_submit(name, kind, pane_id, payload, loc, timeout)
	herdr.wait_idle(name, timeout, function(ok)
		pending_names[name] = nil
		if ok then
			M._submit_new(name, kind, pane_id, payload, loc)
			return
		end
		notify(("agent %s not ready after %ds"):format(name, math.floor(timeout / 1000)), vim.log.levels.WARN)
		ui.select({ "Wait again", "Give up (pane stays open)" }, {
			prompt = ("Agent %s not ready — your question is kept"):format(name),
		}, function(choice)
			if choice == "Wait again" then
				wait_and_submit(name, kind, pane_id, payload, loc, timeout)
			end
		end)
	end)
end

function M._launch(opts, ctx, msg)
	local c = cfg()
	local kind = opts.kind or c.kind
	local git = ctx.git or context.git_info(ctx.path)
	local cwd = context.launch_cwd(ctx.path, c.cwd, git)
	local payload, loc = context.payload(ctx, msg, cwd, git)
	local function do_launch()
		notify(("starting %s agent in %s …"):format(kind, cwd))
		herdr.split({ direction = c.direction, ratio = c.ratio, cwd = cwd }, function(pane_id)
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
				herdr.start(name, kind, pane_id, function(ok, code)
					if ok then
						pending_names[name] = nil
						M._submit_new(name, kind, pane_id, payload, loc)
						return
					end
					if tostring(code):find("not_ready") then
						-- name stays reserved in the CLI; wait for idle, then submit
						wait_and_submit(name, kind, pane_id, payload, loc, c.wait_timeout)
					else
						pending_names[name] = nil
						notify(
							("agent start failed (%s); pane %s left open for inspection"):format(
								code ~= "" and code or "error",
								pane_id
							),
							vim.log.levels.ERROR
						)
					end
				end)
			end)
		end)
	end
	if not c.confirm then
		do_launch()
		return
	end
	local title = ("new %s agent · split %s · %s"):format(kind, c.direction, vim.fn.fnamemodify(cwd, ":~"))
	ui.preview(title, vim.split(payload, "\n"), function(choice)
		if choice == "submit" then
			do_launch()
		elseif choice == "edit" then
			vim.ui.input({ prompt = "Ask agent: ", default = msg }, function(m2)
				if m2 == nil then
					return
				end
				M._launch(opts, ctx, m2)
			end)
		end
	end)
end

function M._submit_new(name, kind, pane_id, payload, loc)
	herdr.prompt(name, payload, function(ok)
		if ok then
			notify(("sent %s → %s (%s, %s)"):format(loc, name, kind, pane_id))
		end
	end)
end

return M