# herdr-ask.nvim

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
- **Payload**: `path:line[:col-col]` reference + exact selection in a fence +
  unsaved-buffer note + `repo @ branch`; preview float before submit
  (`<CR>`/`y` send, `e` edit message, `q` cancel).

Agents run in herdr panes, not inside Neovim terminals, so herdr keeps full
lifecycle visibility. Pure Lua, no dependencies; refuses to act outside
`HERDR_ENV=1`.

## Install (lazy.nvim)

```lua
local inside_herdr = vim.env.HERDR_ENV == "1"
{
  dir = "~/WorkSpace/herdr-ask.nvim",
  name = "herdr-ask.nvim",
  cond = inside_herdr, -- outside herdr, avante.nvim owns <leader>a
  cmd = { "HerdrAsk", "HerdrAskNew" },
  keys = {
    { "<leader>aa", function() require("herdr-ask").ask() end, mode = "n" },
    { "<leader>aa", function() require("herdr-ask").ask({ visual = true }) end, mode = "x" },
    { "<leader>an", function() require("herdr-ask").ask({ new = true }) end, mode = "n" },
    { "<leader>an", function() require("herdr-ask").ask({ new = true, visual = true }) end, mode = "x" },
  },
  opts = { kind = "opencode" },
}
```

`<leader>aa`/`<leader>an` deliberately reuse avante's ask/new-ask slots: the
config enables avante only outside herdr and this plugin only inside, so the
same muscle memory works in both worlds.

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

## Tests

```sh
nvim -l tests/run.lua    # headless unit tests (pure logic)
# live end-to-end inside a herdr pane (creates a real agent pane; close it after):
nvim --headless -l tests/e2e.lua
```

MIT.