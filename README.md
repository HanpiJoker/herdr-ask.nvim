# herdr-ask.nvim

> 🤖 **AI-developed**: this plugin was designed, implemented and tested by AI
> coding agents (opencode running in herdr panes), directed and reviewed by a
> human. See [AI development](#ai-development) and the [review report](#review-report).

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

## Usage

Full manual inside Neovim: **`:help herdr-ask`** (lazy.nvim generates help tags
on install; otherwise run `:helptags ALL` once). Jump directly with
`:help :HerdrAsk`, `:help herdr-ask-config`, `:help herdr-ask-watch`,
`:help herdr-ask-troubleshooting`.

### Quick start

1. Inside a herdr pane, stand on a line (or select code in Visual mode).
2. `<leader>aa` (or `:HerdrAsk`) → type a question (empty = context only).
3. Review the payload in the preview float: `<CR>`/`y` send, `e` edit, `q` cancel.

No agent in this project? One is launched automatically in the file's git root
(unfocused split — your cursor stays in Neovim).

### Asking

| what | how |
|---|---|
| current line | `<leader>aa` (n-mode) or `:HerdrAsk` |
| visual selection | `<leader>aa` (x-mode) — charwise/linewise/blockwise; single-line charwise keeps exact columns |
| line range | `:10,20HerdrAsk` |
| always a new agent | `<leader>an` or `:HerdrAskNew [kind]` (opencode, codex, claude, gemini, pi, grok, qwen) |
| explicit pane | `:lua require("herdr-ask").ask({ target = "wJ:p3" })` |

Resolution order: workspace → project (same git root / file inside agent cwd)
→ ready-only (idle/done; blocked never auto-picked) → lone agent → lone
same-tab agent → picker (busy ⏳, blocked 🚫, plus "New agent…"). A blocked
target or a not-ready timeout never drops your question: alternatives or a
retry are offered.

### Watching agent edits

| what | how |
|---|---|
| live change feed | `<leader>hw` / `:HerdrChanges` — `<CR>` jump to first changed line, `d` diff review, `q` close |
| diff review of a file | `:HerdrDiff [file]` — snapshot before the agent's first edit vs live file, native side-by-side; `]c`/`[c` hunks, `q` close (your own `q` mappings are restored) |
| highlights / notifications | automatic on every external change (`+a -r`, DiffAdd/Change/Delete for 10s) |
| unsaved buffer | never clobbered — a ⚠ conflict is recorded instead |

Saving a file takes ownership: the review baseline resets.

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
| `wait_timeout` | `60000` | idle wait after `agent_not_ready` (question kept on timeout) |
| `watch` | `{enabled=true, debounce_ms=150, interval=500, highlight_ms=10000, notify=true, feed_width=48, autoread=true}` | live file sync + change visibility + diff review |

Per-option help: `:help herdr-ask-config`.

## Implementation map

Feature → code (pure Lua, ~1,300 lines + tests):

| feature | implementation |
|---|---|
| commands / gating | `plugin/herdr-ask.lua` — `HERDR_ENV` + Neovim 0.11 guards; watch commands registered by `watch.setup` |
| ask flow, routing, policies | `lua/herdr-ask/init.lua` — `ask()` → `_route()` (project → status → uniqueness → picker) → `_confirm_send()` / `_launch()`; blocked/wait-timeout recovery; concurrent-launch name reservation |
| selection & payload | `lua/herdr-ask/context.lua` — `capture()`, `visual_span()` (`getregionpos`, byte columns), `exit_visual()` (x-mode mark commit), `payload()`, `shorten()` (`vim.fs.relpath`), cached `git_root()` / `project_match()` |
| herdr CLI backend | `lua/herdr-ask/herdr.lua` — async `vim.system` + JSON (`run/agents/resolve/ready/unique_name/split/start/wait_idle/prompt/pane_close`); expected errors quiet, no payload leak in notifications |
| preview & picker | `lua/herdr-ask/ui.lua` — payload preview float, `vim.ui.select` passthrough, agent labels with name |
| live watch | `lua/herdr-ask/watch.lua` — per-directory `fs_event` + stat fingerprint + persistent debounce timer, `fs_poll` fallback in a separate timer slot; baseline seeded on buffer attach; race-safe reload (stat before/after `checktime`); single histogram `vim.diff` for highlights + counts; per-buffer highlight timers; conflict protection; live feed; snapshot diff review with temporary/restored `q` mappings; full teardown on `stop()` |
| tests | `tests/run.lua` (unit + real-key x-mapping regression), `tests/watch.lua` (24 integration checks), `tests/e2e.lua` (5 live agent paths) |

## Review report

Multi-seat code review (2026-12-24), all findings verified against code and
live experiments before acceptance:

- **Process**: four parallel read-only review seats — correctness/edge cases,
  design/architecture, performance/simplification, packaging/delivery — plus a
  council synthesis. Every claim was checked against the source, the local
  Neovim runtime/source tags, or a probe before being accepted.
- **Fixed** (commit `46885e7`):
  - *x-mode capture*: Visual mode ended before capture (`feedkeys "nx"`,
    Select modes covered) — previously the previous/empty selection was sent.
  - *watch correctness*: baseline seeded on buffer attach (first edit after
    `:edit` no longer missed); race-safe reload (stat before+after `checktime`,
    retry on instability); review `q` mappings temporary and restored on every
    close route (macro recording no longer hijacked); one diff for highlights
    and counts; per-buffer highlight-timer cancellation; persistent debounce
    timer + separate poll slot; watches reconciled on write/rename; commands
    gated on `watch.setup`; `autoread` opt-out and restored on stop.
  - *never lose a question*: blocked agents never auto-picked and fall back to
    the picker; `wait_idle` timeout keeps the payload with a retry offer;
    aborted launches close their pane; concurrent launches reserve names.
  - *performance*: `git_root` cached per directory (timeouts not memoized),
    cheap containment check before any subprocess, git info computed once per
    ask (was 5+N sync git waits, worst case ~26 s freeze on a hung FS).
  - *packaging*: minimum Neovim bumped to 0.11 with a load-time guard
    (`getregionpos`/`vim.fs.relpath` are 0.11+), README/help aligned, help
    tags, `.gitignore`.
- **Rejected seat claims** (evidence over confidence):
  - "`vim.fs.relpath` arguments reversed" — wrong: the signature is
    `relpath(base, target)`; unit tests and live e2e confirm relative paths.
  - "`wait()` timeout orphans git processes" — wrong on this build: the child
    is killed (`code=124, signal=15`); the real issue (timeout ≠ non-repo) is
    handled by not memoizing timeouts.
  - merged `rev-parse --show-toplevel --abbrev-ref HEAD` — unsafe in unborn
    repos (exit 128 where root-only succeeds); kept separate.
  - multiline reference format `file:10:3-12:5` — overridden by herdr-nvim
    reference semantics: multiline selections drop columns (`file:10-12`).
- **Verification evidence**: unit tests ALL PASS (incl. red/green x-mode
  regression), watch integration 24/24, live e2e 5/5 against real herdr agents
  (delegate, explicit target, picker, charwise columns confirmed agent-side,
  unborn foreign repo); clean-room lazy.nvim install from GitHub verified.
- **Not yet live-verified** (code paths statically checked): `fs_poll`
  fallback under real inotify exhaustion, `on_busy=new/queue` against genuinely
  busy agents, `:HerdrDiff` under a real interactive UI.

## Diagnostics

`:checkhealth herdr-ask` checks the herdr environment (`HERDR_ENV`, pane/tab/
workspace ids), Neovim >= 0.11, the herdr CLI (presence, version >= 0.7.5,
server reachability), git, fs_event availability and the active watch backend,
and validates your configuration.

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
commit history reflects that iterative, verified process. The
[review report](#review-report) above documents the multi-seat review of the
finished plugin, including which reviewer claims were rejected by evidence.

It is, fittingly, a tool for the workflow that produced it: asking herdr
agents about code from Neovim.

## License

MIT — see [LICENSE](LICENSE).