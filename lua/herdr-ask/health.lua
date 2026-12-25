-- :checkhealth herdr-ask — environment, CLI, watch and configuration checks.
-- CLI probes are bounded synchronous waits (diagnostics only; the editing
-- flows stay async).
local M = {}

local MIN_NVIM = "0.11"
local MIN_HERDR = { 0, 7, 5 }

local function probe(argv, timeout_ms)
	local ok, sys = pcall(vim.system, argv, { text = true })
	if not ok then
		return nil, tostring(sys)
	end
	local r = sys:wait(timeout_ms or 3000)
	if r.code == 124 then
		return nil, "timed out"
	end
	return r
end

local function version_at_least(v, min)
	for i = 1, 3 do
		local a, b = v[i] or 0, min[i] or 0
		if a ~= b then
			return a > b
		end
	end
	return true
end

function M.check()
	local inside = vim.env.HERDR_ENV == "1"

	vim.health.start("herdr environment")
	if inside then
		vim.health.ok("inside a herdr pane (HERDR_ENV=1)")
	else
		vim.health.error("HERDR_ENV is not 1 — the plugin is inert outside herdr", {
			"Launch Neovim inside a herdr pane (herdr TUI).",
		})
	end
	local ids = { "HERDR_PANE_ID", "HERDR_TAB_ID", "HERDR_WORKSPACE_ID" }
	local missing = {}
	for _, k in ipairs(ids) do
		if not vim.env[k] or vim.env[k] == "" then
			missing[#missing + 1] = k
		end
	end
	if #missing == 0 then
		vim.health.ok("pane/tab/workspace ids present (target resolution fully scoped)")
	elseif inside then
		vim.health.warn("missing " .. table.concat(missing, ", "), {
			"Resolution degrades: workspace scope and same-tab preference need these ids.",
			"Normally set by herdr itself; check your herdr version.",
		})
	end

	vim.health.start("Neovim")
	if vim.fn.has("nvim-" .. MIN_NVIM) == 1 then
		vim.health.ok("Neovim " .. tostring(vim.version()) .. " (>= " .. MIN_NVIM .. ")")
	else
		vim.health.error("Neovim >= " .. MIN_NVIM .. " required (getregionpos, vim.fs.relpath)", {
			"Upgrade Neovim; the plugin refuses to load on older versions.",
		})
	end

	vim.health.start("herdr CLI")
	if vim.fn.executable("herdr") ~= 1 then
		vim.health.error("`herdr` not found in $PATH", {
			"Install the herdr TUI (https://herdr.dev/tui/) and make sure its CLI is on $PATH.",
		})
	else
		local r, err = probe({ "herdr", "--version" })
		if not r then
			vim.health.warn("`herdr --version` failed: " .. err)
		elseif r.code ~= 0 then
			vim.health.warn("`herdr --version` exited " .. r.code .. ": " .. vim.trim(r.stderr or ""))
		else
			local maj, min, pat = (r.stdout or ""):match("(%d+)%.(%d+)%.(%d+)")
			if not maj then
				vim.health.warn("unparseable version output: " .. vim.trim(r.stdout or ""))
			else
				local v = { tonumber(maj), tonumber(min), tonumber(pat) }
				local vs = table.concat(v, ".")
				if version_at_least(v, MIN_HERDR) then
					vim.health.ok("herdr " .. vs .. " (>= " .. table.concat(MIN_HERDR, ".") .. ")")
				else
					vim.health.error("herdr " .. vs .. " is too old (>= " .. table.concat(MIN_HERDR, ".") .. " required)", {
						"Run `herdr update`.",
					})
				end
			end
		end
		local lr = probe({ "herdr", "agent", "list" })
		if not lr or lr.code ~= 0 then
			vim.health.warn("`herdr agent list` failed — is the herdr server/TUI running?", {
				"Start herdr, then re-run :checkhealth herdr-ask.",
			})
		else
			local ok, d = pcall(vim.json.decode, lr.stdout or "")
			if not ok or type(d) ~= "table" then
				vim.health.warn("`herdr agent list` returned unparseable JSON")
			else
				local here = vim.env.HERDR_WORKSPACE_ID
				local n = 0
				for _, a in ipairs((d.result or {}).agents or {}) do
					if not here or a.workspace_id == here then
						n = n + 1
					end
				end
				vim.health.ok("herdr server reachable; " .. n .. " agent(s) in this workspace")
			end
		end
	end
	if vim.fn.executable("git") == 1 then
		vim.health.ok("git found (project routing by repo root)")
	else
		vim.health.warn("`git` not found", {
			"Project matching falls back to cwd containment; launches use the file's directory.",
		})
	end

	vim.health.start("File watch")
	local watch = require("herdr-ask.watch")
	local backend = watch.backend()
	if backend == "fs_event" then
		vim.health.ok("watch running (fs_event backend)")
	elseif backend == "fs_poll" then
		vim.health.warn("watch running via mtime polling (fs_event unavailable)", {
			"Works the same at watch.interval granularity; raise fs.inotify.max_user_watches to prefer events.",
		})
	else
		vim.health.info("watch not running (watch.enabled=false, or setup() not called yet)")
	end
	local uv = vim.uv or vim.loop
	local h = uv.new_fs_event()
	if h then
		h:close()
		vim.health.ok("libuv fs_event handles available")
	else
		vim.health.warn("cannot create fs_event handles; the watch will poll", {
			"Check inotify limits (fs.inotify.max_user_instances / max_user_watches).",
		})
	end
	if backend then
		vim.health.info("'autoread' is " .. (vim.o.autoread and "on" or "off") .. " (watch.autoread controls it)")
	end

	vim.health.start("Configuration")
	local config = require("herdr-ask").get_config()
	if not config then
		vim.health.info("setup() not called yet; defaults apply on first use")
		return
	end
	local enums = {
		on_busy = { "ask", "new", "queue" },
		on_foreign = { "new", "ask" },
		cwd = { "git_root", "file_dir", "cwd" },
		direction = { "right", "down", "auto", "ask" },
	}
	local bad = {}
	for key, allowed in pairs(enums) do
		if not vim.tbl_contains(allowed, config[key]) then
			bad[#bad + 1] = ("%s=%s (expected %s)"):format(key, tostring(config[key]), table.concat(allowed, "|"))
		end
	end
	if config.direction == "auto" then
		local a = config.auto_split
		if type(a) ~= "table" or type(a.min_cols) ~= "number" or type(a.min_rows) ~= "number"
			or type(a.aspect) ~= "number" or not vim.tbl_contains({ "right", "down" }, a.fallback) then
			bad[#bad + 1] = "auto_split (expected { min_cols, min_rows, aspect, fallback=right|down })"
		end
	end
	if #bad == 0 then
		vim.health.ok(
			("kind=%s direction=%s confirm=%s on_busy=%s on_foreign=%s cwd=%s watch.enabled=%s"):format(
				config.kind,
				config.direction,
				tostring(config.confirm),
				config.on_busy,
				config.on_foreign,
				config.cwd,
				tostring(config.watch.enabled)
			)
		)
	else
		for _, b in ipairs(bad) do
			vim.health.error("invalid option " .. b)
		end
	end
end

return M