# dap-core.nvim

> [English](README.en.md)

一个不带 UI 的 DAP 内核：会话状态机、断点框架、能力协商、适配器配置、launch.json、监视表达式与 AI 投影层。
UI 在独立仓库 [`dap-ui.nvim`](../dap-ui.nvim)（提供 `:DapCoreUI`、dapview 面板、断点 sign、行内值、hover、REPL、反汇编、内存视图等）。

存在的理由只有一个：**让"新增一种断点类型 / 接入一个新调试器"变成写一个 table，而不是改核心。**

```lua
local dap = require("dap-core")

-- 适配器：与 nvim-dap 同形状的纯表
dap.adapters.debugpy = {
  type = "executable",
  command = "python3",
  args = { "-m", "debugpy.adapter" },
}

-- 配置：按 filetype 隐式绑定，无需 bind 方法
dap.configurations.python = {
  {
    name = "Launch current file",
    type = "debugpy",
    request = "launch",
    program = "${file}",
    cwd = "${workspaceFolder}",
  },
}

dap.setup({})

-- 唯一写入口：意图（纯数据）
dap.apply({
  type = "breakpoint.add",
  kind = "function",
  payload = { name = "mymodule.run", hit_condition = ">3" },
})
```

```
UI / AI / 命令行  ──apply(intent)──▶  dap-core  ──整表替换──▶  adapter
                  ◀──on(event)────   (真值)     ◀──事件────
                  ◀──snapshot()───
```

## 仓库结构

```
lua/dap-core/          内核：状态机、会话、断点框架、能力、配置、持久化、健康检查
lua/dap-ext/           可选扩展：adapters_dir 加载器、launch.json (jsonc)、schema、项目记忆、断点按源文件落盘、JS 私有协议补丁
lua/dap-ai/            可选：把 snapshot/事件投影成紧凑文本与工具描述（不发起任何网络请求）
examples/assert-kind/  第三方断点类型示例（零改动 core）
examples/adapters/     适配器描述符示例
examples/mcp/          MCP server 骨架
tests/                 单测（luajit）+ 集成（headless nvim + 真实 debugpy/delve/codelldb）
```

## 设计原则

1. **真值唯一**：断点/会话/监视状态的唯一真相在 core，UI 只渲染 `snapshot()`。
2. **类型是声明式描述符**：新断点类型 ≈ 一个 table，core 不知道有哪些类型。
3. **状态机显式**：合法转移写在一张表里，非法转移直接报错。
4. **一致性由 sync 负责**：按 DAP 语义整组重发 `setBreakpoints`，漂移、重连、多会话退化成同一个问题。
5. **事件带命名空间**：`session.*`、`breakpoint.*`、`watch.*`、`config.*`、`core.*`。
6. **能力协商集中且只读**：`caps:supports(key)` 是唯一问法；能力未知 ≠ 不支持（本地意图先保留，同步阶段再跳过）。
7. **core 不认识"用户"**：不弹输入框、不跳窗口、不弹通知；需要外部能力时经 `env` 注入。

## 安装与最小配置

需要 Neovim 0.10+；`lua/dap-core` 本身纯 Lua，可在 luajit 下直接单测。

```lua
-- lazy.nvim 示例（配合 dap-ui.nvim 使用）
{
  "you/dap-core.nvim",
  dependencies = { "you/dap-ui.nvim" },
  config = function()
    local dap = require("dap-core")

    -- 方式一：直接写纯表
    dap.adapters.debugpy = { type = "executable", command = "python3", args = { "-m", "debugpy.adapter" } }
    dap.configurations.python = {
      { name = "Python: Current File", type = "debugpy", request = "launch", program = "${file}" },
    }

    -- 方式二：拆成 dap/<name>.lua（类似 lsp/），显式加载
    -- 文件返回 { adapters = {...}, configurations = { ft = {...} }, setup = function(dap) end }
    -- require("dap-ext.adapters_dir").load()

    dap.setup({})
  end,
}
```

`dap.setup(opts)` 常用选项：

| 选项 | 说明 |
| --- | --- |
| `configurations` | 额外配置数组（与 `dap.configurations` 合并） |
| `inputs` / `compounds` | launch.json 风格的 inputs / compounds |
| `path_mappings` | 全局源码路径映射（remote ↔ local），也可按 adapter/配置传 |
| `breakpoint_state` | 按源文件路径分片持久化断点（默认开启；不依赖启动 cwd，旧版按 cwd 文件自动迁移；`false` 关闭，或传表自定义 `dir/root/notify`，`root` 用于无 source 断点的 workspace 分片；`vim.g.dap_core_no_persist = 1` 也可关闭） |
| `watch_state` | 按项目持久化 watches（默认开启；`false` 关闭，或传表自定义 `dir/root/notify`；`vim.g.dap_core_no_persist = 1` 也可关闭） |
| `watch_file` | watches 单文件持久化路径（setup 时自动读取，变更自动写回；优先于按项目 `watch_state`） |
| `request_timeout` | 请求超时毫秒（默认 30000；initialize/configurationDone/disconnect/terminate 有各自的默认超时） |
| `log` | `{ level, wire, path }` 线日志（也可靠 `dap.log(opts)`） |
| `env` | 覆盖注入环境（`notify`、`run_in_terminal`、`schedule` 等） |

## 适配器（与 nvim-dap 同形状的纯表）

`dap.adapters.<name>` 支持：

```lua
-- executablespawn（stdio）
{ type = "executable", command = "debugpy-adapter", args = { "--stdio" } }
-- TCP server（由外部启动）
{ type = "server", host = "127.0.0.1", port = 5678 }
-- 由 core 启动的 TCP server：{port} 是单花括号占位符（${...} 留给配置变量替换）
{ type = "spawn_tcp", command = "dlv", args = { "dap", "--listen=127.0.0.1:{port}" } }
-- 启动后还需要等就绪标记
{ type = "spawn_tcp", command = "node", args = { "dapDebugServer.js", "{port}" }, ready_pattern = "Debug server listening" }
```

可选字段：`aliases`、`default_request`、`keep`（配置里需要原样发给 adapter 的字段，如 JS 的 `type`/`__pendingTargetId`）、`schema`（launch/attach 的 JSON Schema 风格字段描述，驱动校验/默认值/表单）、`prepare(config, ctx)`（在变量替换之后调用，返回改后的配置）、`repl_context`。`transport` 也可以直接是函数或返回值。

配置里值为**函数**的字段在解析配置时会被调用（nvim-dap 习惯）：

```lua
dap.configurations.cpp = {
  {
    name = "Launch file",
    type = "codelldb",
    request = "launch",
    program = function() return vim.fn.input("Path to executable: ", vim.fn.getcwd() .. "/", "file") end,
    cwd = "${workspaceFolder}",
  },
}
```

变量替换支持 `${workspaceFolder}`、`${file}`、`${relativeFile}`、`${fileBasename}`、`${fileBasenameNoExtension}`、`${fileDirname}`、`${fileExtname}`、`${env:NAME}`、`${input:ID}`。`${command:...}` 不支持（报 `unsupported_variable`）。

配置校验：注册了 `schema` 的适配器会先套默认值再校验必填/类型/枚举，失败返回 `invalid_config`（带 `problems`）。`dap.schema_for(type, request)` / `dap.config_fields(...)` 可供 UI 生成表单。

配置字段写成函数时可用 `require("dap-core.attach")` 的交互输入辅助：`pid(label?)`、`port(label?, default?)`、`host(label?, default?)`；取消或非法输入会抛出英文错误，避免带着空 PID/端口去连接 adapter。

`examples/adapters/` 里有一组完整描述符（debugpy / delve / codelldb / lldb / netcoredbg / jdtls / js）可直接参考或复制进你的配置目录，例如：

```lua
-- 方式二：dap/<name>.lua 约定 + 加载器
require("dap-ext.adapters_dir").load()   -- 扫描 runtimepath 的 dap/*.lua
```

加载器只合并表，不自动注册；`dap.setup()` 时才同步进 core。core 不内置任何适配器。

## 公开 API

所有函数返回纯数据，可直接 `vim.json.encode`。

| API | 说明 |
| --- | --- |
| `dap.setup(opts)` | 初始化 / 重建（重建会清空会话与断点；重复 setup 安全，不会覆盖断点文件） |
| `dap.reconfigure(opts)` | 改配置但不重建（断点、会话、监听器保留） |
| `dap.apply(intent)` | 唯一写入口，返回结果表或 `nil, err` |
| `dap.snapshot()` | 唯一读入口（sessions / stopped / breakpoints / watches / configs / kinds / progress / inputs / compounds / filetypes / events） |
| `dap.query(name, args, cb)` | adapter 往返查询，`cb(err, body, extra)` |
| `dap.on(event, fn, opts)` / `dap.off(handle)` | 订阅事件 |
| `dap.resolve(anchor)` | 把编辑器锚点解析成候选断点类型 |
| `dap.register_breakpoint_kind(name, desc)` | 注册断点类型 |
| `dap.session([id])` / `dap.sessions()` / `dap.launch(target, overrides)` | 会话 |
| `dap.stop(reason)` / `dap.restart(opts)` | 停止 / 重启（默认整轮重启；`mode="request"` 且 adapter 支持时原地 restart） |
| `dap.watches()` / `add_watch` / `remove_watch` / `refresh_watches` | 监视 |
| `dap.save_watches(path)` / `load_watches(path)` | 监视落盘 |
| `dap.save_breakpoints(path)` / `load_breakpoints(path)` | 断点落盘（只存描述符 `persist` 白名单字段） |
| `dap.run_to_cursor(line, opts)` | 运行到光标（一次性断点） |
| `dap.set_variable(args, cb)` / `dap.set_expression(args, cb)` | 改变量 / 改表达式 |
| `dap.register_adapter(def)` / `dap.register_transport(name, open)` | 机制层注册 |
| `dap.configurations_for(filetype)` / `default_configuration(ft)` / `filetypes()` / `compounds()` / `inputs()` | 配置读取 |
| `dap.log(opts)` | 日志（`core.log().tail(n)`、`clear()`、`wire`） |
| `:checkhealth dap-core` | 健康检查（适配器、传输、可执行文件） |

### 意图（intent）

`dap.apply()` 的合法 `type`（必填参数见 `dap.intents()` / `require("dap-core.intent").REQUIRED`）：

- 断点：`breakpoint.add {kind, payload}`、`breakpoint.add_at {anchor, kind?}`、`breakpoint.toggle_at`、`breakpoint.remove {id}`、`breakpoint.patch {id, payload, unset?}`、`breakpoint.set_enabled {id, enabled}`、`breakpoint.toggle {id}`、`breakpoint.clear`、`breakpoint.import {data}`、`breakpoint.data_info {variables_reference, name}`
- 会话：`session.start {spec}`、`session.launch {config|name|adapter}`、`session.stop {reason?}`、`session.restart`、`session.focus {session_id}`、`session.request {command, arguments?}`、`session.resume`、`session.pause`、`session.step {kind, target_id?}`（kind 为 DAP 命令名 `next/stepIn/stepOut/stepBack/reverseContinue`，倒退类受能力门禁）
- 运行控制：`session.run_to_cursor {line}`、`session.goto {line}`
- 变量：`variable.set {variables_reference, name, value}`、`expression.set {expression, value}`
- 监视：`watch.add {expression}`、`watch.remove {id}`、`watch.toggle {id}`、`watch.clear`
- 配置：`config.add`、`config.remove`、`config.set_input`、`config.add_input`、`config.add_compound`、`config.schema`、`config.set_filetype`
- 复合：`session.launch_compound {name}`

常见错误码：`invalid_intent`、`invalid_args`、`invalid_anchor`、`invalid_config`、`invalid_payload`、`not_stopped`、`unsupported`（带 `detail.capability`）、`unresolved_input`（带 `detail.input`）、`already_started`、`not_active`、`request_timeout`、`protocol_closed`、`adapter_prepare_failed`。

### 事件

`dap.on(event, fn)`（事件经 `vim.schedule` 派发，不会在 socket fast event 里直接运行）：

- 会话：`session.launching`、`session.started`、`session.running`、`session.stopped {stop}`、`session.exception {thread_id, exception|error}`、`session.continued`、`session.exited {exit_code}`、`session.terminated {restart}`、`session.closed {reason}`、`session.error {stage, err}`、`session.state`、`session.thread`（异常类断点停住且适配器支持 `exceptionInfo` 时自动查询并发出 `session.exception`，结果同时挂在 `stopped.exception` / `stopped.exception_error`）
- 调试器事件：`session.event {event, body}` 与 `session.event.<event>`（例如自定义事件 `probe-rs-rtt-data`）
- 断点：`breakpoint.added/removed/updated/toggled`、`breakpoint.hit`、`sync.sent/done/failed/flushed`
- 监视：`watch.added/removed/updated/cleared`
- 配置：`config.added/removed/input/input_defined/compound/filetype`
- 其它：`session.output {category, group, output}`、`session.progress`、`session.capabilities`、`session.child_started`、`variable.changed`、`core.reconfigured`

## 查询（`dap.query`）

只读往返：`capabilities` 不需要；`initialize` 由 core 管。常用：`threads`、`stack_trace {thread_id}`、`scopes {frame_id}`、`variables {reference}`（也兼容 `variablesReference`；支持 `start/count/filter`）、`evaluate {expression, frame_id?, context?}`、`modules`、`loaded_sources`、`source`、`disassemble`、`read_memory`（返回 `(err, body, {bytes, hex, unreadable_bytes})`）、`write_memory`、`breakpoint_locations`、`goto_targets`、`step_in_targets`、`completions`、`exception_info`、`data_breakpoint_info`、`goto`、`restart`。

## 断点类型

内置：`source`（行 / 条件 / 命中次数 / 日志点）、`column`（列断点，`column >= 1`）、`function`（函数名 / 正则）、`data`（数据断点，需要 `data_id`/`access_type`）、`instruction`（指令地址/引用 + offset）、`exception`（全局异常过滤器，`anchor = { filter = ... }`）。

自定义类型只需实现声明式描述符：

```lua
require("dap-core").register_breakpoint_kind("assert", {
  label = "Assert breakpoint",
  position = "source",       -- "source" | "none"
  scope = "buffer",          -- "buffer" | "global"
  request = "setBreakpoints",-- 或自定义请求名
  order = 15,                -- 同一锚点的候选顺序
  persist = { "source", "line", "expression" },
  required = { "source", "line", "expression" },
  from_anchor = function(anchor, ctx) ... end, -- 从编辑器锚点构造 payload
  encode = function(payload, entry, ctx) ... end, -- 发给 adapter
  decode = function(payload, bp, ctx) ... end,    -- adapter 返回行号 → payload
  available = function(caps) ... end,
  modifiers = { condition = "supportsConditionalBreakpoints", ... },
  payload = function(entries, opts) ... end, -- 组级自定义 payload
  batch = false,
})
```

完整示例见 `examples/assert-kind/`。断点持久化会自动保存各描述符 `persist` 白名单字段，并附加源码锚点（所在行文本与前后行）以在代码修改/插删行后重新定位到正确行；重启 Neovim 后按源文件路径恢复（不依赖启动 cwd，旧版按 cwd 的断点文件自动迁移），位置型断点恢复后为 `pending`，会话启动后同步给 adapter。命中次数 `hit_count` 由 `hitBreakpointIds` 回写。

断点快照里还会带有运行期字段：`instances`（adapter 解析出的位置，函数断点同名多位置时可有多个）、`last_hit`（本次停住命中的 adapter id 与栈顶位置，继续运行后清除）；这些字段不落盘。

## 监视表达式

监视归 core（按选中帧求值、跨会话、AI 可读写）：`dap.add_watch(expr)`、`dap.watches()`、`dap.refresh_watches(opts, cb)`；`session.stopped` 时自动刷新，恢复/结束时清空结果。注意按帧求值：需要先选中帧（UI 的"选中帧"或 `session.focus`；`refresh_watches{frame_id=...}` 可显式指定）。

## launch.json / 输入 / 复合配置

```lua
local lj = require("dap-ext.launchjson")

-- 读一个 launch.json（支持注释与尾随逗号），配置进 core，inputs 按需询问
local report = lj.load(core, "/path/.vscode/launch.json")
-- 向上寻找最近的项目 .vscode/launch.json / launch.json
local report, err, path = lj.load_discovered(core)
-- 原子复合配置
require("dap-core").apply({ type = "session.launch_compound", name = "Server + Client" })
```

- 支持的变量：`${workspaceFolder}`、`${file}`、`${relativeFile}`、`${fileBasename}`、`${fileBasenameNoExtension}`、`${fileDirname}`、`${fileExtname}`、`${env:NAME}`、`${input:ID}`。
- `${input:ID}` 未给值时保留为 `unresolved_input`，由 UI 弹表单 → 写回 `config.set_input` 后重试。
- `dap-ext/projects.lua`：按项目根记录上次启动的配置名。
- `dap-ext/from_package.lua`：从 VS Code 扩展 `package.json` 的 `contributes.debuggers` 生成描述符。
- `dap-ext/schema.lua`：从 schema 生成表单字段（text/bool/option/list）并还原值。

## AI 投影层（`dap-ai`，可选）

不发起任何网络请求，只做投影：

```lua
local ai = require("dap-ai")
local text = ai.context({ frames = 3, vars = 10 })   -- 紧凑文本（默认上限 200 行）
local tools = ai.tools.list()                        -- 从 dap.intents() 派生的工具描述 + JSON schema
ai.call("session.step", { kind = "stepOver" })       -- 校验后转成 intent
```

`dap-ai` 不依赖 dap-ui；`require("dap-ai").setup{...}` 会注册 `:DapAsk` 命令（纯 Lua 辅助，不含模型调用）。工具参数名把 `session.step` 映射为 `session_step`。

## 嵌入式 / 私有协议扩展

- 自定义 DAP 事件通过 `dap.on("session.event.<name>", fn)` 透传，不写进 core。
- 私有反向请求 / 私有命令用 `session:request(command, args, cb)` 或 `session:on_request(...)`，例如 `lua/dap-ext/js_debug.lua` 的 `setExcludedCallers`。
- 新增传输方式：`dap.register_transport(name, open)`，kind 自己决定打开/关闭/错误原因。
- 新增 UI section / 流窗口由 `dap-ui.nvim` 的 `register_section` / `open_stream` 提供，无需改 core。

## 日志与健康检查

```lua
require("dap-core.log").configure({ level = "debug", wire = true, path = nil })
local log = require("dap-core").log()
log.tail(50)   -- 最近 50 条
-- 持久化偏好：
-- :DapCoreUI log-level debug/off 会写入 stdpath("state")/dap-core/log.json；
-- 下次 dap.setup() 未显式传 log 参数时自动恢复；显式 setup({ log = ... }) 优先。
```

`:checkhealth dap-core` 检查适配器数量、传输方式、以及常见调试器可执行文件（python3/debugpy/node/go/dlv/rustc 等）。日志里 `→`/`←` 是 DAP 线报文（`wire=true` 时）。

## 失败排查（常见环境问题）

- **Rust/Go 断点命中但 Locals 无变量 / `<error> = no variable information...`**：确认 `Cargo.toml` 有 `[profile.dev] debug = 2` 和 `split-debuginfo = "packed"`（较新的 rustc + macOS ld 默认 `unpacked`，调试信息只在 `.dSYM`/`.o` 里；lldb-dap 需要 packed 才能同时读 `.dSYM`）。然后 `cargo build`。
- **macOS `/tmp`、`/var` 软链**：rustc/go 把真实路径写进 debug info；断点路径与栈帧路径都用真实路径比较（`vim.loop.fs_realpath`）。非位置型断点（function/data/instruction/exception）不依赖源码行号。
- **js-debug**：需要 Node；`dapDebugServer.js` 走 `spawn_tcp`（默认监听 `Debug server listening`），`startDebugging` 的子会话会复用父会话端口；`setBreakpoints` 返回 `provisionalBreakpoint`/`Unbound breakpoint` 时按 `pending` 处理。
- **能力未知 ≠ 不支持**：initialize 还没回来时所有意图照常记录，同步阶段发现缺能力会标 `unsupported` 并按需提示（`dap-ui` 会 WARN 具体缺哪个 capability 字段）。

## 测试

```bash
./scripts/test.sh            # 单测（luajit tests/run.lua）+ 全部 headless 集成
./scripts/test.sh unit       # 只跑单测
./scripts/test.sh python     # 只跑名字含 python 的集成
```

集成测试需要 `nvim`（0.10+）与真实调试器（debugpy、可选 delve/codelldb/lldb-dap）。`scripts/test.sh` 会给 headless nvim 传 `--cmd "let g:dap_core_no_persist=1"`，避免测试污染你的断点文件。

## 文档

- `README.en.md` — English README
- `doc/dap-core.txt` — Vim help (`:h dap-core`)
- `DESIGN.md` — 设计原则与架构约束
- `dap-ui.nvim/README.md` / `doc/dap-ui.txt` — UI 插件
