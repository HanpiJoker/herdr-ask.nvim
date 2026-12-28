-- Commands only exist inside herdr; the lazy.nvim spec also gates the whole
-- plugin on HERDR_ENV, this guard keeps bare-runtime loads safe too.
if vim.env.HERDR_ENV ~= "1" then
	return
end
if vim.g.loaded_herdr_ask then
	return
end
vim.g.loaded_herdr_ask = true

if vim.fn.has("nvim-0.11") ~= 1 then
	vim.notify("herdr-ask: requires Neovim >= 0.11 (getregionpos, vim.fs.relpath)", vim.log.levels.ERROR)
	return
end

vim.api.nvim_create_user_command("HerdrAsk", function(o)
	local opts = o.range > 0 and { range = { o.line1, o.line2 } } or {}
	if o.args ~= "" then
		opts.question = o.args
	end
	require("herdr-ask").ask(opts)
end, {
	range = true,
	nargs = "*",
	complete = function(arglead)
		local ask = require("herdr-ask")
		local c = ask.get_config()
		return require("herdr-ask.skills").complete(c and c.kind or "opencode", vim.api.nvim_buf_get_name(0))(
			arglead,
			"",
			0
		)
	end,
	desc = "Ask a herdr agent about the current line / range (args prefill the question; / and @ complete)",
})

-- :HerdrChanges / :HerdrDiff are registered by watch.setup (and removed by
-- watch.stop): they only work while the watch is enabled.

vim.api.nvim_create_user_command("HerdrAskNew", function(o)
	-- args: [kind] [direction=auto|right|down|ask] — direction overrides the
	-- setup default for this launch only (auto heuristic included).
	local kind, direction
	for _, w in ipairs(vim.split(o.args, "%s+")) do
		local d = w:match("^direction=(%a+)$")
		if d then
			direction = d
		elseif w ~= "" then
			kind = w
		end
	end
	require("herdr-ask").ask({
		new = true,
		kind = kind,
		direction = direction,
		range = o.range > 0 and { o.line1, o.line2 } or nil,
	})
end, {
	nargs = "?",
	range = true,
	complete = function(arglead)
		if vim.startswith(arglead, "direction=") then
			return { "direction=auto", "direction=right", "direction=down", "direction=ask" }
		end
		local agents = require("herdr-ask.agents")
		return vim.tbl_filter(function(k)
			return vim.fn.executable(agents.executable(k)) == 1
		end, agents.STATIC_KINDS)
	end,
	desc = "Start a new herdr agent and ask about the current line / range",
})

-- :HerdrAgent switches the DEFAULT agent kind that ask launches (no pane is
-- started); :HerdrModel sets a kind's default model (and can restart a live
-- idle agent with session resume). Completion is synchronous: the static
-- kind list filtered by local executables (the picker queries the live CLI).
vim.api.nvim_create_user_command("HerdrAgent", function(o)
	-- nargs="?" passes quotes literally: `:HerdrAgent ""` must RESET to the
	-- setup default (documented). A bare no-arg call opens the picker, so the
	-- quoted-empty case is handled BEFORE the ""→nil collapse below.
	if o.args == '""' or o.args == "''" then
		require("herdr-ask").set_kind("")
		return
	end
	require("herdr-ask").set_kind(o.args ~= "" and o.args or nil)
end, {
	nargs = "?",
	complete = function()
		local agents = require("herdr-ask.agents")
		return vim.tbl_filter(function(k)
			return vim.fn.executable(agents.executable(k)) == 1
		end, agents.STATIC_KINDS)
	end,
	desc = "Set the default agent kind for new asks (picker; no launch)",
})

vim.api.nvim_create_user_command("HerdrHistory", function()
	require("herdr-ask").history()
end, { desc = "Pick a past ask prompt and re-ask it (prefilled, editable)" })

vim.api.nvim_create_user_command("HerdrModel", function(o)
	local args = vim.split(o.args, "%s+", { trimempty = true })
	require("herdr-ask").change_model(args[1], args[2])
end, {
	nargs = "*",
	complete = function(arglead, cmdline)
		local words = vim.split(cmdline, "%s+", { trimempty = true })
		if #words <= 1 or (#words == 2 and arglead ~= "") then
			return require("herdr-ask.agents").STATIC_KINDS
		end
		return {}
	end,
	desc = "Set a kind's default model; optionally restart a live idle agent with resume",
})

-- Annotations (herdr-nvim workflow): comment spans, review the list, then
-- paste (staging) or submit them all as one numbered review list; :HerdrRef
-- pastes a bare file:line citation at the agent's input cursor.
vim.api.nvim_create_user_command("HerdrComment", function(o)
	require("herdr-ask").comment_range(o.line1, o.line2)
end, { range = true, desc = "Annotate the current line / range for the agent" })

vim.api.nvim_create_user_command("HerdrComments", function()
	require("herdr-ask").list_comments()
end, { desc = "List annotations (jump / edit / delete)" })

vim.api.nvim_create_user_command("HerdrSend", function()
	require("herdr-ask").send_all({ submit = false })
end, { desc = "Paste all annotations into the agent's input (no submit)" })

vim.api.nvim_create_user_command("HerdrSubmit", function()
	require("herdr-ask").send_all({ submit = true })
end, { desc = "Submit all annotations to the agent as a review list" })

vim.api.nvim_create_user_command("HerdrRef", function(o)
	require("herdr-ask").ref_range(o.line1, o.line2)
end, { range = true, desc = "Paste a file:line reference at the agent's input cursor" })
