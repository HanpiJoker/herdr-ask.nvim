-- Commands only exist inside herdr; the lazy.nvim spec also gates the whole
-- plugin on HERDR_ENV, this guard keeps bare-runtime loads safe too.
if vim.env.HERDR_ENV ~= "1" then
	return
end
if vim.g.loaded_herdr_ask then
	return
end
vim.g.loaded_herdr_ask = true

vim.api.nvim_create_user_command("HerdrAsk", function(o)
	require("herdr-ask").ask(o.range > 0 and { range = { o.line1, o.line2 } } or {})
end, { range = true, desc = "Ask a herdr agent about the current line / range" })

vim.api.nvim_create_user_command("HerdrChanges", function()
	require("herdr-ask.watch").toggle_feed()
end, { desc = "Toggle the live feed of external (agent) file changes" })

vim.api.nvim_create_user_command("HerdrDiff", function(o)
	local buf = o.args ~= "" and vim.fn.bufnr(o.args) or nil
	require("herdr-ask.watch").review(buf ~= -1 and buf or nil)
end, { nargs = "?", complete = "file", desc = "Review agent changes to a file as a native diff" })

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