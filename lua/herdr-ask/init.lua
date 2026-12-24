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
	watch = {
		enabled = true, -- live-sync buffers while agents edit files on disk
		debounce_ms = 150, -- trailing debounce for fs_event bursts
		interval = 500, -- fs_poll fallback interval (ms)
		highlight_ms = 10000, -- changed-line highlight lifetime
		notify = true, -- notify +a -r on each external change
		feed_width = 48, -- :HerdrChanges sidebar width
	},
}

local config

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
		-- session context; sending there pollutes both sides.
		local git = context.git_info(ctx.path)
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
			local a = herdr.resolve(mine)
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
			return (busy and "⏳ " or "") .. ui.display_agent(x)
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

-- Existing agent: review payload, then submit.
function M._confirm_send(opts, ctx, msg, agent)
	if agent.status == "blocked" then
		notify(("agent %s is blocked at a dialog; inspect it first"):format(agent.pane_id), vim.log.levels.WARN)
		return
	end
	local git = context.git_info(ctx.path)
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
function M._launch(opts, ctx, msg)
	local c = cfg()
	local kind = opts.kind or c.kind
	local cwd = context.launch_cwd(ctx.path, c.cwd)
	local git = context.git_info(ctx.path)
	local payload, loc = context.payload(ctx, msg, cwd, git)
	local function do_launch()
		notify(("starting %s agent in %s …"):format(kind, cwd))
		herdr.split({ direction = c.direction, ratio = c.ratio, cwd = cwd }, function(pane_id)
			if not pane_id then
				return -- split already reported the error
			end
			herdr.agents(function(list)
				local name = herdr.unique_name(list, "ask")
				herdr.start(name, kind, pane_id, function(ok, err)
					if ok then
						M._submit_new(name, kind, pane_id, payload, loc)
						return
					end
					local code = err and err.error and err.error.code or ""
					if tostring(code):find("not_ready") then
						-- name stays reserved; wait for idle, then submit
						herdr.wait_idle(name, c.wait_timeout, function(ok2)
							if ok2 then
								M._submit_new(name, kind, pane_id, payload, loc)
							else
								notify(("agent %s not ready; inspect pane %s"):format(name, pane_id), vim.log.levels.WARN)
							end
						end)
					else
						notify(("agent start failed; pane %s left open for inspection"):format(pane_id), vim.log.levels.ERROR)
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