-- Headless unit tests: nvim -l tests/split.lua   (from the plugin root)
-- Auto split-direction heuristic (pure) + resolution wiring into _launch:
-- neighbor occupation, size thresholds, aspect, zoomed/missing fallbacks,
-- per-call override, "ask" picker (choose + cancel).
local root = vim.fn.getcwd()
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

vim.env.XDG_DATA_HOME = vim.fn.tempname()
vim.fn.mkdir(vim.env.XDG_DATA_HOME, "p")

local ask = require("herdr-ask")
local herdr = require("herdr-ask.herdr")

local failures = 0
local function check(name, ok, detail)
	if ok then
		print("PASS " .. name)
	else
		failures = failures + 1
		print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
	end
end

local function rect(x, y, w, h)
	return { x = x, y = y, width = w, height = h }
end
local a = { min_cols = 60, min_rows = 12, aspect = 2.0, fallback = "right" }

-- pure heuristic
check("auto: half-screen tall -> down", ask._auto_direction(rect(0, 0, 94, 79), rect(0, 0, 94, 79), a) == "down")
check("auto: wide full tab -> right", ask._auto_direction(rect(0, 0, 188, 50), rect(0, 0, 188, 50), a) == "right")
check(
	"auto: right neighbor -> down even when wide",
	ask._auto_direction(rect(0, 0, 120, 50), rect(0, 0, 188, 50), a) == "down"
)
check(
	"auto: bottom neighbor only -> right",
	ask._auto_direction(rect(0, 0, 150, 40), rect(0, 0, 150, 79), a) == "right"
)
check("auto: too small both axes -> fallback", ask._auto_direction(rect(0, 0, 80, 20), rect(0, 0, 80, 20), a) == "right")
check(
	"auto: fallback configurable",
	ask._auto_direction(rect(0, 0, 80, 20), rect(0, 0, 80, 20), vim.tbl_extend("force", a, { fallback = "down" })) == "down"
)
check(
	"auto: ratio checks smaller side",
	ask._auto_direction(rect(0, 0, 188, 50), rect(0, 0, 188, 50), a, 0.3) == "down"
)
check(
	"auto: borderline aspect prefers down",
	ask._auto_direction(rect(0, 0, 130, 79), rect(0, 0, 130, 79), a) == "down"
)

-- resolution wiring: _launch -> resolve_direction -> herdr.split opts
do
	local saved = {
		split = herdr.split,
		layout = herdr.layout,
		agents = herdr.agents,
		start = herdr.start,
		prompt = herdr.prompt,
		select = vim.ui.select,
		pane = vim.env.HERDR_PANE_ID,
		tab = vim.env.HERDR_TAB_ID,
		env = vim.env.HERDR_ENV,
	}
	vim.env.HERDR_ENV, vim.env.HERDR_TAB_ID, vim.env.HERDR_PANE_ID = "1", "t1", "w1:p1"
	local split_opts
	herdr.split = function(o, cb)
		split_opts = o
		cb("p9")
	end
	herdr.agents = function(cb)
		cb({})
	end
	herdr.start = function(_, _, _, cb)
		cb(true, nil)
	end
	herdr.prompt = function(_, _, cb)
		cb(true)
	end
	ask.setup({ watch = { enabled = false }, confirm = false })
	local function lctx()
		return { path = root .. "/README.md", ft = "markdown", l1 = 1, l2 = 1, text = { "x" } }
	end
	local function lay(panes, zoomed)
		return { zoomed = zoomed or false, area = rect(0, 0, 188, 50), panes = panes }
	end
	local me = { { pane_id = "w1:p1", rect = rect(0, 0, 120, 50) } }

	herdr.layout = function(cb)
		cb(lay(me))
	end
	split_opts = nil
	ask._launch({}, lctx(), "q")
	check("resolve: auto picks down for right neighbor", split_opts and split_opts.direction == "down", vim.inspect(split_opts))

	herdr.layout = function(cb)
		cb(lay(me, true))
	end
	split_opts = nil
	ask._launch({}, lctx(), "q")
	check("resolve: zoomed falls back", split_opts and split_opts.direction == "right", vim.inspect(split_opts))

	herdr.layout = function(cb)
		cb(lay({ { pane_id = "other", rect = rect(0, 0, 120, 50) } }))
	end
	split_opts = nil
	ask._launch({}, lctx(), "q")
	check("resolve: own pane missing falls back", split_opts and split_opts.direction == "right", vim.inspect(split_opts))

	herdr.layout = function(cb)
		cb(nil)
	end
	split_opts = nil
	ask._launch({}, lctx(), "q")
	check("resolve: query failure falls back", split_opts and split_opts.direction == "right", vim.inspect(split_opts))

	herdr.layout = function()
		error("layout must not be called for explicit directions")
	end
	split_opts = nil
	ask._launch({ direction = "down" }, lctx(), "q")
	check("resolve: per-call override skips layout", split_opts and split_opts.direction == "down", vim.inspect(split_opts))

	ask.setup({ watch = { enabled = false }, confirm = false, direction = "right" })
	split_opts = nil
	ask._launch({}, lctx(), "q")
	check("resolve: explicit setup direction passes through", split_opts and split_opts.direction == "right", vim.inspect(split_opts))

	ask.setup({ watch = { enabled = false }, confirm = false, direction = "ask" })
	vim.ui.select = function(_, _, cb)
		cb("down")
	end
	split_opts = nil
	ask._launch({}, lctx(), "q")
	check("resolve: ask picker choice reaches split", split_opts and split_opts.direction == "down", vim.inspect(split_opts))

	vim.ui.select = function(_, _, cb)
		cb(nil)
	end
	split_opts = nil
	ask._launch({}, lctx(), "q")
	check("resolve: ask cancel aborts launch", split_opts == nil, vim.inspect(split_opts))

	herdr.split, herdr.layout, herdr.agents = saved.split, saved.layout, saved.agents
	herdr.start, herdr.prompt, vim.ui.select = saved.start, saved.prompt, saved.select
	vim.env.HERDR_PANE_ID, vim.env.HERDR_TAB_ID, vim.env.HERDR_ENV = saved.pane, saved.tab, saved.env
	ask.setup({ watch = { enabled = false } })
end

if failures > 0 then
	print(("split: %d FAILURES"):format(failures))
	vim.cmd("cq")
else
	print("split: ALL PASS")
end