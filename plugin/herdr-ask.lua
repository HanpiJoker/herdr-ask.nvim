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
	require("herdr-ask").ask(o.range > 0 and { range = { o.line1, o.line2 } } or {})
end, { range = true, desc = "Ask a herdr agent about the current line / range" })

-- :HerdrChanges / :HerdrDiff are registered by watch.setup (and removed by
-- watch.stop): they only work while the watch is enabled.

vim.api.nvim_create_user_command("HerdrAskNew", function(o)
	require("herdr-ask").ask({
		new = true,
		kind = o.args ~= "" and o.args or nil,
		range = o.range > 0 and { o.line1, o.line2 } or nil,
	})
end, {
	nargs = "?",
	range = true,
	complete = function()
		return { "opencode", "codex", "claude", "gemini", "pi", "grok", "qwen" }
	end,
	desc = "Start a new herdr agent and ask about the current line / range",
})