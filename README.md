# herdr-ask.nvim

> 🤖 **AI-developed**: this plugin was designed, implemented and tested by AI
> coding agents (opencode running in herdr panes), directed and reviewed by a
> human. See [AI development](#ai-development) below.

Ask [herdr](https://herdr.dev/tui/) agents about the code you are looking at —
from Neovim, into real herdr panes.

- **Resolve**: project-scoped (same git root / file inside agent cwd), then
  status-aware (only idle/done auto-targeted), then lone workspace agent →
  lone same-tab agent → `vim.ui.select` picker (semantics from
  [herdr-nvim](https://github.com/ChmaraX/herdr-nvim)). All project agents busy
  → `on_busy`: `ask` (default, queue-or-new picker), `new`, `queue`. No agent
  in this project → `on_foreign`: `new` (default, launch in the file's git
  root) or `ask` (foreign agents marked ⚠ + new).
- **Delegate**: no agent fits, or `:HerdrAskNew [kind]` → unfocused split in the
  file's git root → `herdr agent start` with a unique name → `herdr agent prompt`
  (flow from [herdr-context](https://github.com/makyinmars/herdr-context.nvim)).
- **Payload**: `path:line[-line][:col-col]` reference (columns for single-line
  charwise spans; multiline selections send whole lines) + exact selection in a
  fence + unsaved-buffer note + `repo @ branch`; preview float before submit
  (`<CR>`/`y` send, `e` edit message, `q` cancel).
- **Live watch**: buffers auto-reload while agents edit — one libuv `fs_event`
  per directory (gitsigns/live-autoread pattern), stat-fingerprint filtered,
  debounced, atomic-write/rename safe, with mtime-poll fallback. Changed lines
  highlighted via `vim.diff`, `+a -r` notifications, gitsigns refresh;
  `:HerdrChanges` streams a live change feed (`<CR>` jumps, `d` diffs).
  `:HerdrDiff` opens a native side-by-side review of everything agents changed
  since your last save. Unsaved buffers are never clobbered — conflicts flagged.

Agents run in herdr panes, not inside Neovim terminals, so herdr keeps full
lifecycle visibility. Pure Lua, no dependencies; refuses to act outside
`HERDR_ENV=1`.

## Requirements

- Neovim >= 0.11 (`getregionpos`, `vim.fs.relpath`)
- [herdr](https://herdr.dev/tui/) TUI >= 0.7.5 with the `herdr` CLI in `$PATH`
- Neovim launched **inside a herdr pane** (`HERDR_ENV=1`); the plugin is inert
  outside herdr

## Install

Standard Neovim plugin layout (`lua/`, `plugin/`, `doc/`), no dependencies —
works with any plugin manager.

### lazy.nvim

```lua
local inside_herdr = vim.env.HERDR_ENV == "1"
{
  "HanpiJoker/herdr-ask.nvim",
  cond = inside_herdr, -- outside herdr, avante.nvim owns <leader>a
  event = "VeryLazy", -- start the file watch at startup, not on first keypress
  cmd = { "HerdrAsk", "HerdrAskNew", "HerdrChanges", "HerdrDiff" },
  keys = {
    { "<leader>aa", function() require("herdr-ask").ask() end, mode = "n" },
    { "<leader>aa", function() require("herdr-ask").ask({ visual = true }) end, mode = "x" },
    { "<leader>an", function() require("herdr-ask").ask({ new = true }) end, mode = "n" },
    { "<leader>an", function() require("herdr-ask").ask({ new = true, visual = true }) end, mode = "x" },
    { "<leader>hw", "<cmd>HerdrChanges<cr>", mode = "n" },
  },
  opts = { kind = "opencode" },
}
```

`<leader>aa`/`<leader>an` deliberately reuse avante's ask/new-ask slots: enable
avante only outside herdr and this plugin only inside, so the same muscle
memory works in both worlds.

### Other managers

Any manager that puts the repo on `runtimepath` works; then call
`require("herdr-ask").setup({ kind = "opencode" })` once at startup (inside
herdr). Examples:

```lua
-- mini.deps
MiniDeps.add("HanpiJoker/herdr-ask.nvim")
-- vim.pack (Neovim 0.12+)
vim.pack.add({ "https://github.com/HanpiJoker/herdr-ask.nvim" })
-- packer.nvim
use({ "HanpiJoker/herdr-ask.nvim", config = function() require("herdr-ask").setup({}) end })
```

## Config

| option | default | meaning |
|---|---|---|
| `kind` | `"opencode"` | default kind for new agents |
| `direction` | `"right"` | split direction |
| `ratio` | `nil` | split ratio (herdr default) |
| `cwd` | `"git_root"` | `git_root` \| `file_dir` \| `cwd` |
| `confirm` | `true` | payload preview before submit |
| `on_busy` | `"ask"` | no ready agent: `ask` \| `new` \| `queue` |
| `on_foreign` | `"new"` | no agent in this project: `new` \| `ask` |
| `wait_timeout` | `60000` | idle wait after `agent_not_ready` |
| `watch` | `{enabled=true, debounce_ms=150, interval=500, highlight_ms=10000, notify=true, feed_width=48, autoread=true}` | live file sync + change visibility + diff review |

## Tests

```sh
nvim -l tests/run.lua    # headless unit tests (pure logic)
nvim -l tests/watch.lua  # live watch (fs_event reload/rename/diff-review/conflict/feed)
# live end-to-end inside a herdr pane (creates real agent panes; close them after):
nvim --headless -l tests/e2e.lua
```

## AI development

This plugin was built by AI coding agents — [opencode](https://opencode.ai)
running in [herdr](https://herdr.dev/tui/) panes — under human direction and
review. The human set the goals and constraints; the agents researched
community implementations (herdr-nvim, herdr-context, gitsigns.nvim,
live-autoread.nvim, claudecode.nvim), wrote the code and tests, and verified
each change with headless unit/integration runs and live end-to-end tests
against real herdr agents. Every feature shipped with passing tests; the
commit history reflects that iterative, verified process.

It is, fittingly, a tool for the workflow that produced it: asking herdr
agents about code from Neovim.

## License

MIT — see [LICENSE](LICENSE).