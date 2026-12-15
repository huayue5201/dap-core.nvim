# dap-core.nvim

> **仓库拆分（2026-12）**：本仓库只包含 core（协议/会话状态机/断点框架/适配器/launch.json/dap-ai）与 `dap-ext`。UI 已拆到独立仓库 `dap-ui.nvim`（`lua/dap-ui`，依赖本仓库，提供 `:DapCoreUI` 命令、dapview 布局、断点 sign/行内值/hover/REPL/反汇编/内存视图等；文档见该仓库 README 与 UI-DESIGN.md）。下面的 UI 章节保留为历史设计说明，实际安装请两个仓库都装。



DAP 的**核心**：会话、断点、能力协商、状态机。

不做 UI。不做 keymap。不做 adapter 安装器。不做 REPL。

存在的理由只有一个：**让"新增一种断点类型"变成写一个 table**，而不是改核心。
UI / AI / 未来的任何东西都只是在这个核上做投影。

```lua
require("dap-core").setup({})

-- 唯一写入口：意图（纯数据）
require("dap-core").apply({
	type = "breakpoint.add",
	kind = "function",
	payload = { name = "mymodule.run", hit_condition = ">3" },
})
```

```
UI / AI / 命令行  ──apply(intent)──▶  core  ──整表替换──▶  adapter
                  ◀──on(event)────   (真值)   ◀──事件────
                  ◀──snapshot()───
```

## 设计原则

1. **真值唯一**。断点/会话状态的唯一真相在 core 里，UI 不持状态，只渲染 `snapshot()`。
2. **类型是声明式描述符**。新断点类型 ≈ 一个 table，core 不知道有哪些类型。
3. **状态机显式**。合法转移写在一张表里，非法转移报错，而不是"碰巧能用"。
4. **一致性由 sync 负责**。core 不"通知 adapter 某条断点变了"，而是按 DAP 的语义
   整组重发。这样 adapter 漂移、断线重连、多会话都退化成同一个问题。
5. **事件带命名空间**。`<domain>.<what>`，订阅方按前缀过滤。
6. **能力协商集中且只读**。`caps:supports(key)` 是唯一的问法，未协商 = 不支持。
7. **core 不认识"用户"**。不弹输入框、不跳窗口、不弹通知；需要外部能力时经 `env` 注入。

反过来说，如果你的功能需要"读一下现在有哪些断点然后改一个"，那它就不该在 core 里实现，
而应该 `snapshot()` + `apply()`。

## 断点类型 = 一个描述符

```lua
local registry = require("dap-core.breakpoint.registry")
local bp = require("dap-core.breakpoint")  -- 内置类型

bp.register_defaults(registry.new())

-- 假设某 adapter 支持 "watch expression" 断点
registry:register({
	name = "watch",
	label = "Watch",
	position = "named",             -- source | named | address | none
	scope = "global",               -- buffer | global
	request = "setWatchBreakpoints",
	capability = "watch_breakpoints",
	required = { "expression" },
	encode = function(bp)
		return { expression = bp.payload.expression }
	end,
	decode = function(el, bp)
		return { status = el.verified and "verified" or "rejected" }
	end,
})
```

由此自动获得：校验、去重、能力门禁、去抖、整表替换、响应回填、快照、
持久化白名单（`persist`）、导出顺序（`order`）。

同 `request` + 同 `scope` 的类型自动合并进 **一个** DAP 请求（`group_key`）——
这正是 `source` 与 `column` 的关系：`column` 不是独立协议请求，而是 `setBreakpoints`
里 sourceBreakpoint 的一个可选字段。核心用分组表达这件事，而不是给 column 开后门。

内置：`exception` `source` `column` `function` `data` `instruction`。

`exception` 是"形状不同"的证据：DAP 里它是 `setExceptionBreakpoints{ filters }`，
不是"位置 + 元素"。所以描述符还有两个组级钩子 —— 有了它们，core 里不需要任何
`if request == "setExceptionBreakpoints"` 分支：

```lua
-- 组级请求参数（替代默认的 { breakpoints = { encode(bp), ... } }）
payload = function(entries, opts)   -- opts = { scope_key, caps }
	return { filters = { "raised" } }
end,
batch = true,   -- 响应不是逐条对应：请求成功即视为这组全部生效
```

于是 UI 建异常断点与建行断点走同一条路：`apply{ type="breakpoint.toggle_at", anchor={ filter="raised" } }`，
`snapshot().exception_filters` 给出 adapter 声明的可选过滤条件。

## 公开契约

| API | 说明 |
| --- | --- |
| `setup(opts)` | 组装。`opts.env` 可注入调度/通知（纯 Lua 宿主）；重复调用是"重建" |
| `reconfigure(opts)` | 只换参数、不重建：断点、会话、监听器都留着（`path_mappings` / `request_timeout` 会推给已有会话） |
| `apply(intent)` | 唯一的写入口，返回结果或结构化错误，**不抛异常、不等待往返** |
| `snapshot()` | 纯数据快照，给 UI/AI（`sessions` / `active_session` / `breakpoints` / `kinds`） |
| `resolve(anchor)` | 光标锚点 → 已有断点 + 可建类型（同步只读，UI 靠它不认识断点类型） |
| `on(event, fn)` | 订阅，返回 `{ off() }` |
| `query(name, args, cb)` | 只读异步查询（`stack_trace` / `variables` / `evaluate` / `source` / `modules` / `loaded_sources` / `goto_targets` / `step_in_targets` / `completions` / `exception_info` / `disassemble` / `read_memory` / `breakpoint_locations` / `configurations`）；`args.session_id` 指定会话 |
| `session(id?)` / `sessions()` | 活跃会话 / 所有登记会话（含已 detached 的"上次会话"） |
| `launch(target, overrides)` | 按名字 / 下标 / 表启动，做变量替换与 adapter 解析 |
| `configurations` / `configurations[ft]` | 纯表：`dap.configurations.<filetype> = { ... }`；`configurations()` 兼容旧 API 返回扁平列表 |
| `configurations_for(filetype?)` | 某 filetype 下的配置列表（省略则取当前 buffer） |
| `adapters` / `adapters()` | 纯表：`dap.adapters.<name> = { type = "executable\|server\|spawn_tcp", ... }`；`adapters()` 返回已注册 type 列表 |
| `register_transport(name, open)` / `transports()` | 传输方式的唯一扩展点：`stdio` / `tcp` / `spawn_tcp` 是内建条目，`websocket` 之类从这里进来 |
| `log(opts)` | 线日志：`tail()` / `clear()`；`setup{ log = { path=..., level="debug" } }` |
| `register_breakpoint_kind(desc)` | 扩展点：新增一种断点类型只需注册描述符（可运行的例子见 `examples/assert-kind/`） |
| `save_breakpoints(path?)` / `load_breakpoints(path?)` | 断点落盘（`setup{ breakpoint_file = path }` 则自动读、变更自动写） |
| 远程路径映射 | `setup{ path_mappings = { { remote, local } } }`，或配置里 `pathMappings` / `sourceFileMap`；只在协议边界翻译，store/snapshot 永远是本地路径 |
| `run_to_cursor(line, opts)` | 运行到光标：放一次性断点 → 等 setBreakpoints 响应 → 继续；命中后断点自动删除 |
| `set_variable{ variables_reference, name, value }` / `set_expression{ expression, value, frame_id? }` | 改变量；成功后发 `variable.changed`（值是 adapter 回报的，可能被它转换类型） |
| `query("data_breakpoint_info", { variables_reference, name })` | 问 adapter 这个变量能不能做数据断点（`dataId` + `canPersist`） |
| `watches()` / `add_watch(expr)` / `remove_watch(id)` / `refresh_watches()` | 监视表达式（core 持有：每次停住按当前帧求值，继续运行即清结果） |
| `save_watches(path?)` / `load_watches(path?)` | 监视表达式落盘（只存表达式，不存结果） |

意图：`breakpoint.add/add_at/toggle_at/remove/patch/set_enabled/toggle/clear/import`、
`session.start/launch/stop/restart/request/focus`、`config.add/remove/set_input`。
`breakpoint.patch` 额外接受 `unset = {"condition"}`：清空字段必须显式声明（`nil` 与“没提这个 key”同义）。
会话类意图都接受 `session_id`；不传即"活跃会话"。`session.launch` 在活跃会话仍活着时
会自动新开一个（py + go 可同时调）。

会话层的三条策略（都不属于 DAP 协议，属于"别让调用方永远等下去"）：

| 能力 | 入口 | 说明 |
| --- | --- | --- |
| 请求超时 | `setup{ request_timeout = 30000 }` / `session:set_command_timeout(cmd, ms)` | 到点回 `request_timeout` 错误并摘掉 pending；`0` = 不超时（`launch`/`attach` 默认如此） |
| 反向请求 | `session:on_request(fn)` / `env.run_in_terminal` | 处理 `runInTerminal`、`startDebugging` 等；没人处理就明确回失败，而不是让 adapter 挂着 |
| 集成终端 | `require("dap-ui").terminal()` | `runInTerminal` 落到 nvim 的 terminal 窗口里，debuggee 的 stdout/stderr 看得见；`setup{ terminal = { height, auto_close, keep_focus } }` |
| 重启 | `core.restart{ arguments?, mode? }` | 默认整轮重启（断开旧 adapter → 用同一 spec 重新 spawn，断点在 store 里自己回来）；`mode="request"` 且 adapter 支持 `restart` 时原地重启 |

`add_at` / `toggle_at` 是 UI 的主路径：调用方给锚点（`{path, line, column}` 等），
由描述符的 `from_anchor` 翻译成 payload：

```lua
core.apply({ type = "breakpoint.toggle_at", anchor = { path = file, line = 12 } })
core.apply({ type = "breakpoint.toggle_at", anchor = { path = file, line = 12, column = 4 }, kind = "column" })
-- 改条件/日志点：patch 只合并不删，清空要显式 unset
core.apply({ type = "breakpoint.patch", id = bp.id, payload = { condition = "x > 0" }, unset = { "log_message" } })
```

事件：`session.state` `session.stopped` `session.continued` `session.terminated`
`session.restarted` `session.reverse_request` `session.unhandled_request`
`session.event.<name>` `breakpoint.added/updated/removed/cleared`
`sync.sent/done/failed`。


## 配置项（图标 / 颜色 / 高亮）

`require("dap-ui").setup{...}` 可配的常用项：

```lua
require("dap-ui").setup({
  layout = "dapview", -- "dapview" | "split" | "panel"
  signs = {
    enabled = true,          -- 是否渲染断点 sign
    load_buffers = false,    -- 是否为断点文件强制 bufload
    -- 状态图标（必须 1-2 个显示宽度）
    icons = {
      verified = "●", pending = "◐", rejected = "✕", error = "!",
      unsupported = "⊘", disabled = "○",
      -- 按断点类型的图标（同一行只有该类型时覆盖状态图标）
      kinds = { column = "▏", ["function"] = "ƒ", data = "◆", instruction = "⌁", exception = "!" },
    },
    -- 优先级（数字越大越优先）
    priority = { verified = 20, pending = 10, rejected = 30, error = 40, unsupported = 50, disabled = 5 },
    -- 颜色：值可以是 "#rrggbb"、{ fg = "#..." } 或 { link = "Group" }
    highlights = {
      verified = "#98c379", pending = "#e5c07b", rejected = "#e06c75",
      error = "#e06c75", unsupported = "#7f8c8d", disabled = "#5c6370",
      count = { fg = "#7f8c8d" }, vtext = { link = "Comment" },
      line = { bg = "#2d3340" }, -- 断点行高亮（需开启 line_highlight）
      kind_column = "#98c379", kind_function = "#56b6c2", kind_data = "#c678dd",
      kind_instruction = "#d19a66", kind_exception = "#e5c07b",
    },
    line_highlight = true, -- true | false | { enabled = true, hl = "DapCoreBreakpointLine", priority = 10 }
    -- 行尾虚拟文本
    vtext = {
      enabled = true,
      cond_prefix = "cond: ", hit_prefix = "hit: ", log_prefix = "log: ",
      cond_max = 32, hit_max = 16, log_max = 32,
      count_format = "×%d",
    },
  },
  stopped = { -- 停住行高亮
    enabled = true, jump = false,
    hl_group = "DapCoreStoppedLine",
    highlight = { bg = "#3a3f4b" }, -- "#rrggbb" / { bg = ... } / false（关闭）
    priority = 200,
  },
  dapview = {
    icons = { breakpoint = "●", pending = "", disabled = "", expanded = "󰅀 ", collapsed = "󰅂 " },
    highlights = { FileName = "#c8c8c8", TabSelected = "TabLineSel", FrameCurrent = { fg = "#e5c07b" } },
    windows = { position = "below", size = 0.25 },
    winbar = {
      show = true, default_section = "watches", show_keymap_hints = true,
      controls = { enabled = true, position = "right" }, -- 鼠标可点的步进/继续/终止按钮条
    },
  },
})
```

## 配置与 adapter

`core` 只做 launch.json 的**语义**那一半（变量、覆盖、按名字选），不做文件格式那一半
（jsonc、注释、schema 提示属于 UI/发行版）。

```lua
core.setup({
	-- 内置 debugpy / delve；其他 adapter 显式注册一条"能说 DAP 的命令"
	-- （delve 是 TCP server，transport = { kind = "spawn_tcp", ... } 已经内置）
	adapters = {
		{
			type = "lldb",
			command = "codelldb",
			args = { "--port", "0" },
			-- 或者 transport = { kind = "tcp", host = "127.0.0.1", port = 5678 }
		},
	},
	configurations = {
		{ name = "Python: 当前文件", type = "debugpy", request = "launch",
		  program = "${file}", cwd = "${workspaceFolder}" },
	},
	inputs = { port = 5678 },   -- ${input:port}
})

core.launch("Python: 当前文件")          -- 名字
core.launch(1, { program = "other.py" }) -- 下标 + 覆盖（picker 里改参数就是它）
```

支持的变量：`${workspaceFolder}` `${workspaceFolderBasename}` `${file}` `${relativeFile}`
`${fileBasename}` `${fileBasenameNoExtension}` `${fileDirname}` `${fileExtname}`
`${env:NAME}` `${input:ID}`。

**变量缺失不会被静默吞掉**：返回 `unresolved_input`（带 `detail.input`）或
`unknown_variable`（带 `detail.variable`）。所以 UI 的流程是"launch 失败 → 看 code →
弹输入框 → `apply{ type="config.set_input" }` → 再 launch"，AI 的流程是"看 code → 问用户"。
`${command:...}` 明确报 `unsupported_variable`，而不是假装支持。

## 快速上手（debugpy）

装法：把仓库放进 `rtp`（`plugin/dap-core.lua` 只做懒加载，不注册键位、不抢焦点）。

```lua
-- 1) 跑一次自检：看你机器上哪些 adapter 可用
vim.cmd("checkhealth dap-core")
```

最小配置（复制就能用）：

```lua
local dap = require("dap-core")
local ui = require("dap-ui")

-- 和 nvim-dap 一样：纯表，直接赋值；filetype 就是绑定键
dap.adapters.python = { type = "executable", command = "python3", args = { "-m", "debugpy.adapter" } }
dap.adapters.delve  = { type = "spawn_tcp", command = "dlv", args = { "dap", "--listen=127.0.0.1:{port}" },
                        ready_pattern = "DAP server listening" }
dap.configurations.python = {
	{ name = "Python: Current File", type = "python", request = "launch",
	  program = "${file}", cwd = "${workspaceFolder}" },
	-- 配置字段可以是函数（同 nvim-dap）：运行时求值
	-- program = function() return vim.fn.input("Path to executable: ") end,
}

-- 也支持 nvim-dap 风格的 server + executable（${port} 占位符）与 command 候选列表：
-- dap.adapters.codelldb = {
--   type = "server", host = "127.0.0.1", port = "${port}",
--   executable = { command = { "codelldb", "~/.local/share/nvim/mason/bin/codelldb" },
--                  args = { "--port", "${port}" } },
-- }

dap.setup()
ui.setup({ panel = { auto_open = true } })
ui.keymaps()  -- <F5> <F9> <F10> <F11> <F10>/<S-F11> <S-F5> <leader>du / dR / dg / dL / dl / dr / ]B / [B
```

adapter 描述符和 launch 配置由用户自己管理（与 nvim-dap 的 `dap.adapters.*` / `dap.configurations.*` 一致）：
`dap.setup()` 不会自动注册任何 adapter，`dap-ui.setup()` 也不会自动生成语言配置或读取 launch.json。
`examples/adapters/lua/dap-ext/adapters/` 提供了可直接复制到你自己配置里的示例描述符。

之后：`<F9>` 下断点 → `<F5>`：有 filetype 绑定配置直接启动，否则选配置（或 `:DapCoreUI launch <名字>`）。
再启动一次直接 `<F5>`：**记住本项目上次用哪个配置**（`dap-ext.projects`，存在
`stdpath("state")/dap-core/projects.json`），`<leader>dL` 显式重跑上次那个。
项目 `.vscode/launch.json` 需显式调用 `require("dap-ui").load_launch_json()`（`:DapCoreUI discover`）。

`<leader>dg` 是"运行到光标行"：走 DAP 的 `goto`（先 `gotoTargets` 再 `goto`）加一个一次性断点兜底。

校验一条配置长什么样：

```lua
local core = require("dap-core")

core.setup({
	configurations = {
		{ name = "Python: 当前文件", type = "debugpy", request = "launch",
		  program = "${file}", cwd = "${workspaceFolder}", console = "internalConsole" },
	},
})

core.apply({
	type = "breakpoint.toggle_at",
	anchor = { path = vim.fn.expand("%:p"), line = vim.fn.line(".") },
})

core.launch("Python: 当前文件")

core.on("session.stopped", function(e)
	core.query("stack_trace", { thread_id = e.thread_id }, function(err, frames)
		print(vim.inspect(frames[1].source.path), frames[1].line)
	end)
end)
```

## 与 nvim-dap 的关系

不替代，不依赖。两者可以同时装：`dap-core` 不注册任何全局命令、sign、高亮。
如果你要的是"今天就能用的调试器"，用 nvim-dap；要的是"能长出自己断点类型的核"，用这个。

## 状态

| 部分 | 状态 |
| --- | --- |
| 状态机 / transport / protocol / session | 可用 |
| 断点框架（5 种内置类型、配置期同步、响应回填） | 可用 |
| 锚点解析（`from_anchor` / `matches` / `toggle_at` / `resolve`） | 可用 |
| 会话策略（请求超时、反向请求、restart、关闭钩子） | 可用 |
| adapter 注册表 + configuration/变量替换 | 可用 |
| 线日志（环形缓冲 + 落文件） | 可用 |
| 断点反馈回写（`verified` / 行号修正 / `removed`） | 可用 |
| exception 断点（组级 payload `filters`） | 可用 |
| `setVariable` / `setExpression` / `variables` 分页 | 可用 |
| output 分类（`category`）/ progress 事件 | 可用 |
| 断点落盘（描述符 `persist` 白名单） | 可用 |
| 多会话并发（每会话断点状态 `bp.sessions`，聚合看 `bp.status`） | 可用 |
| 测试 | 403 单测（`luajit tests/run.lua`）+ 31 个端到端脚本（`scripts/test.sh` 一次跑完，`scripts/test.sh python` 只跑相关的） |
| `dap-ui`：断点 sign + 停住行高亮 + 状态栏（第一刀） | 可用 |
| `dap-ui`：面板（线程 / 栈 / 变量 / 断点 / 监视 / 输出）、hover、inline values | 可用 |
| 监视表达式（core 持有 + 停住自动求值 + 落盘） | 可用 |
| 标准键位（`dap-ui.keymaps`，显式启用） | 可用 |
| 集成终端（`runInTerminal` → nvim 终端窗口） | 可用 |
| 改变量的值（面板变量行 `e`，或 `set_variable`） | 可用 |
| 运行到光标（`<leader>dR`，一次性断点） | 可用 |
| 远程调试路径映射（`pathMappings` / `sourceFileMap`） | 可用 |
| 模块 / 已加载源码列表（面板「模块」section） | 可用 |
| `dap-ui`：断点编辑表单（条件 / 命中 / 日志点）、异常断点 picker | 可用 |
| 第三方断点类型示例（`assert` 断点，只用公开 API） | 可用（`examples/assert-kind`） |
| `dap-ai`：上下文投影 + 工具描述（不接模型、不发网络请求） | 可用 |
| `dap-ext`：launch.json（jsonc）读取 + compounds | 可用 |
| `dap-ui`：三种排布 —— `layout="panel"`（单窗口切 section）、`layout="split"`（栈 / 监视+断点 / 输出 三块并排）、`layout="dapview"`（复刻 nvim-dap-view：单窗口 + winbar 标签页 + 同款图标/高亮/键位） | 可用 |
| `dap-ui`：变量分页（「加载更多」）、折叠全部、进度条、会话 section | 可用 |
| `dap-ui`：断点按文件分组、输出独立窗口（`:DapCoreUI console-win`） | 可用 |
| `dap-ui`：查询入口（异常详情 / 跳转目标 / 补全 / 反汇编 / 读内存 / 数据断点） | 可用 |
| `dap-ai`：提示模板（`ai.prompt("explain_stop")`）、上下文分页（`frame_offset` / `var_offset`） | 可用 |
| `dap-mcp`：把工具表暴露成 MCP server 的示例（纯函数 `handle`） | 可用（`examples/mcp`） |
| 示例 adapter 描述符：debugpy / delve / lldb-dap / codelldb / netcoredbg / jdtls / js | 见 `examples/adapters/`（不随插件自动注册；复制到自己的配置后 `register_adapter`） |
| 真实按键流程（F9 → F5 → 面板/行内值 → F10 → F5） | 有端到端测试 `tests/integration_user_flow.lua` |
| 实测能调试的语言 | **Python（debugpy 1.8）**、**Go（delve 1.27）**、**Rust（lldb-dap，Xcode CLT 自带那份）** 有端到端集成测试；C/C++ 同一个 lldb-dap 描述符可直接用（未单独测），JS/C#/Java 未验证 |
| 传输方式 | `stdio`（debugpy/lldb-dap/codelldb…）、`tcp`（attach 到已有端口）、`spawn_tcp`（adapter 自己是 server：起进程 → 等它报"在听了" → 连上去，delve 用它） |
| `doc/dap-core.txt`（`:help dap-core`）、`plugin/` 加载器、CI | 可用 |
| `dap-core.schema`：adapter 字段契约（校验/默认值/表单字段） | 可用 |
| launch 表单 + 缺值 `${input:}` 追问 | 可用 |
| compounds：启动（多会话成组）+ UI 入口 | 可用 |
| launch.json 自动发现 + 文件类型绑定 + `prepare` 钩子 | 可用 |
| `config.schema`：字段契约作为数据暴露给 AI | 可用 |
| adapter 字段契约（`configurationAttributes`）校验 + 表单字段 | 可用 |
| `startDebugging` 子会话（`session.child_started` / `parent_id`） | 可用 |
| `gotoTargets` 的实际跳转动作 | 可用（`<leader>dg` + `session.goto` 意图） |
| 显式 `load_launch_json()` + 用户管理的 launch 配置 / filetype 绑定 | 可用（不再自动生成语言配置） |
| 命中次数（`hitBreakpointIds` → `bp.hit_count`，断点行显示 `×N`） | 可用 |
| 断点行号漂移对账（buffer 插/删行 → `dap-ui.drift` 平移后 patch 回 store） | 可用 |
| step-in-target 选择器（`ui.step_into_target()` / `<leader>di` / `:DapCoreUI step-target`） | 可用 |
| 反汇编 / 内存 section（`ui.views.disasm` / `ui.views.memory`，默认注册；`views = false` 可关） | 可用 |
| 语言配置生成 + docker 包装（`dap-ext.recipes`：python/go/pytest/rust/docker） | 可用 |
| 内置描述符探测：js（`dapDebugServer.js`）、netcoredbg、jdtls jar | 可用（探不到时报可读错误） |

阶段二：`dap-ui` 与 core 同仓、独立命名空间（`lua/dap-ui/`），只读 `snapshot()`、只 `apply()`；
`tests/spec_ui_boundary.lua` 守着这条边界（UI 只能 require `dap-core` / `dap-core.env` / `dap-core.util`），
所以将来真要拆成独立插件，只是移动目录 + 改 require 前缀。

### dap-ui

```lua
require("dap-core").setup({})
require("dap-ui").setup({
	signs = { enabled = true, load_buffers = false },  -- load_buffers: 给未打开的断点文件也 bufload
	stopped = { enabled = true, jump = false },        -- jump: 停住时直接跳过去（默认不抢焦点）
	statusline = true,
	panel = { width = 60, auto_open = true, jump_to_frame = true },
	layout = "panel",  -- "split"：三块并排；"dapview"：复刻 nvim-dap-view（单窗口 + winbar 标签页）
	split = { width = 40, height = 8 },
	-- layout = "dapview" 时：
	dapview = {
		winbar = {
			sections = { "watches", "scopes", "exceptions", "breakpoints", "threads", "repl", "sessions", "console" },
			default_section = "watches",
			show_keymap_hints = true, -- 标签后面显示 [W] [S] ...
			controls = { enabled = false, position = "right" }, -- 播放/单步/终止按钮（Nerd 图标）
		},
		windows = { size = 0.25, position = "below" }, -- below / above / left / right
	},
	inline = { enabled = true, scope = "loc", max = 20 }, -- 停住时在源码里贴 `name = value`
	hover = { enabled = true, on_cursor_hold = false }, -- CursorHold 自动求值（默认关，省 adapter 往返）
})
vim.opt.statusline:append("%{v:lua.require'dap-ui'.status()}")

require("dap-ui").commands()  -- :DapCoreUI enable|disable|toggle|refresh|open|close|panel|hover|repl|edit|exceptions|launch|config
```

符号：`●` verified、`◐` pending、`✕` rejected、`!` error、`⊘` unsupported、`○` disabled；
同一行多个断点合成一个 sign 并在行尾显示 `×n`（取最需要注意的状态）。
行尾还会显示断点附加信息：`cond: ...` / `hit: ...` / `log: ...` / `×命中次数`（中英文混排按宽度截断）。

表单（断点编辑 / 函数断点 / 列断点 / 数据断点 / 硬件断点 / 异常断点 / launch 配置）：
每个字段一个带边框的输入框，聚焦字段边框高亮（蓝/灰），`Tab`/`<S-Tab>` 切字段，
输入时 `<Up>`/`<Down>` 翻字段历史，`<C-s>` 或普通模式 `<CR>` 提交，`<Esc>`/`q` 取消；
输入框挂 LSP omnifunc 补全，多行/多选字段自动增高（最多 6 行），`<Space>` 勾选 `✔`/切换 `on`/`off`。

断点持久化：`require("dap-ext.breakpoint_state").setup()` 会在
`stdpath("state")/dap-core/breakpoints/<项目名-hash>.json` 按项目自动存取断点（只存用户意图），
切换项目（`DirChanged`）自动保存旧项目、载入新项目；重启 Neovim 后断点与条件/日志点都会恢复。
启动/退出/失败都有 `vim.notify` 提示，失败时给下一步建议（program 不存在 → 先构建，
adapter 不在 PATH → `:checkhealth dap-core`，连接失败/协议断开 → 看 `:DapCoreUI log` 的 wire 日志）。

面板：一个窗口、winbar 切 section（`栈` / `断点`），停止时自动开、不抢焦点。
`栈` 里是线程 → 栈帧 → 作用域 → 变量，变量按需查询（展开才 `variables`，不预取整棵树）；
`<CR>`/`o` 展开或选中、`<Tab>` 切 section、`r` 重新求值、`q` 关面板。
面板 section：`栈` / `断点` / `监视` / `输出`，`<Tab>`/`<S-Tab>` 或点 winbar 切换。

`layout = "dapview"`（复刻 nvim-dap-view）：底部单窗口，winbar 标签页 `Watches [W]  Scopes [S]  Exceptions [E]
Breakpoints [B]  Threads [T]  REPL [R]  Sessions [K]  Console [C]`，可点击；`]v`/`[v` 切换、`[V`/`]V` 首尾、
`g?` 帮助、`q` 关闭。各 section 键位与 nvim-dap-view 一致：`<CR>` 展开/跳转，watches 的 `a`/`e`/`d`/`c`，
breakpoints 的 `i`/`d`/`s`/`m`，scopes 的 `s`（改变量值）/`y`（复制值）/`w`（加为监视），exceptions 的 `s`/`x`，
console 的 `c`（清空）/`y`（复制当前行）/`/`（过滤输出），REPL 的 `R` 复用持久 REPL buffer。
winbar 右侧显示会话状态（启动中/运行中/已暂停/已退出/已结束/启动失败）；无断点秒退时面板保留在 Console 方便看输出与退出码。
跳帧默认把光标挪到源码窗口但焦点留在面板（`jump_to_frame = false` 可关）。

行内值：停住时取当前帧的 `Locals` 作用域，把变量贴到它在这个 buffer 里第一次出现的行
（找不到就贴停住行），resume 即清空。不预取、不缓存，只查一次。

输出：面板第三个 section（`输出`）收 `session.output` + adapter 的吞输出（stdout/stderr 按 category 染色）。
`e` 或 `:DapCoreUI repl` 输入表达式（`context="repl"`，用当前选中帧求值），`c` 清空。
程序化调用：`require("dap-ui").repl("a + b")`。

标准键位（**显式调用才生效**）：

```lua
require("dap-ui").keymaps()                    -- <F5> 继续/启动、<F9> 断点、<F10>/<F11>/<S-F11> 单步、<F6> 暂停、<S-F5> 停止、<leader>du 面板
require("dap-ui").keymaps({ defaults = false, mappings = { ["<F7>"] = "restart" } })
require("dap-ui").keymaps({ prefix = "<leader>x", mappings = { ["<F5>"] = "continue_or_launch" } })
```

动作表是 `dap-ui.keymaps.actions`（`continue_or_launch` / `stop` / `restart` / `toggle_breakpoint` /
`step_over` / `step_into` / `step_out` / `pause` / `toggle_panel` / `evaluate` / `goto_current_line` /
`next_breakpoint` / `prev_breakpoint` / `launch_last` / `toggle_log` / `toggle_repl_buffer`），每个都是
"读 snapshot → 发一个意图"，没有自己维护的状态。默认映射：`<leader>dg` 运行到光标、`<leader>dL` 重跑上次配置、
`<leader>dl` 日志窗口、`<leader>dr` REPL buffer、`]B`/`[B` 跨文件跳断点。

监视表达式：`require("dap-ui").add_watch("len(items)")` 或面板 `监视` section 里 `a` 添加、`e` 改、
`x` 删、`t` 启停、`r` 重求值、`c` 清空。表达式由 **core** 持有（`snapshot().watches`），
每次 `stopped` 按当前帧自动求值，`continued`/`exited` 清结果——UI 关掉也不会丢，AI 也能读。

断点编辑：面板的 `断点` section 里 `e` 打开表单（条件 / 命中次数 / 日志点一次填完，值回填自现有断点，
清空即删除该字段），`x` 删除、`t` 或 `<CR>` 启停。表单有字段历史，输入框挂了 LSP 补全。
异常断点：`:DapCoreUI exceptions`（`require("dap-ui").exceptions()`）打开同一个表单的多选版本，
filter 列自 `snapshot().exception_filters`，勾上即 `breakpoint.add_at{filter=…}`。

悬停求值：`:DapCoreUI hover`（或 `require("dap-ui").hover()`）把光标下的词/可视选区
交给 `evaluate`，结果进浮窗；`hover.on_cursor_hold = true` 可绑到 CursorHold。
自己映射的话：`vim.keymap.set("n", "K", function() require("dap-ui").hover() end)`。

UI 侧的约束（状态白名单、extmark sign、面板形态、行漂移对账）已固化成 `UI-DESIGN.md`，动手前先读它。

**扩展点（第三方插件用，core/dap-ui 不改一行）**：

```lua
local ui = require("dap-ui")

-- 1) 注册一个面板 section（进左/右/底窗口组）
ui.register_section({
	name = "regs", title = "寄存器", group = "right",
	rows = function(st, snap) return { { id = "reg:pc", kind = "reg", text = "pc = 0x1234" } } end,
	on_select = function(row, ctx) ctx.panel.open_file(row.node.path, row.node.line) end,
	keys = { r = function(row, ctx) end },
})

-- 2) 命名流窗口（RTT / 反汇编 / 任意文本流；批量追加、一次重绘、环形裁剪）
ui.open_stream("rtt:0", { height = 6, title = "RTT 0" })
ui.streams.append("rtt:0", "tick 1\n")     -- 不存在时自动开（可在 socket 回调里直接调）
ui.close_stream("rtt:0")
ui.streams.close_all()

-- 3) 日志窗口 / 持久 REPL
ui.log_window()      -- :DapCoreUI log
ui.repl_buffer()     -- :DapCoreUI repl-buf，独立 buffer 的 REPL（历史、补全）

-- 4) 任意 DAP 请求：core.query 透传（read/writeMemory、goto、disassemble…）
core.query("write_memory", { memory_reference = "0x20000000", offset = 0, data = "AQID" }, cb)
```

示例插件在 `examples/embedded`：只依赖上面这些公开 API，就实现了 probe-rs 的 RTT 流
（`session.event.probe-rs-rtt-data` → 流窗口）和一个内存 section（`read_memory` / `write_memory`）。
它是"扩展点够不够"的验收标准：写它时没有改 core 一行。

**从 VS Code 扩展生成描述符**：`contributes.debuggers[].configurationAttributes` 本身就是 JSON Schema，
所以字段校验/表单可以照搬，只有启动方式需要你给：

```lua
require("dap-ext.from_package").register(core, "/path/to/ext/package.json", {
	command = "node", args = { "/path/to/ext/out/debugAdapter.js" },
})
```

**一键一个适配器文件（类似 `lsp/`）**：可选的 `dap-ext.adapters_dir` 扫描 runtimepath 里的
`dap/*.lua`（通常是配置根目录下的 `dap/` 文件夹），按文件名排序加载，把每个文件返回的
`adapters` / `configurations` 合并进 `core.adapters` / `core.configurations`：

```lua
-- nvim/dap/python.lua
return {
	adapters = {
		debugpy = { type = "executable", command = { "python3", "python" }, args = { "-m", "debugpy.adapter" } },
	},
	configurations = {
		python = {
			{ name = "Python: Current File", type = "debugpy", request = "launch", program = "${file}" },
		},
	},
	-- setup = function(dap) ... end,  -- 可选：需要注册动态逻辑时
}
```

```lua
local dap = require("dap-core")
require("dap-ext.adapters_dir").load()  -- core 不自动加载，由用户显式调用
dap.setup()
```

同一 filetype 的多个文件会合并（同名 `name` 覆盖）；core 本身不读文件系统，这个约定是
`dap-ext` 的可选层。
## 配置文件：launch.json 与字段契约

DAP 规范**不定义**配置文件格式（`LaunchRequestArguments` 只说"Additional attributes are
implementation specific"）。事实标准是 VS Code 的 `launch.json` + 变量替换 + `contributes.debuggers`
里那份 JSON Schema。我们两边都对齐，但只做"读"和"校验"，不自造格式：

```lua
-- 1) 读 .vscode/launch.json（jsonc：注释、尾逗号），注册进 core
require("dap-ext.launchjson").load(require("dap-core"), ".vscode/launch.json")
-- 或者自动发现：从 cwd 往上找，越出 .git 就停（不跨项目误读）
require("dap-ext.launchjson").load_discovered(require("dap-core"))
-- → { added = 3, inputs = 1, compounds = {...}, failed = {...} }
local res = require("dap-ext.launchjson").launch_compound(core, data, "both")
-- → { compound="both", sessions={"…"}, failed={} }；数据参数只为兼容，实际走 core 意图

-- 2) adapter 自带字段契约（package.json 的 contributes.debuggers）
local Schema = require("dap-core.schema")
for _, dbg in ipairs(Schema.from_package(vim.json.decode(pkg_json))) do
  core.register_adapter({ type = dbg.type, command = "…", schema = dbg.attrs })
end
```

注册了 `schema` 之后，`resolve` 会在**发请求前**垫默认值并校验：

```lua
core.launch("bad")  -- → invalid_config，detail.problems = { { key="program", problem="missing" } }
```

`Schema.fields(attrs, config)` 给出表单字段（`kind = "text" | "bool" | "option" | "list"`，
带默认值/必填/枚举），UI 表单和 `dap-ai` 的工具参数都能从这一份派生；
`core.config_fields(type, request, config)` 是给 UI 用的稳定入口（不必 require 内部模块）。
`Schema.from_fields(fields, values)` 反向还原（数组按逗号分隔）。

### 启动配置、反汇编/内存视图与语言配方

```lua
ui.setup({
	views = { disasm = true, memory = true },         -- 默认值；false 关掉
})

ui.load_launch_json()                         -- 显式读取项目 launch.json（:DapCoreUI discover；默认不自动读）
ui.step_into_target()                         -- stepInTargets 选择器
ui.views.disasm.refresh()                     -- 反汇编当前帧（面板「反汇编」section，r 刷新）
ui.views.memory.refresh({ address = "0x1000" }) -- 读内存（面板「内存」section，a 改地址 / w 写 hex）

local recipes = require("dap-ext.recipes")
core.apply({ type = "config.add", config = recipes.python({ module = "myapp" }) })
core.apply({ type = "config.add", config = recipes.go({ mode = "exec", program = "./bin/app" }) })
-- docker：把任意 adapter 描述符包进 `docker exec -i <container>`
core.register_adapter(recipes.docker(my_debugpy_def, "dev"))
```

### 启动表单与 `${input:}`

```lua
require("dap-ui").pick_config()          -- 选配置 → 启动（:DapCoreUI launch）
require("dap-ui").launch("py 调试")       -- 按名字启动（:DapCoreUI launch py 调试）
require("dap-ui").edit_config(config)    -- 字段表单（:DapCoreUI config）：来自 adapter schema，
                                         -- 没 schema 的 adapter 退化成"配置里已有的标量字段"
```

字段值直接是 buffer 行（和断点表单同一个浮窗）：数组用逗号分隔、布尔用勾选、空串=不传这个键、
`object` 字段（`env` 之类）不上表单——原配置里的那份原样保留。

`${input:...}` 缺值时不静默失败：`launch` 报 `unresolved_input`（`detail.input` 指明是哪个 id），
`dap-ui` 自动弹一次表单问出值 → `config.set_input` → 重试（最多两轮，防无限追问）。

```lua
core.inputs()  -- [{ id="target", description="脚本路径", missing=true }, ...]
```

`launch.json` 的 `inputs` 条目经 `config.add_input` 登记（有 `default` 的顺带填值），
所以"定义了但没填"在 `snapshot().inputs` 里一眼可见。

### 文件类型绑定与发行版助手

```lua
core.apply({ type = "config.set_filetype", filetype = "python", name = "py 调试" })
core.default_configuration()      -- 按当前 buffer 的 filetype 取默认配置
require("dap-ui").launch()        -- 无参 = 用默认配置（没有就让用户选）
```

adapter 描述符多了一个 `prepare(config, ctx) -> config` 钩子，给"发行版"用：

```lua
core.register_adapter({
  type = "python",
  prepare = function(config)      -- 在 schema 校验之前跑
    config.transport = { kind = "stdio", command = venv_python, args = { "-m", "debugpy.adapter" } }
    return config
  end,
  schema = { launch = { required = { "program" }, ... } },
})
```

为什么是钩子而不是配置项：venv 决定的是**用哪个解释器跑 adapter**，属于 transport，
不是 launch 参数；把它塞进 launch 参数就是 `dap-python` 那种"拼字符串"的做法。
`prepare` 抛错 → `adapter_prepare_failed`，不静默降级。
完整的参考实现在 `examples/pytools/`（venv 探测 + 当前文件配置 + filetype 绑定 + 自动读 launch.json）。

### compounds（同时启动多条配置）

```lua
require("dap-ui").pick_compound()        -- :DapCoreUI compound
require("dap-ui").run_compound("both")   -- :DapCoreUI compound both
```

`launch.json` 的 `compounds` 在加载时经 `config.add_compound` 登记；启动走
`session.launch_compound`：逐条 `session.launch`，**失败不打断其余的**——
返回 `{ sessions = {id...}, failed = {{name, err}} }`，UI 把失败的成员名提示出来。
成功启动的会话带上 `compound` 标记（`snapshot().sessions[i].compound`），
所以"这两个会话是同一个 compound"这件事在数据层可见，不需要 UI 自己记。

### dap-ai

```lua
local ai = require("dap-ai").setup({ frames = 3, vars = 10, max_lines = 200 })

ai.sync_context()            -- 只读、同步：会话 + 断点（跑着/没会话时也能用）
ai.context({}, function(text) end)  -- 停住时补上栈 + 一层变量 + 输出尾
ai.tools()                   -- 工具列表（与 intent.TYPES 一一对应，有测试守着）
ai.describe()                -- 给模型的一段能力说明
ai.call("breakpoint_add_at", { anchor = { path = "t.py", line = 3 } })
```

`:DapAsk context|sync|tools|json|call <tool> <json>` 是自检入口：看模型会拿到什么、能调什么。

**让模型自己填配置启动**（两步，都是普通意图）：

```lua
ai.call("config_schema", { adapter_type = "debugpy" })
-- → { adapter_type="debugpy", request="launch", fields = {
--      { key="program", kind="text", required=true, hint="…" },
--      { key="args", kind="list" }, … } }

ai.call("session_launch", { config = {
  name = "one-off", type = "debugpy", request = "launch",
  program = "tests/t.py", args = { "-k", "add" },
} })
```

`session.launch` 本来就接受整张配置表，所以**不需要先 `config.add`**（一次性配置不会留在注册表里）；
字段错了在这一步就被 schema 挡下（`invalid_config` + `detail.problems`），模型能据此改参数重试。
字段契约只有一份来源（adapter 的 `configurationAttributes`），UI 表单、AI 工具、启动前校验全从它派生。

三条约束：

1. **读**只走 `snapshot()` / `query()`，投影成有上限的文本（栈 3 帧、变量 10 个、总行数 200），
   变量树不整棵塞出去；
2. **写**只走 `apply(intent)`，工具名就是意图名（`.` 可写 `_`），参数契约从 `intent.REQUIRED`
   派生，结构化错误原样返回给模型；
3. **不接模型**。这一层没有 HTTP、没有 API key、不缓存对话——接哪个 provider 是调用方的事，
   换模型不需要改 core。

阶段三：AI 拿到的是同一份 `snapshot()`，它能做的操作正好是 `apply()` 的意图集合——
没有"让 AI 直接改状态"这种后门。

## 语言注意事项（真机踩坑）

**Rust（macOS，近期 rustc nightly 1.102 / ld-27106）**：cargo 的 dev profile 默认给
`-C debuginfo=line` 且 `-C split-debuginfo=unpacked`，lldb-dap 会报
`no variable information is available in debug info for this compile unit`，Locals 全是 `<error>`。
在项目里加：

```toml
[profile.dev]
debug = 2
split-debuginfo = "packed"   # 生成 target/debug/<name>.dSYM，lldb-dap 才能拿到变量
```

另外 lldb-dap 按 C/C++ 处理表达式，除非配置里给 `sourceLanguages = { "rust" }`
（`dap-ext.recipes.rust()` 和示例 rust 配置已默认加上）。

**Go（delve）**：`dlv dap --listen=127.0.0.1:{port}` 等就绪文本
`DAP server listening` 之后才在 listen；提前 connect 会被吃掉首个请求。delve 描述符已按此处理，
非终端下还需 `allowNonTerminalInteractive = true`。示例描述符会按此设置，
纯 stdio 启动 `dlv dap` 不可用。

**lldb-dap 能力边界**：不支持 `gotoTargets` / `stepInTargets` / `completions`，且收到不支持的请求
可能直接断开连接；dap-ui 的查询入口会先查 `capabilities` 再发请求。

### Breakpoint persistence

Breakpoints are persisted per project automatically by `core.setup()` (default
on): state is stored under `stdpath("state")/dap-core/breakpoints/` and restored
when Neovim starts or when the project directory changes. Disable it with:

```lua
require("dap-core").setup({ breakpoint_state = false })
-- or: let g:dap_core_no_persist = 1
```

`require("dap-ext.breakpoint_state").setup({ dir = ..., root = ... })` can be
called to customize the storage directory or turn off the restore notification.
