# AGENTS.md — herdr-ask.nvim

Durable project memory for AI agents working on this repo. Read this before
editing. User-facing detail lives in `README.md` / `README.zh-CN.md` and
`:help herdr-ask`; this file captures the constraints, verified facts, design
semantics and hard-won test lessons that are easy to get wrong.

## What this is

A Neovim plugin that bridges nvim → [herdr](https://herdr.dev/tui/) TUI agents:
ask about the code under the cursor, annotate/review spans, watch agent edits
live, resume recorded sessions, and configure the default kind/models. Pure Lua, zero
dependencies, against the `herdr` CLI. Repo: `HanpiJoker/herdr-ask.nvim`.

## Hard constraints (never violate)

- **herdr-only**: inert unless `HERDR_ENV=1`. Shares `<leader>a*` with
  avante.nvim — avante outside herdr, herdr-ask inside.
- **Same-tab-only resolution**: an agent in another tab is a different working
  context even in the same repo; never auto-targeted. An explicit `opts.target`
  bypasses resolution and may reach any pane.
- **Never lose a typed question**; **never interrupt a busy/blocked agent**.
  Blocked targets are refused (picker re-offers); wait-timeout keeps the payload
  and offers a retry.
- **Live buffer sync must show changes**; never clobber an unsaved buffer
  (3-way auto-merge keeps the user's edits; fallback flags a conflict).
- **No template library of our own**: command/skill completion reads the
  agent's OWN files (`.opencode/commands`, skills dirs, `.claude/commands`,
  `~/.codex/prompts`, `.gemini/commands`).
- **Reference columns are 0-indexed BYTES, end-exclusive**; single-line
  charwise spans keep columns, multiline/linewise/blockwise spans drop them
  (`file:10-12`). A multibyte glyph widens the byte span — tests must not assume
  char count == byte count.

## Module map (`lua/herdr-ask/`)

| module | responsibility |
|---|---|
| `init.lua` | ask flow, `_route` (same-tab→project→status→uniqueness→picker), `_launch` (direction resolved BEFORE preview: `_auto_direction` pure heuristic + `resolve_direction` auto/ask/explicit), annotation `_deliver` (auto-launch when no same-tab agent), blocked/timeout recovery, name reservation, resume decision, `set_kind()` / `change_model()` / restart |
| `context.lua` | `capture`, `visual_span` (`getregionpos`, byte cols), `exit_visual`, `payload`, `diagnostics` (avante semantics), `shorten`, cached `git_root`/`project_match` |
| `herdr.lua` | async `vim.system`+JSON backend (`run/agents/resolve/ready/unique_name/split/layout/start/wait_idle/prompt/send_text/agent_get/pane_close`); `run` opts `quiet`/`raw`; `layout` = one `pane layout --current` snapshot (quiet, cb(layout|nil)) |
| `comments.lua` | extmark-anchored annotation store, sign-rail/callout render, numbered review format, `file:line` refs |
| `skills.lua` | per-kind command/skill discovery from the agent's own files; `/`/`@` completion |
| `sessions.lua` | per-project session store (`sessions.json`), per-kind resume argv (`$ID`), record via `agent get` |
| `history.lua` | prompt history store (`history.json`): newest-first, dedupe-to-front, cap 100, recorded at submit BEFORE routing; `texts()` feeds the input's `<Up>`/`<Down>` cycling |
| `agents.lua` | supported kinds (live from CLI help, cached, static fallback), installed filter, per-kind model argv (`$MODEL`), model store (`models.json`), default-kind store (`kind.json`) |
| `watch.lua` | per-dir `fs_event`+stat fingerprint+debounce, `fs_poll` fallback, race-safe reload, `vim.diff` highlights, 3-way auto-merge on unsaved conflicts, live feed (icons/hunk counts), frozen per-path review baseline + `mark_reviewed`, floating hunk review + per-hunk apply/revert, help float |
| `ui.lua` | payload preview float, `vim.ui.select` passthrough, wrapping question `input` float (word-wrap + vertical growth via `nvim_win_text_height` `.all`, `<CR>` submit / `<Esc>` cancel / WinClosed cancel — all leave insert mode via `stopinsert` so it cannot leak into the caller buffer, cmdline-style completion auto-popup + `_omnifunc` bridge, `opts.history` `<Up>`/`<Down>` cycling with draft restore, pumvisible passthrough) |
| `health.lua` | `:checkhealth` env/CLI/version/config probes |

`plugin/herdr-ask.lua` registers commands (gated on `HERDR_ENV` + nvim 0.11);
watch commands are registered by `watch.setup`.

## Verified herdr CLI facts (do not re-derive)

- `pane send-text <pane> <text>` pastes WITHOUT Enter and prints **nothing on
  success** (exit 0, empty stdout) → backend `raw` mode. `agent prompt` submits
  (honors bracketed paste; refuses `blocked`).
- `pane read --source visible` includes the input box; `--source recent-unwrapped`
  is scrollback only. Narrow panes WRAP long input lines and prepend box-drawing
  rails (`┃`) — normalize before substring matching.
- `agent get <pane>` → `.result.agent.agent_session.value` (with `kind="id"`);
  omitted when the agent has no herdr session integration.
- `agent start <name> --kind <K> --pane <P> [-- <agent-args>]`; args after `--`
  pass to the agent CLI. 24 kinds; the live list is the `[possible values: …]`
  line of `agent start --help`. Canonical executable == kind, except
  `cursor` → `cursor-agent`.
- `agent start` SHELL-ENCODES the args after `--`: payloads with code fences,
  newlines or `$` are REJECTED (`invalid_agent_argument`). Never seed a
  question payload through start args — deliver via `agent prompt` /
  `pane send-text` once ready. (opencode `--prompt` auto-submits at boot, but
  only for shell-safe text; a full review payload is not shell-safe.)
- `agent start` returns success only once the agent is IDLE (the whole first
  turn) and binds the name only on success; while working, the name is unbound
  (`agent get` JSON null → `vim.NIL`, which is TRUTHY) — target by pane id.
  `--timeout` must be >3000 ≤300000 ms; expiry error code is `timeout`.
- Model flags (verified): opencode/claude/codex `--model <id>`. Others unverified
  → no model argv unless overridden.
- Resume argv (verified): opencode `--session <id>`, claude `--resume <id>`,
  codex `resume <id>`. Others launch fresh unless overridden.
- `pane move --split` only re-tiles when changing split groups (same-group move
  is a no-op); flip axis via a `--new-tab` roundtrip (pane id preserved).
- Names match `[a-z][a-z0-9_-]{0,31}`, unique among live agents.
- `pane layout --current` → `result.layout` `{ area, panes[{pane_id, rect}],
  zoomed }`. Split keeps `--current` (focus-following; e2e's dedicated test tab
  relies on it). The auto-direction resolver matches its OWN rect by
  `HERDR_PANE_ID` — at ask time nvim's pane is necessarily the focused one;
  no match / zoomed / query failure → `auto_split.fallback`. `edges` booleans
  mean "touches the tab edge" (right neighbor ⇔ `edges.right == false`).
- `nvim_win_text_height` returns `{ all, fill, end_row, end_vcol }` — the
  total-screen-lines key is `all` (NOT `height`).
- `nvim_buf_get_keymap` normalizes `<C-c>` to `<C-C>`; tests must compare
  case-insensitively.
- herdr prints error JSON to **STDERR** (stdout stays empty on failure;
  verified with `agent get no-such-agent`). `run` must decode stderr when
  stdout is empty, else every error code collapses to "" (opaque "error",
  and the expected `agent_not_ready` wait-flow breaks).

## Design semantics to preserve

- **Prompt history**: recorded at submit time BEFORE routing (a failed
  launch/send keeps the question); empty/context-only submits not recorded;
  identical text moves to the front; `M.history()` re-asks via a prefilled
  ask input so routing re-resolves against the current buffer/agents;
  `<Up>`/`<Down>` cycling restores the draft past the newest entry and yields
  to the completion popup while it is visible.

- **Resume**: record only AFTER a successful prompt; same-kind only; `opts.new`
  launches fresh but still records; unsupported kinds fresh; `resume=false`
  disables both directions. Project key = git root (else file dir); `_launch`
  pins `ctx.git` so record and lookup use the SAME key.
- **Model**: per KIND (not per pane); persisted `models.json` wins over setup
  `models` opts; applied on every launch/resume via `-- <argv>`. Restart offer
  only for idle/done same-tab agents of the kind, resuming the session; busy/
  blocked never interrupted; no session id → explicit consent for a fresh restart.
- **Diagnostics (avante.nvim semantics)**: include a diagnostic only when its
  whole span is FULLY CONTAINED in the captured range; fields content/start_line/
  end_line/severity/source; severity spellings ERROR/WARNING/INFORMATION/HINT;
  multiline spans render `line N-M`; NO count cap.
- **Default kind**: `set_kind()` / `:HerdrAgent` switches the DEFAULT ask kind
  and launches NOTHING; persisted `kind.json` wins over setup `kind`; `""`/nil
  resets to setup; no-arg picker lists supported AND installed kinds.
- **Watch review baseline** (CodeCompanion round semantics): one frozen
  snapshot per ABSOLUTE path, captured at the FIRST external change (conflict
  paths capture the user's unsaved version too); survives saves/buffer
  wipe/reopen; advances via explicit `mark_reviewed` (feed `r`) OR applying
  the last hunk. Diff = all changes since baseline, NOT per-line AI
  authorship. Feed keys: `<CR>`/`d` floating hunk review, `e` open file,
  `r` mark reviewed, `?` help float, `q` close. Float review: `]c`/`[c`
  hunks, `a` apply (baseline-only, never touches the file), `R` revert
  (writes disk; REFUSED on modified buffers), `D` full diff tab, `q`/`<Esc>`
  back. Tab review (`:HerdrDiff`): `a`/`R` on the hunk under the cursor,
  `?` help, `q`/`<Esc>` close (both maps saved/restored for macro safety).
  The float review EMBEDS its keys as a footer (`?` shows/hides — a
  separate help float would overlap the centered float); the feed and tab
  review use an auto-opening help float (`?` toggles, closes with parent).
- **Watch 3-way auto-merge** (`merge=true` default): external change on a
  MODIFIED buffer → `git merge-file -p` with BASE = `saved_content[path]`
  (last point where buffer==disk: attach, BufWritePost, clean reload, setup
  if unmodified), OURS = unsaved buffer, THEIRS = disk. Clean merge keeps
  both sides; conflicts get labeled markers (`<<<<<<< your edits` /
  `>>>>>>> agent changes`); the buffer STAYS MODIFIED and disk is NEVER
  written. Fallback to the old warn-only conflict (buffer untouched) when:
  deleted, `merge=false`, no git, unknown base, or git error. VERIFIED:
  `git merge-file` exits 0 clean / >0 conflict count / **255 on error with
  EMPTY stdout** — vim.system reports unsigned codes, so guard
  `code >= 128` AND empty-stdout-with-nonempty-ours, else the split of ""
  wipes the user's buffer. Merge adopts the disk fingerprint (no re-detect)
  and leaves `saved_content` unchanged.
- **Annotations**: extmark-anchored (follow edits); same-tab project routing;
  AUTO-LAUNCH when the tab has no agent (submit prompts after ready; paste
  stages without Enter) — a BUSY agent is not a reason to create; refs never
  launch (warn-only with no agent); blocked refused on paste paths too;
  `clear_after_send` default true; references never touch pending comments.

## Tests

From the repo root (headless; `nvim -l` skips user config):

```sh
nvim -l tests/run.lua          # logic + routing/annotation/resume/set_kind/model wiring
nvim -l tests/ui.lua           # wrapping input float (growth/submit/cancel/completion)
nvim -l tests/split.lua        # auto split-direction heuristic + _launch wiring
nvim -l tests/diagnostics.lua  # avante-semantics diagnostics
nvim -l tests/skills.lua       # per-kind command/skill discovery
nvim -l tests/comments.lua     # annotation store/extmarks/format
nvim -l tests/sessions.lua     # session store + resume argv
nvim -l tests/agents.lua       # kind discovery + model argv/store
nvim -l tests/watch.lua        # live watch integration
nvim --headless -l tests/e2e.lua   # INSIDE herdr: dedicated test tab, auto-closed
```

### Harness pitfalls (these bit us before)

- `vim.wait` returns a BOOLEAN — capture values in a closure, not the return.
- `vim.ui.select` mocks must pop the pick BEFORE calling `cb` (blocked-refusal
  re-picks synchronously → infinite loop otherwise). For multi-step flows use a
  queue of choices consumed in order.
- `nvim_feedkeys` needs `nvim_replace_termcodes(..., true, false, true)`; a bare
  `"t"` flag does not translate `<...>`.
- `ask()` bails on unnamed buffers; x-mode mappings must end Visual mode first
  (`exit_visual`) so `'<`/`'>` marks are current.
- Identify created panes by BEFORE/AFTER pane-list DIFF, never by agent name
  (earlier user/test agents may also be `ask-N`). Exclude the CALLER's own pane
  from every agent listing in e2e (while the test waits, the caller is idle and
  would win the ready filter).
- Column assertions must use deterministic ASCII content (a scratch file), not a
  README line whose content/multibyte glyphs may change.
- Visible-screen assertions must normalize wrapping + rails (see above).
- Isolate `stdpath("data")` in unit tests (`XDG_DATA_HOME` → temp dir BEFORE
  requiring modules) so persisted models/sessions cannot leak in.
- e2e runs in a DEDICATED new tab: create it (`herdr tab create --no-focus`),
  override `HERDR_TAB_ID`/`HERDR_PANE_ID` to its initial pane (split `--current`
  and same-tab routing follow the env), and close the whole tab on VimLeavePre.
  NEVER create or close panes in the user's current tab.
- e2e writes real session/model stores: clear test residue afterwards; restore
  any pre-existing user model value.

## Conventions

- Tabs for indentation; `local M = {}` … `return M`; comments explain WHY.
- Parallel lanes own NEW modules + their tests; the orchestrator owns shared-file
  wiring (`init.lua`, `plugin/`, config), docs, e2e, commits. Lanes do not commit.
- Expected CLI errors are quiet; notifications never leak the payload.
- Public repo: keep personal/machine identifiers (usernames, home paths, real
  names, personal emails, host/workspace/pane ids) OUT of committed files and
  commit metadata. Use neutral examples (e.g. `w1:p3`) and the GitHub noreply
  commit email.

## Backlog / not yet live-verified

- Deferred (not ordered): statusline agent-state component, completion
  notifications (`agent prompt --wait --until`), `:HerdrAskLast`,
  multi-file staging, target pinning. (Per-hunk accept/revert shipped:
  float/tab review `a`/`R`.)
- Statically checked but not live-verified: `fs_poll` under real inotify
  exhaustion, `on_busy=new/queue` against genuinely busy agents, `:HerdrDiff`
  under a real interactive UI.