# herdr-ask.nvim

[English](README.md) | **中文**

> 🤖 **AI 开发**：本插件由 AI 编程智能体（运行在 herdr 窗格中的 opencode）
> 设计、实现并测试，由人类主导方向并评审。参见 [AI 开发](#ai-开发) 与
> [评审报告](#评审报告)。

在 Neovim 里，就你正在看的代码向 [herdr](https://herdr.dev/tui/) 智能体提问 ——
消息直达真实的 herdr 窗格。

- **解析目标**：**仅限同一 tab**（另一个 tab 里的 agent 属于不同工作上下文，
  即使是同一个仓库），然后按项目匹配（同一 git root / 文件位于 agent cwd
  之内），再看状态（只自动选中 idle/done），唯一 agent 直接命中，多个则弹
  `vim.ui.select` 选择器。项目内 agent 全忙 → `on_busy`：`ask`（默认，
  排队或新建的选择器）、`new`、`queue`。同 tab 没有本项目的 agent →
  `on_foreign`：`new`（默认，在文件的 git root 里启动）或 `ask`（同 tab 的
  外项目 agent 标 ⚠ + 新建项）。
- **委派新 agent**：没有合适的 agent，或 `:HerdrAskNew [kind]` → 在文件的
  git root 中开一个不抢焦点的分屏 → `herdr agent start`（唯一命名）→
  `herdr agent prompt`（流程源自
  [herdr-context](https://github.com/makyinmars/herdr-context.nvim)）。
- **上下文载荷**：`path:line[-line][:col-col]` 引用（单行字符选区带列号；
  多行选区发整行）+ 围栏内的精确选区 + 未保存缓冲区提示 + 范围内的 LSP
  诊断 + `repo @ branch`；提交前浮窗预览（`<CR>`/`y` 发送，`e` 编辑消息，
  `q` 取消）。
- **补全**：提问输入框补全 agent **自己的** slash 命令与 skill，直接读取
  它的文件（`.opencode/commands`、skills 目录、`.claude/commands`、
  `~/.codex/prompts`、`.gemini/commands`）—— 插件不自带模板库。
  `/name` 命令、`@skill-id` skill（opencode 拼写）。
- **批注**：合并了 herdr-nvim 的评审工作流 —— 对行或选区加批注（extmark
  锚定，sign 列竖轨 + 提示框），查看/编辑/删除列表，然后整批贴入 agent
  输入框但不提交（`:HerdrSend`），或作为一份编号评审清单提交
  （`:HerdrSubmit`）；`:HerdrRef` 在消息中途贴入裸 `file:line` 引用。
- **会话续接**：一次成功提问后，按项目记录 agent 的 session id；之后的
  提问若没有存活 agent，则恢复该会话而非从零开始（opencode/claude/codex；
  各 kind 的启动参数可覆盖）。`:HerdrAskNew` 永远全新启动。
- **提问历史**：每次提交的问题在路由**之前**记录（最新在前、去重、上限
  100 条，`history.json`）—— 启动/发送失败不会丢掉输入的问题。提问输入框
  里 `<Up>`/`<Down>` 翻阅历史（翻回最新之后恢复当前草稿）；
  `:HerdrHistory`（`<leader>ah`）选择一条并以预填可编辑的输入重新提问。
- **默认 kind 与模型**：`:HerdrAgent`（`<leader>aA`）切换新提问使用的
  **默认** agent kind —— 选择器列出当前 herdr 服务器支持**且**你本地已
  安装的 kind，显示当前默认；**不启动任何 agent**。选择持久化到
  `kind.json`（优先于 setup 的 `kind`）；`:HerdrAgent ""` 重置回 setup
  默认。`:HerdrModel`（`<leader>am`）设置某 kind 的默认 model（持久化，
  之后每次启动/续接以 `--model` 透传），并可对存活的 idle agent 以会话
  续接 + 新 model 重启；忙碌 agent 绝不打断。
- **实时监视**：agent 编辑文件时缓冲区自动重载 —— 每目录一个 libuv
  `fs_event`（gitsigns/live-autoread 模式），stat 指纹过滤、防抖、
  原子写/重命名安全，带 mtime 轮询兜底。变更行经 `vim.diff` 高亮，
  `+a -r` 通知，gitsigns 刷新；`:HerdrChanges` 实时变更流（状态图标、
  `+a -r`、hunk 数；`<CR>`/`d` 浮窗 hunk 评审，`e` 打开文件，`r` 标记
  已评审，`?` 快捷键帮助，`q` 关闭）。hunk 评审浮窗一次显示一个 hunk，
  `a` 采纳 / `R` 回退（回退会写盘，缓冲区有未保存修改时拒绝），
  `]c`/`[c` 切换，`D` 完整 diff，`q`/`<Esc>` 返回；快捷键内嵌在浮窗
  底部（`?` 显示/隐藏）。
  `:HerdrDiff` 打开完整原生并排评审，对照首次外部变更时捕获的**冻结**
  agent 前基线 —— 它跨你的保存与缓冲区关闭/重开保持，因此你在自己编辑
  之上叠加的 agent 增量始终可评审；`r`（标记已评审）或采纳最后一个
  hunk 会推进基线。diff 显示相对基线的全部改动（不区分某行是否由 AI
  编写）。未保存的缓冲区绝不被覆盖 —— agent 改动会**三方自动合并**进
  你的缓冲区（`git merge-file`；保留你的修改，重叠 hunk 生成冲突标记，
  绝不写盘）；无合并基准时退回 ⚠ 冲突警告，你的版本保留为基线。

Agent 运行在 herdr 窗格里，而不是 Neovim 终端内，herdr 保有完整的生命周期
可见性。纯 Lua、零依赖；在 `HERDR_ENV=1` 之外拒绝工作。

## 环境要求

- Neovim >= 0.11（`getregionpos`、`vim.fs.relpath`）
- [herdr](https://herdr.dev/tui/) TUI >= 0.7.5，且 `herdr` CLI 在 `$PATH` 中
- Neovim 必须**在 herdr 窗格内启动**（`HERDR_ENV=1`）；herdr 之外插件不激活

## 安装

标准 Neovim 插件目录结构（`lua/`、`plugin/`、`doc/`），零依赖 —— 任何插件
管理器都可用。

### lazy.nvim

```lua
local inside_herdr = vim.env.HERDR_ENV == "1"
{
  "HanpiJoker/herdr-ask.nvim",
  cond = inside_herdr, -- herdr 之外由 avante.nvim 接管 <leader>a
  event = "VeryLazy", -- 启动即开启文件监视，而非等到第一次按键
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
    -- 批注（合并自 herdr-nvim 的工作流）
    { "<leader>ac", "<cmd>HerdrComment<cr>", mode = "n" },
    { "<leader>ac", function() require("herdr-ask").comment_selection() end, mode = "x" },
    { "<leader>al", "<cmd>HerdrComments<cr>", mode = "n" },
    { "<leader>as", "<cmd>HerdrSend<cr>", mode = "n" },
    { "<leader>aS", "<cmd>HerdrSubmit<cr>", mode = "n" },
    { "<leader>ai", "<cmd>HerdrRef<cr>", mode = "n" },
    { "<leader>ai", function() require("herdr-ask").ref_selection() end, mode = "x" },
    -- 切换默认提问 kind / 各 kind 的 model 配置
    { "<leader>aA", "<cmd>HerdrAgent<cr>", mode = "n" },
    { "<leader>am", "<cmd>HerdrModel<cr>", mode = "n" },
    { "<leader>ah", "<cmd>HerdrHistory<cr>", mode = "n" },
  },
  opts = { kind = "opencode" },
}
```

`<leader>aa`/`<leader>an` 有意复用 avante 的 ask/new-ask 键位：herdr 之外
只启用 avante、herdr 之内只启用本插件，两个世界共享同一套肌肉记忆。

### 其他管理器

任何把仓库放进 `runtimepath` 的管理器都可以；然后在启动时（herdr 内）调用
一次 `require("herdr-ask").setup({ kind = "opencode" })`。示例：

```lua
-- mini.deps
MiniDeps.add("HanpiJoker/herdr-ask.nvim")
-- vim.pack (Neovim 0.12+)
vim.pack.add({ "https://github.com/HanpiJoker/herdr-ask.nvim" })
-- packer.nvim
use({ "HanpiJoker/herdr-ask.nvim", config = function() require("herdr-ask").setup({}) end })
```

## 使用

Neovim 内的完整手册：**`:help herdr-ask`**（lazy.nvim 安装时会生成帮助
tag；否则运行一次 `:helptags ALL`）。可直接跳转 `:help :HerdrAsk`、
`:help herdr-ask-annotations`、`:help herdr-ask-resume`、
`:help herdr-ask-config`、`:help herdr-ask-watch`、
`:help herdr-ask-troubleshooting`。

### 快速上手

1. 在 herdr 窗格内，光标停在某一行（或用 Visual 模式选中代码）。
2. `<leader>aa`（或 `:HerdrAsk`）→ 输入问题（留空 = 只发上下文）。
3. 在预览浮窗中检查载荷：`<CR>`/`y` 发送，`e` 编辑，`q` 取消。

本项目没有 agent？会自动在文件的 git root 中启动一个（不抢焦点的分屏 ——
光标留在 Neovim）。

### 提问

| 场景 | 操作 |
|---|---|
| 当前行 | `<leader>aa`（n 模式）或 `:HerdrAsk` |
| Visual 选区 | `<leader>aa`（x 模式）—— 字符/行/块选均可；单行字符选区保留精确列号 |
| 行范围 | `:10,20HerdrAsk` |
| 预填 / slash 命令 | `:HerdrAsk why is this nil?` 或 `:HerdrAsk /review` —— 参数预填问题；`/` 和 `@` 补全 agent 自己的命令/skill |
| 总是新 agent | `<leader>an` 或 `:HerdrAskNew [kind]`（任意 herdr 支持且本地已安装的 kind） |
| 指定窗格 | `:lua require("herdr-ask").ask({ target = "w1:p3" })` |
| 重发历史提问 | 提问输入框里 `<Up>`/`<Down>`，或 `<leader>ah` / `:HerdrHistory`（选择器 → 预填输入框） |

解析顺序：**仅同 tab** → 项目匹配（同 git root / 文件在 agent cwd 内）→
仅就绪（idle/done；blocked 永不自动选中）→ 唯一 agent → 选择器（忙碌 ⏳、
阻塞 🚫，附"新建 agent…"项）。其他 tab 的 agent 永不自动命中，即使是同一
仓库；显式 `target` 仍可直达任意窗格。目标被阻塞或就绪等待超时都不会丢掉
你的问题：会提供备选或重试。

提问输入框补全目标 agent 自己的 slash 命令与 skill（读取其命令/skill
文件 —— 插件不做任何模板）：opencode `/name` 命令与 `@skill-id` skill、
claude `/name`（嵌套 `team:review`）与 `/skill-id`、codex
`~/.codex/prompts`、gemini `.toml` 命令。以 `/` 或 `@` 开头触发补全。输入框
对长问题按词边界换行、纵向增高（最多 12 行），不再横向滚动；`<CR>` 提交、
`<Esc>` 取消。

`direction = "auto"`（默认）用一次 `herdr pane layout` 快照选方向：已有右
邻居则向下拆（不会把 nvim 挤成窄条），只有下邻居则向右拆，否则按拆分后每半
的尺寸阈值（`min_cols`/`min_rows`，计入 `ratio`）与宽高比 `aspect` 决定；
zoom 状态或查询失败走 `fallback`。解析出的方向会显示在预览标题里。
`direction = "ask"` 则每次启动交互选择。

### 批注（代码评审）

合并自 herdr-nvim 的批注工作流：在代码片段上累积批注，然后一次性交付。

| 场景 | 操作 |
|---|---|
| 批注行 / 范围 | `<leader>ac` / `:HerdrComment` / `:10,20HerdrComment` |
| 批注选区 | `<leader>ac`（x 模式）—— 单行字符选区保留精确列号 |
| 查看列表 | `<leader>al` / `:HerdrComments` —— 选中一条 → 跳转 / 编辑 / 删除 |
| 贴入不提交 | `<leader>as` / `:HerdrSend` —— 编号评审清单落在 agent 输入光标处；你自己补充措辞并按回车 |
| 提交评审 | `<leader>aS` / `:HerdrSubmit` —— 先预览，然后一份带代码片段的编号清单 |
| 引用位置 | `<leader>ai` / `:HerdrRef`（n 与 x）—— 消息中途贴入 `file:line[-line] `，绝不提交 |
| 待处理计数 | `require("herdr-ask").statusline()` → `"● N"`（无批注时为 ""），供 statusline 使用 |

批注以 extmark 锚定：跟随编辑移动（上方插入会推移，删除会收缩），渲染为
sign 列竖轨 + 行底色 + 提示框。交付使用与提问相同的同 tab 项目路由。同 tab
完全没有 agent 时，会在文件所属项目中启动一个并交付（提交时等 agent 就绪
后再提示；贴入时不按回车）；已有 agent 但忙碌不是新建的理由。贴入路径同样
拒绝 blocked 目标。发送成功后批注清空（`clear_after_send = false` 可保留）。
`:HerdrRef` 引用绝不启动 agent（无 agent 时仅告警），且不影响待处理批注。

### 会话续接

一次成功提问后，agent 的 session id（由其集成上报给 herdr）按项目记录在
`stdpath("data")/herdr-ask/sessions.json`。之后的提问若找不到同 tab 的
存活 agent、本应新建时，改为恢复已记录的会话 —— 即使你关掉了窗格，之前
的上下文也会被唤醒。

各 kind 支持（已核实的 CLI 拼写）：opencode `--session <id>`、claude
`--resume <id>`、codex `resume <id>`。其他 kind 全新启动；用 `resume_args`
覆盖或扩展（如 `{ gemini = { "--resume", "$ID" } }`，或 `{ opencode = false }`
禁用某个 kind）。`:HerdrAskNew` 永不续接 —— 但事后仍会记录新会话。没有
herdr 会话集成的 agent 不上报 id，也就不会被记录。

### 默认 kind 与 model 配置

| 场景 | 操作 |
|---|---|
| 切换默认提问 kind | `<leader>aA` / `:HerdrAgent [kind]` —— 选择器列出当前 herdr 服务器支持**且**本地已安装的 kind（运行时从 CLI 读取），显示当前默认；**不启动任何 agent**；持久化到 `kind.json`（优先于 setup 的 `kind`）；`""` 重置回 setup |
| 设置某 kind 的 model | `<leader>am` / `:HerdrModel [kind] [model]` —— 无参数：先选 kind 再输入 model（留空清除）；持久化在 `stdpath("data")/herdr-ask/models.json`，优先于 setup 的 `models` 配置 |
| 应用到运行中的 agent | 保存后，同 tab 该 kind 的 idle/done agent 会被询问是否重启：保持原 cwd、续接会话、应用新 model。忙碌/阻塞的 agent 绝不打断 —— 新 model 在下次启动时生效 |

model 通过 `herdr agent start … -- <参数>` 在该 kind 每次启动/续接时透传
给 agent CLI。已核实的参数：opencode/claude/codex `--model`。其他 kind
需要 `model_args` 覆盖（如 `{ gemini = { "-m", "$MODEL" } }`，
`{ opencode = false }` 禁用某个 kind）。model 配置按 kind 而非按窗格；
重启询问就是让运行中 agent 用上新 model 的方式。

### 监视 agent 的编辑

| 场景 | 操作 |
|---|---|
| 实时变更流 | `<leader>aw` / `:HerdrChanges` —— 状态图标（⚠/●/✓）、`+a -r`、hunk 数；`<CR>`/`d` hunk 评审浮窗，`e` 打开文件，`r` 标记已评审，`?` 快捷键帮助，`q` 关闭 |
| hunk 评审浮窗 | 变更流 `<CR>`/`d` —— 一次一个 hunk（前/后 + 上下文）；`]c`/`[c` 切换，`a` 采纳（推进基线），`R` 回退（写盘，未保存缓冲区拒绝），`D` 完整 diff，`q`/`<Esc>` 返回，`?` 显示/隐藏内嵌快捷键 |
| 单文件 diff 评审 | `:HerdrDiff [file]` —— 首次外部变更时捕获的冻结 agent 前基线 vs 当前文件，原生并排；`]c`/`[c` 跳 hunk，`a`/`R` 采纳/回退光标处 hunk，`?` 帮助，`q`/`<Esc>` 关闭（你自己的 `q`/`<Esc>` 映射会被还原） |
| 高亮 / 通知 | 每次外部变更自动触发（`+a -r`，DiffAdd/Change/Delete 持续 10 秒） |
| 未保存缓冲区 | 绝不覆盖 —— agent 改动三方自动合并进你的缓冲区（`git merge-file`，保留你的修改，重叠处冲突标记，绝不写盘）；无合并基准 → ⚠ 冲突警告，你的版本保留为基线 |

评审基线跨保存保留（按路径冻结）；标记已评审（`r`）或采纳最后一个 hunk 时推进。

## 配置

| 选项 | 默认值 | 含义 |
|---|---|---|
| `kind` | `"opencode"` | 新 agent 的默认 kind（`:HerdrAgent` 的选择持久化到 `kind.json` 并优先生效） |
| `direction` | `"auto"` | 分屏方向：`auto` \| `right` \| `down` \| `ask`（逐次覆盖：`ask({ direction = … })`、`:HerdrAskNew [kind] direction=down`） |
| `auto_split` | 见下 | `auto` 启发式参数：`{ min_cols = 60, min_rows = 12, aspect = 2.0, fallback = "right" }` |
| `ratio` | `nil` | 分屏比例（herdr 默认） |
| `cwd` | `"git_root"` | `git_root` \| `file_dir` \| `cwd` |
| `confirm` | `true` | 提交前预览载荷 |
| `on_busy` | `"ask"` | 无就绪 agent：`ask` \| `new` \| `queue` |
| `on_foreign` | `"new"` | 同 tab 无本项目 agent：`new` \| `ask` |
| `wait_timeout` | `60000` | `agent_not_ready` 后的就绪等待（超时保留问题） |
| `diagnostics` | `true` | 附带完全落在选区范围内的 LSP 诊断（avante.nvim 语义：内容/行号/级别/来源，无条数上限） |
| `clear_after_send` | `true` | 发送/提交成功后清空批注 |
| `resume` | `true` | 记录 agent 会话；之后无存活 agent 的提问自动续接 |
| `resume_args` | `{}` | 各 kind 续接参数覆盖：`{ kind = { …, "$ID" } \| false }` |
| `models` | `{}` | 各 kind 启动/续接时的默认 model：`{ kind = "model-id" }`（`:HerdrModel` 的选择会持久化并优先生效） |
| `model_args` | `{}` | 各 kind model 参数覆盖：`{ kind = { …, "$MODEL" } \| false }`（内置：opencode/claude/codex `--model`） |
| `watch` | `{enabled=true, debounce_ms=150, interval=500, highlight_ms=10000, notify=true, feed_width=36, autoread=true, merge=true}` | 实时文件同步 + 变更可见性 + hunk/diff 评审 + 三方合并 |

逐项帮助：`:help herdr-ask-config`。

## 实现地图

功能 → 代码（纯 Lua，约 3,000 行 + 测试）：

| 功能 | 实现 |
|---|---|
| 命令 / 门控 | `plugin/herdr-ask.lua` —— `HERDR_ENV` + Neovim 0.11 守卫；提问输入/命令补全；监视命令由 `watch.setup` 注册 |
| 提问流程、路由、策略 | `lua/herdr-ask/init.lua` —— `ask()` → `_route()`（同 tab → 项目 → 状态 → 唯一性 → 选择器）→ `_confirm_send()` / `_launch()`；批注交付 `_deliver()`（同路由；无同 tab agent 时自动创建，引用除外；拒绝 blocked）；blocked/超时恢复；并发启动名字预留；会话续接决策；默认 kind 与 model 重启流程（`set_kind()`、`change_model()`） |
| 选区与载荷 | `lua/herdr-ask/context.lua` —— `capture()`、`visual_span()`（`getregionpos`，字节列）、`exit_visual()`（x 模式标记落定）、`payload()`、`diagnostics()`（avante.nvim 语义：完全包含于范围，内容/行号/级别/来源，无上限）、`shorten()`（`vim.fs.relpath`）、缓存的 `git_root()` / `project_match()` |
| herdr CLI 后端 | `lua/herdr-ask/herdr.lua` —— 异步 `vim.system` + JSON（`run/agents/resolve/ready/unique_name/split/start/wait_idle/prompt/send_text/agent_get/pane_close`）；预期错误静默，通知不泄漏载荷 |
| 预览与选择器 | `lua/herdr-ask/ui.lua` —— 载荷预览浮窗、`vim.ui.select` 透传、带名字的 agent 标签 |
| 批注 | `lua/herdr-ask/comments.lua` —— extmark 锚定存储（herdr-nvim 重力规则）、sign 竖轨/提示框渲染、编号评审格式化、`file:line` 引用 |
| 命令/skill 补全 | `lua/herdr-ask/skills.lua` —— 按 kind 读取 agent 自己的命令/skill 文件（opencode/claude/codex/gemini），去重、限深；`/`/`@` 前缀补全 |
| 会话记忆 | `lua/herdr-ask/sessions.lua` —— 按项目的会话存储（`sessions.json`）、各 kind 续接参数（`$ID` 替换、覆盖）、经 `herdr agent get` 会话标识记录 |
| kind 与 model | `lua/herdr-ask/agents.lua` —— 从 `herdr agent start --help` 实时解析受支持的 kind（缓存、静态兜底）、按规范可执行名过滤本地已安装、各 kind model 参数（`$MODEL`、覆盖）、持久化 model 存储（`models.json`）与默认 kind 存储（`kind.json`）；set_kind/重启流程在 `init.lua`（`set_kind()`、`change_model()`） |
| 健康检查 | `lua/herdr-ask/health.lua` —— 环境/CLI/版本/配置探测，有界同步 CLI 调用 |
| 实时监视 | `lua/herdr-ask/watch.lua` —— 每目录 `fs_event` + stat 指纹 + 常驻防抖定时器，`fs_poll` 兜底占独立定时器槽；缓冲区挂载时播种基线；竞态安全重载（`checktime` 前后 stat）；单次 `vim.diff` 直方图供高亮与计数；每缓冲区高亮定时器；未保存冲突三方自动合并（`git merge-file`）+ 仅警告兜底；冻结的逐路径往返基线（跨保存保留）、`mark_reviewed`；实时流（图标/hunk 数，宽 36）；浮窗 hunk 评审 + 逐 hunk 采纳/回退；帮助浮窗；带临时/还原 `q`/`<Esc>` 映射的 diff 评审；`stop()` 完整拆除 |
| 测试 | `tests/run.lua`（单测 + 真实按键 x 映射 + 路由/批注/续接接线回归）、`tests/diagnostics.lua`、`tests/skills.lua`、`tests/comments.lua`、`tests/sessions.lua`、`tests/watch.lua`（175 项集成检查）、`tests/e2e.lua`（真实 agent 路径） |

## 评审报告

多席位代码评审（2026-12-24），所有结论在接受前均对照代码与实机实验核实：

- **流程**：四个并行只读评审席位 —— 正确性/边界、设计/架构、性能/简化、
  打包/交付 —— 外加一次 council 综合。每条论断都先对照源码、本地 Neovim
  运行时/源码 tag 或探针实验核实，再决定是否接受。
- **已修复**（提交 `46885e7`）：
  - *x 模式捕获*：Visual 模式在捕获前结束（`feedkeys "nx"`，覆盖 Select
    模式）—— 此前会发送上一次/空选区。
  - *监视正确性*：缓冲区挂载即播种基线（`:edit` 后的首次编辑不再漏掉）；
    竞态安全重载（`checktime` 前后 stat，不稳定则重试）；评审 `q` 映射
    临时化并在所有关闭路径还原（不再劫持宏录制）；高亮与计数共用一次
    diff；每缓冲区高亮定时器可取消；常驻防抖定时器 + 独立轮询槽；
    写入/重命名时重新对账监视；命令在 `watch.setup` 后才注册；
    `autoread` 可关闭且 stop 时还原。
  - *绝不丢问题*：blocked agent 永不自动选中并回退选择器；`wait_idle`
    超时保留载荷并提供重试；中止的启动会关闭其窗格；并发启动预留名字。
  - *性能*：`git_root` 按目录缓存（超时不记忆化）；任何子进程前先做廉价
    包含检查；每次提问只算一次 git 信息（原为 5+N 次同步 git 等待，
    文件系统挂起时最坏冻结约 26 秒）。
  - *打包*：最低 Neovim 提升到 0.11 并加载时守卫
    （`getregionpos`/`vim.fs.relpath` 为 0.11+），README/help 对齐，
    帮助 tag，`.gitignore`。
- **被否决的席位论断**（证据优先于自信）：
  - "`vim.fs.relpath` 参数反了" —— 错：签名就是 `relpath(base, target)`；
    单测与实机 e2e 证实相对路径正确。
  - "`wait()` 超时会遗留 git 孤儿进程" —— 在本构建上不成立：子进程被杀
    （`code=124, signal=15`）；真正的问题（超时 ≠ 非仓库）已通过不记忆化
    超时处理。
  - 合并 `rev-parse --show-toplevel --abbrev-ref HEAD` —— 在未出生仓库中
    不安全（只查 root 能成功而合并命令 exit 128）；保持分开。
  - 多行引用格式 `file:10:3-12:5` —— 被 herdr-nvim 的引用语义否决：
    多行选区丢弃列号（`file:10-12`）。
- **验证证据**：单测全过（460 项，含 x 模式红/绿回归），监视集成 175/175
  （重载/重命名/三方合并/hunk 采纳回退/变更流），实机 e2e 对真实 herdr
  agent 12/12 全过（委派、显式目标、选择器、字符列号、诊断、外项目仓库、
  斜杠命令、批注暂存/自动拉起、会话续接、set_kind、model 配置）；从
  GitHub 全新 lazy.nvim 安装验证通过。
- **尚未实机验证**（代码路径已静态检查）：真实 inotify 耗尽下的
  `fs_poll` 兜底、真实忙碌 agent 下的 `on_busy=new/queue`、真实交互 UI
  下的 `:HerdrDiff`。

## 健康检查

`:checkhealth herdr-ask` 检查 herdr 环境（`HERDR_ENV`、pane/tab/workspace
id）、Neovim >= 0.11、herdr CLI（存在性、版本 >= 0.7.5、服务可达性）、
git、fs_event 可用性与当前监视后端，并校验你的配置。

## 测试

```sh
nvim -l tests/run.lua          # 无头单测（逻辑 + 路由/批注/续接/set_kind/model 接线）
nvim -l tests/diagnostics.lua  # 诊断捕获/格式化/载荷位置
nvim -l tests/skills.lua       # 各 agent kind 的命令/skill 发现
nvim -l tests/comments.lua     # 批注存储/extmark/格式化
nvim -l tests/sessions.lua     # 会话存储 + 各 kind 续接参数
nvim -l tests/agents.lua       # kind 发现 + 默认 kind/model 存储
nvim -l tests/watch.lua        # 实时监视（fs_event 重载/重命名/合并/hunk 评审/采纳回退/冲突/流）
# herdr 内的实机端到端（专用测试 tab，退出时自动关闭）：
nvim --headless -l tests/e2e.lua
```

## AI 开发

本插件由 AI 编程智能体构建 —— [opencode](https://opencode.ai) 运行在
[herdr](https://herdr.dev/tui/) 窗格中 —— 由人类主导与评审。人类设定目标
与约束；智能体调研社区实现（herdr-nvim、herdr-context、gitsigns.nvim、
live-autoread.nvim、claudecode.nvim），编写代码与测试，并用无头
单元/集成运行和对真实 herdr agent 的实机端到端测试验证每次改动。每个
功能都带着通过的测试交付；提交历史反映了这一迭代、可验证的过程。上方
[评审报告](#评审报告)记录了对成品插件的多席位评审，包括哪些评审论断被
证据否决。

恰如其分，它正是产出它的那套工作流的工具：从 Neovim 向 herdr agent
询问代码。

## 许可证

MIT —— 见 [LICENSE](LICENSE)。