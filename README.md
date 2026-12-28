# herdr-ask.nvim

**English** | [中文](README.zh-CN.md)

> 🤖 **AI-developed**: this plugin was designed, implemented and tested by AI
> coding agents (opencode running in herdr panes), directed and reviewed by a
> human. See [AI development](#ai-development) and the [review report](#review-report).

Ask [herdr](https://herdr.dev/tui/) agents about the code you are looking at —
from Neovim, into real herdr panes.

- **Resolve**: **same-tab only** (an agent in another tab is a different
  working context, even in the same repo), then project-scoped (same git root /
  file inside agent cwd), then status-aware (only idle/done auto-targeted),
  then lone agent → `vim.ui.select` picker. All project agents busy →
  `on_busy`: `ask` (default, queue-or-new picker), `new`, `queue`. No same-tab
  agent in this project → `on_foreign`: `new` (default, launch in the file's
  git root) or `ask` (same-tab foreign agents marked ⚠ + new).
- **Delegate**: no agent fits, or `:HerdrAskNew [kind]` → unfocused split in the
  file's git root → `herdr agent start` with a unique name → `herdr agent prompt`
  (flow from [herdr-context](https://github.com/makyinmars/herdr-context.nvim)).
- **Payload**: `path:line[-line][:col-col]` reference (columns for single-line
  charwise spans; multiline selections send whole lines) + exact selection in a
  fence + unsaved-buffer note + LSP diagnostics in the range + `repo @ branch`;
  preview float before submit (`<CR>`/`y` send, `e` edit message, `q` cancel).
- **Complete**: the ask input completes the agent's OWN slash commands and
  skills, read from its files (`.opencode/commands`, skills dirs,
  `.claude/commands`, `~/.codex/prompts`, `.gemini/commands`) — no template
  library of ours. `/name` commands, `@skill-id` skills (opencode spelling).
- **Annotate**: the herdr-nvim review workflow, merged in — comment lines or
  spans (extmark-anchored, sign-column rail + callout), review/edit/delete the
  list, then paste everything into the agent's input without submitting
  (`:HerdrSend`) or submit it as one numbered review list (`:HerdrSubmit`);
  `:HerdrRef` pastes a bare `file:line` citation mid-message.
- **Resume**: after a successful ask the agent's session id is recorded per
  project; a later ask with no live agent resumes that session instead of
  starting cold (opencode/claude/codex; per-kind argv overridable).
  `:HerdrAskNew` always starts fresh.
- **Prompt history**: every submitted question is recorded BEFORE routing
  (newest first, deduped, capped at 100, `history.json`) — a failed launch or
  send never costs the typed text. `<Up>`/`<Down>` in the ask input cycle past
  prompts (cycling back past the newest restores your draft);
  `:HerdrHistory` (`<leader>ah`) picks one and re-asks it prefilled/editable.
- **Default kind & models**: `:HerdrAgent` (`<leader>aA`) switches the DEFAULT
  agent kind that new asks launch — a picker of kinds the running herdr server
  supports AND you have installed locally, showing the current default; it
  launches NOTHING. The choice is persisted (`kind.json`, wins over the setup
  `kind`); `:HerdrAgent ""` resets to the setup default. `:HerdrModel`
  (`<leader>am`) sets a kind's default model (persisted, passed as `--model` on
  every later launch/resume) and can restart a live idle agent with its session
  resumed and the new model applied; busy agents are never interrupted.
- **Live watch**: buffers auto-reload while agents edit — one libuv `fs_event`
  per directory (gitsigns/live-autoread pattern), stat-fingerprint filtered,
  debounced, atomic-write/rename safe, with mtime-poll fallback. Changed lines
  highlighted via `vim.diff`, `+a -r` notifications, gitsigns refresh;
  `:HerdrChanges` streams a live change feed (status icons, `+a -r`, hunk
  counts; `<CR>`/`d` floating hunk review, `e` open file, `r` mark reviewed,
  `?` keys help, `q` close). The hunk review float shows one hunk at a time
  with `a` apply / `R` revert (revert writes disk, refused on unsaved
  buffers), `]c`/`[c` navigation, `D` full diff, `q`/`<Esc>` back; the keys
  are embedded in the float footer (`?` shows/hides them). `:HerdrDiff` opens the full native side-by-side
  review against a FROZEN pre-agent baseline captured at the first external
  change — it survives your saves and buffer close/reopen, so the agent's
  incremental delta on top of your own edits stays reviewable; `r` (mark
  reviewed) or applying the last hunk advances the baseline. The diff shows
  all changes since the baseline (not per-line AI authorship). Unsaved
  buffers are never clobbered — agent changes are 3-WAY AUTO-MERGED into
  your buffer (`git merge-file`; your edits kept, overlapping hunks get
  conflict markers, disk never written); without a merge base the old ⚠
  conflict warning applies and your version is kept as the baseline.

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
  cmd = {
    "HerdrAsk", "HerdrAskNew", "HerdrChanges", "HerdrDiff",
    "HerdrComment", "HerdrComments", "HerdrSend", "HerdrSubmit", "HerdrRef",
    "HerdrAgent", "HerdrModel", "HerdrHistory",
  },
  keys = {
    { "<leader>aa", function() require("herdr-ask").ask() end, mode = "n" },
    { "<leader>aa", function() require("herdr-ask").ask({ visual = true }) end, mode = "x" },
    { "<leader>an", function() require("herdr-ask").ask({ new = true }) end, mode = "n" },
    { "<leader>an", function() require("herdr-ask").ask({ new = true, visual = true }) end, mode = "x" },
    { "<leader>aw", "<cmd>HerdrChanges<cr>", mode = "n" },
    -- annotations (herdr-nvim workflow, merged)
    { "<leader>ac", "<cmd>HerdrComment<cr>", mode = "n" },
    { "<leader>ac", function() require("herdr-ask").comment_selection() end, mode = "x" },
    { "<leader>al", "<cmd>HerdrComments<cr>", mode = "n" },
    { "<leader>as", "<cmd>HerdrSend<cr>", mode = "n" },
    { "<leader>aS", "<cmd>HerdrSubmit<cr>", mode = "n" },
    { "<leader>ai", "<cmd>HerdrRef<cr>", mode = "n" },
    { "<leader>ai", function() require("herdr-ask").ref_selection() end, mode = "x" },
    -- switch default ask kind / per-kind model config
    { "<leader>aA", "<cmd>HerdrAgent<cr>", mode = "n" },
    { "<leader>am", "<cmd>HerdrModel<cr>", mode = "n" },
    { "<leader>ah", "<cmd>HerdrHistory<cr>", mode = "n" },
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
`:help :HerdrAsk`, `:help herdr-ask-annotations`, `:help herdr-ask-resume`,
`:help herdr-ask-config`, `:help herdr-ask-watch`,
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
| prefill / slash command | `:HerdrAsk why is this nil?` or `:HerdrAsk /review` — args prefill the question; `/` and `@` complete the agent's own commands/skills |
| always a new agent | `<leader>an` or `:HerdrAskNew [kind]` (any herdr-supported kind installed locally) |
| explicit pane | `:lua require("herdr-ask").ask({ target = "w1:p3" })` |
| re-ask a past prompt | `<Up>`/`<Down>` in the ask input, or `<leader>ah` / `:HerdrHistory` (picker → prefilled input) |

Resolution order: **same tab only** → project (same git root / file inside
agent cwd) → ready-only (idle/done; blocked never auto-picked) → lone agent →
picker (busy ⏳, blocked 🚫, plus "New agent…"). Agents in other tabs are never
auto-targeted, even in the same repo; an explicit `target` still reaches any
pane. A blocked target or a not-ready timeout never drops your question:
alternatives or a retry are offered.

The question input completes the target agent's own slash commands and skills
(read from its command/skill files — nothing is templated by the plugin):
opencode `/name` commands and `@skill-id` skills, claude `/name` (nested
`team:review`) and `/skill-id`, codex `~/.codex/prompts`, gemini `.toml`
commands. Completion triggers on a leading `/` or `@`. The input box wraps
long questions at word boundaries and grows vertically (up to 12 lines)
instead of scrolling horizontally; `<CR>` submits, `<Esc>` cancels.

With `direction = "auto"` (default) the split direction is picked from one
`herdr pane layout` snapshot: an existing right neighbor makes the new pane
split `down` (nvim is never squeezed into a sliver), a bottom neighbor only
splits `right`, otherwise size thresholds (`min_cols`/`min_rows` per resulting
half, honoring `ratio`) and the width/height `aspect` decide; zoomed tabs or a
failed query use `fallback`. The resolved direction is shown in the preview
title. `direction = "ask"` picks interactively each launch.

### Annotating (code review)

The herdr-nvim annotation workflow, merged into this plugin: accumulate
comments on code spans, then deliver them all at once.

| what | how |
|---|---|
| comment line / range | `<leader>ac` / `:HerdrComment` / `:10,20HerdrComment` |
| comment selection | `<leader>ac` (x-mode) — exact columns kept for single-line charwise spans |
| review the list | `<leader>al` / `:HerdrComments` — pick a comment → Jump / Edit / Delete |
| paste, don't submit | `<leader>as` / `:HerdrSend` — the numbered review list lands in the agent's input cursor; you add words and press Enter yourself |
| submit the review | `<leader>aS` / `:HerdrSubmit` — preview, then one numbered list with snippets |
| cite a location | `<leader>ai` / `:HerdrRef` (n and x) — pastes `file:line[-line] ` mid-message, never submits |
| pending count | `require("herdr-ask").statusline()` → `"● N"` ("" when none) for your statusline |

Comments are extmark-anchored: they follow edits (insertions above shift them,
deletions collapse them) and render as a sign-column rail + line tint +
callout. Delivery uses the same same-tab project routing as asking. With no
same-tab agent at all it launches one in the file's project and delivers
(submit prompts after ready; paste stages without Enter); an agent that exists
but is busy is not a reason to create. Blocked targets are refused on paste
paths too. After a successful send the comments are cleared
(`clear_after_send = false` keeps them). `:HerdrRef` citations never launch
(warn-only with no agent) and never touch pending comments.

### Session resume

After a successful ask, the agent's session id (reported to herdr by the
agent's integration) is recorded per project in
`stdpath("data")/herdr-ask/sessions.json`. When a later ask finds no live
same-tab agent and would launch one, the recorded session is resumed instead —
the previous context wakes up even if you closed the pane.

Per-kind support (verified CLI spellings): opencode `--session <id>`, claude
`--resume <id>`, codex `resume <id>`. Other kinds launch fresh; override or
extend with `resume_args` (e.g. `{ gemini = { "--resume", "$ID" } }`, or
`{ opencode = false }` to disable one kind). `:HerdrAskNew` never resumes —
but still records the new session afterwards. Agents without a herdr session
integration report no id, so nothing is recorded for them.

### Default kind & model config

| what | how |
|---|---|
| switch default ask kind | `<leader>aA` / `:HerdrAgent [kind]` — picker of kinds the running herdr server supports AND installed locally (read live from the CLI), showing the current default; launches NOTHING; persisted in `kind.json` (wins over setup `kind`); `""` resets to setup |
| set a kind's model | `<leader>am` / `:HerdrModel [kind] [model]` — no args: pick kind, type model (empty clears); persisted in `stdpath("data")/herdr-ask/models.json`, wins over setup `models` opts |
| apply to a running agent | after saving, an idle/done same-tab agent of that kind is offered a restart: same cwd, session resumed, new model applied. Busy/blocked agents are never interrupted — the model applies to the next launch |

The model reaches the agent CLI via `herdr agent start … -- <argv>` on every
launch/resume of that kind. Verified flags: opencode/claude/codex `--model`.
Other kinds need a `model_args` override (e.g. `{ gemini = { "-m", "$MODEL" } }`,
`{ opencode = false }` disables one kind). Model config is per kind, not per
pane; the restart offer is how a running agent picks it up.

### Watching agent edits

| what | how |
|---|---|
| live change feed | `<leader>aw` / `:HerdrChanges` — status icons (⚠/●/✓), `+a -r`, hunk counts; `<CR>`/`d` hunk review float, `e` open file, `r` mark reviewed, `?` keys help, `q` close |
| hunk review float | feed `<CR>`/`d` — one hunk at a time (before/after + context); `]c`/`[c` hunks, `a` apply (advances baseline), `R` revert (writes disk, refused on unsaved buffers), `D` full diff, `q`/`<Esc>` back, `?` show/hide embedded keys |
| diff review of a file | `:HerdrDiff [file]` — frozen pre-agent baseline captured at the first external change vs live file, native side-by-side; `]c`/`[c` hunks, `a`/`R` apply/revert hunk under cursor, `?` help, `q`/`<Esc>` close (your own `q`/`<Esc>` mappings are restored) |
| highlights / notifications | automatic on every external change (`+a -r`, DiffAdd/Change/Delete for 10s) |
| unsaved buffer | never clobbered — agent changes 3-way auto-merged into your buffer (`git merge-file`, your edits kept, conflict markers on overlap, disk never written); no merge base → ⚠ conflict warning, your version kept as the baseline |

The review baseline survives saves (frozen per path); it advances on mark
reviewed (`r`) or when the last hunk is applied.

## Config

| option | default | meaning |
|---|---|---|
| `kind` | `"opencode"` | default kind for new agents (`:HerdrAgent` choice persists in `kind.json` and wins) |
| `direction` | `"auto"` | split direction: `auto` \| `right` \| `down` \| `ask` (per-launch override: `ask({ direction = … })`, `:HerdrAskNew [kind] direction=down`) |
| `auto_split` | see below | `auto` heuristic: `{ min_cols = 60, min_rows = 12, aspect = 2.0, fallback = "right" }` |
| `ratio` | `nil` | split ratio (herdr default) |
| `cwd` | `"git_root"` | `git_root` \| `file_dir` \| `cwd` |
| `confirm` | `true` | payload preview before submit |
| `on_busy` | `"ask"` | no ready agent: `ask` \| `new` \| `queue` |
| `on_foreign` | `"new"` | no agent in this project: `new` \| `ask` |
| `wait_timeout` | `60000` | idle wait after `agent_not_ready` (question kept on timeout) |
| `diagnostics` | `true` | attach LSP diagnostics fully contained in the captured range (avante.nvim semantics: content/lines/severity/source, no count cap) |
| `clear_after_send` | `true` | clear annotations after a successful send/submit |
| `resume` | `true` | record agent sessions; a later ask with no live agent resumes |
| `resume_args` | `{}` | per-kind resume argv overrides: `{ kind = { …, "$ID" } \| false }` |
| `models` | `{}` | per-kind default model at launch/resume: `{ kind = "model-id" }` (`:HerdrModel` choices persist and win) |
| `model_args` | `{}` | per-kind model argv overrides: `{ kind = { …, "$MODEL" } \| false }` (built-in: opencode/claude/codex `--model`) |
| `watch` | `{enabled=true, debounce_ms=150, interval=500, highlight_ms=10000, notify=true, feed_width=36, autoread=true, merge=true}` | live file sync + change visibility + hunk/diff review + 3-way merge |

Per-option help: `:help herdr-ask-config`.

## Implementation map

Feature → code (pure Lua, ~3,000 lines + tests):

| feature | implementation |
|---|---|
| commands / gating | `plugin/herdr-ask.lua` — `HERDR_ENV` + Neovim 0.11 guards; ask input/command completion; watch commands registered by `watch.setup` |
| ask flow, routing, policies | `lua/herdr-ask/init.lua` — `ask()` → `_route()` (same-tab → project → status → uniqueness → picker) → `_confirm_send()` / `_launch()`; annotation delivery `_deliver()` (same routing; auto-launches when no same-tab agent, refs excepted; blocked refused); blocked/wait-timeout recovery; concurrent-launch name reservation; session resume decision; default-kind & model-restart flows (`set_kind()`, `change_model()`) |
| selection & payload | `lua/herdr-ask/context.lua` — `capture()`, `visual_span()` (`getregionpos`, byte columns), `exit_visual()` (x-mode mark commit), `payload()`, `diagnostics()` (avante.nvim semantics: fully contained in range, content/lines/severity/source, uncapped), `shorten()` (`vim.fs.relpath`), cached `git_root()` / `project_match()` |
| herdr CLI backend | `lua/herdr-ask/herdr.lua` — async `vim.system` + JSON (`run/agents/resolve/ready/unique_name/split/start/wait_idle/prompt/send_text/agent_get/pane_close`); expected errors quiet, no payload leak in notifications |
| preview & picker | `lua/herdr-ask/ui.lua` — payload preview float, `vim.ui.select` passthrough, agent labels with name |
| annotations | `lua/herdr-ask/comments.lua` — extmark-anchored store (herdr-nvim gravity rules), sign-rail/callout rendering, numbered review formatting, `file:line` references |
| command/skill completion | `lua/herdr-ask/skills.lua` — reads the agent's own command/skill files per kind (opencode/claude/codex/gemini), deduped, depth-capped; `/`/`@` prefix completion |
| session memory | `lua/herdr-ask/sessions.lua` — per-project session store (`sessions.json`), per-kind resume argv (`$ID` substitution, overrides), record via `herdr agent get` session identity |
| kinds & models | `lua/herdr-ask/agents.lua` — supported kinds parsed live from `herdr agent start --help` (cached, static fallback), installed filter via canonical executables, per-kind model argv (`$MODEL`, overrides), persisted default-kind store (`kind.json`) alongside the model store (`models.json`); set_kind/restart flows in `init.lua` (`set_kind()`, `change_model()`) |
| checkhealth | `lua/herdr-ask/health.lua` — environment/CLI/version/config probes, bounded sync CLI calls |
| live watch | `lua/herdr-ask/watch.lua` — per-directory `fs_event` + stat fingerprint + persistent debounce timer, `fs_poll` fallback in a separate timer slot; baseline seeded on buffer attach; race-safe reload (stat before/after `checktime`); single histogram `vim.diff` for highlights + counts; per-buffer highlight timers; 3-way auto-merge (`git merge-file`) on unsaved-buffer conflicts with warn-only fallback; frozen per-path round baseline (survives saves), `mark_reviewed`; live feed (icons/hunk counts, width 36); floating hunk review with per-hunk apply/revert; help float; diff review with temporary/restored `q`/`<Esc>` mappings; full teardown on `stop()` |
| tests | `tests/run.lua` (unit + real-key x-mapping + routing/annotation/resume wiring regressions), `tests/ui.lua` (wrapping input float), `tests/split.lua` (auto split-direction heuristic + wiring), `tests/diagnostics.lua`, `tests/skills.lua`, `tests/comments.lua`, `tests/sessions.lua`, `tests/watch.lua` (175 integration checks), `tests/e2e.lua` (live agent paths) |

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
- **Verification evidence**: unit tests ALL PASS (460 checks incl. red/green
  x-mode regression), watch integration 175/175 (reload/rename/3-way merge/
  hunk apply-revert/feed), live e2e 12/12 against real herdr agents (delegate,
  explicit target, picker, charwise columns, diagnostics, foreign repo, slash
  command, annotation staging/auto-launch, session resume, set_kind, model
  config); clean-room lazy.nvim install from GitHub verified.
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
nvim -l tests/run.lua          # headless unit tests (logic + routing/annotation/resume/set_kind/model wiring)
nvim -l tests/diagnostics.lua  # diagnostics capture/format/payload placement
nvim -l tests/skills.lua       # command/skill discovery per agent kind
nvim -l tests/comments.lua     # annotation store/extmarks/formatting
nvim -l tests/sessions.lua     # session store + per-kind resume argv
nvim -l tests/agents.lua       # kind discovery + default-kind/model store
nvim -l tests/watch.lua        # live watch (fs_event reload/rename/merge/hunk-review/apply-revert/conflict/feed)
# live end-to-end inside herdr (dedicated test tab, auto-closed on exit):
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