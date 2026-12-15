# dap-ui 设计约束（阶段二）

这份文档不描述 UI 长什么样（那是实现细节），只固定**UI 与 core 的边界**。
违反其中任何一条，core 就不再是唯一真值 —— 那正是这个项目要避免的结局。

## 0. 一句话

> UI = `snapshot()` 的一个可丢弃投影 + 把 nvim 事件翻译成 intent 的转换器。

## 1. 状态白名单

UI **允许**持有（纯视图状态，丢了不影响调试语义）：

| 允许 | 例子 |
| --- | --- |
| 窗口 / buffer id | 面板的 winid、scratch bufnr |
| extmark id | 断点 sign、停住行高亮 |
| 折叠状态 | stack frame 的展开/收起 |
| 渲染指纹 | 上次渲染用的 snapshot 子集 hash |
| 光标 / 滚动历史 | 面板里停在哪个 frame |
| 表单字段历史 | 条件 / 日志点上次输入过什么（`dap-ui.prompt.history`） |

UI **禁止**持有（要读就 `snapshot()`，要写就 `apply()`）：

- 断点列表，哪怕"只是做缓存"；
- `verified` / `rejected` 状态（那是 adapter 反馈，只存在于 core）；
- 当前 frame、线程列表；
- "会话是否在运行"之类的布尔量（读 `snapshot().sessions[i].phase`）。

乐观更新也禁止：先改 UI 再发请求，adapter 拒绝时视觉就对不上了。
`status` 字段存在的意义就是让 UI 不必猜。

## 2. 三层，中间的纯

```
render/    snapshot 子集 → 渲染指令        纯函数，零 nvim 依赖，可快照测试
view/      渲染指令 → nvim 原语            extmark / buffer / window
controller/nvim 事件 → intent              uv / autocmd / keymap
```

`render/signs.lua` 的签名必须是：

```lua
---@param bps dap_core.Breakpoint[]
---@return { path:string, line:number, text:string, hl:string, priority:number }[]
render_signs(bps)
```

测试里塞一个手写 snapshot 断言输出即可，不需要开 nvim。
这条线是 UI 能被测试和重构的唯一原因。

## 3. 断点：位置从哪里来

**UI 不认识断点类型。** 光标 → 锚点 → core 解析：

```lua
local anchor = { path = vim.api.nvim_buf_get_name(0), line = vim.fn.line(".") }
local res = core.resolve(anchor)
-- res.existing   这一行已有哪些断点（跨类型）
-- res.candidates 这一行能建哪些断点，第一个是默认类型
core.apply({ type = "breakpoint.toggle_at", anchor = anchor })
core.apply({ type = "breakpoint.toggle_at", anchor = anchor, kind = "column" })  -- 显式指定
```

锚点字段约定：`path / line / column / name / address / instruction_reference / data_id / bufnr`。
描述符用 `from_anchor(anchor)` 决定自己吃不吃这个锚点，用 `matches(payload, anchor)` 做反向命中。
新增断点类型时 UI 一行都不用改 —— 这是 `resolve()` 存在的全部理由。

**非位置型断点也是同一条路。** 异常断点不挂在某一行，它的锚点是
`{ filter = "raised" }`，过滤器列表来自 `snapshot().exception_filters`
（`{ filter, label, default, supports_condition }`）：

```lua
for _, f in ipairs(core.snapshot().exception_filters) do
	core.apply({ type = "breakpoint.toggle_at", anchor = { filter = f.filter } })
end
```

UI 不需要知道"异常断点是 filters 而不是 elements"——那是描述符的组级 `payload` 钩子的事。
它只多了一个"挑选 filter"的入口（列表/多选），其余与行断点相同：同一个 store、同一个
`pending → verified` 流程、同一份落盘文件。

**行漂移必须有人对账。** core 存的是行号，用户敲字插入三行它就错了。
extmark 会跟着文本走，所以由 UI 负责：

- 只对有断点的 buffer `nvim_buf_attach`；
- `on_lines` 后 debounce ~200ms，读 extmark 位置；
- 位置变了 → `apply({ type = "breakpoint.patch", id = …, payload = { line = new } })`。

这是 UI 唯一一处"写语义状态"的地方，但它仍然走 `apply()`，可回放、可测试。

## 4. 断点怎么画

用 extmark sign（0.10+），不要 `sign_place`：

```lua
vim.api.nvim_buf_set_extmark(buf, ns, line - 1, 0, {
	sign_text = "●", sign_hl_group = "DapBreakpointVerified", priority = 100,
})
```

理由：buffer 局部（不污染全局 sign 组）、删行自动回收、可以带 priority 和 virt_text。

视觉是 `(kind, status, enabled)` 的纯函数：

| 条件 | 符号 | 高亮 |
| --- | --- | --- |
| enabled + verified | `●` | `DapBreakpointVerified` |
| enabled + pending | `◐` | `DapBreakpointPending` |
| enabled + rejected / error | `✕` | `DapBreakpointError` |
| enabled + unsupported | `⊘` | `DapBreakpointDisabled` |
| disabled | `○` | `DapBreakpointDisabled` |

- 同一行多个断点：**一个 sign + `virt_text = ">2"`**，不叠 sign。
- 条件 / hit_condition / log_message：同一 sign 上的 `virt_text` 摘要，截断 ~20 列。
- 命名空间按用途分（`signs` / `stopped` / `hover`），互不影响清理。

## 5. 面板

**scratch buffer + 普通 split**，不自造浮窗框架。

```lua
local buf = vim.api.nvim_create_buf(false, true)
vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].modifiable = "nofile", "hide", false
```

resize、`wincmd`、`:q`、鼠标选区、搜索全部免费。nvim-dap 的 763 行 widgets 就是为了在浮窗里
重新实现这些，不要复刻。

- 每行带 `user_data = { kind = "breakpoint", id = … }`，回车/删除键映射到 intent；
- 面板刷新靠**指纹 diff**：对 snapshot 子集算 hash，变了才整块重画；
- 单一焦点原则：`session.stopped` 时只做「高亮停住的行（可关）」+「按需打开 stopped 面板」。
  不自动跳窗、不自动 `:e`、不抢焦点。要不要自动开是配置项，默认关。

## 5.5 输出、进度、变量分页

- `session.output` 现在带 `category`（`stdout` / `stderr` / `console` / `telemetry` / …）与 `group`。
  UI 按 category 分桶（console 面板 vs 快速修复列表），**不要**在 core 里过滤。
- `snapshot().progress` 是活跃进度项的数组（`{ progress_id, title, message, percentage }`），
  `end` 即消失。渲染成状态栏/winbar 一行即可，不需要事件流历史。
- `variables` 支持 `{ start, count, filter }` 分页；面板滚动到末尾再拉下一页，
  别一次把十万个元素拉进 snapshot。

## 5.6 断点编辑表单（`lua/dap-ui/prompt.lua`）

一个 float、一个 buffer：**字段就是 buffer 的行，行内容就是值**，标签用 `virt_text_pos="inline"` 画。
好处是提交时不需要解析 `"label: value"` 这种格式（那条路一旦值里有冒号就崩）。

交互契约（借用 nvim-dap-extensions 的 popup，但不搬它那套多输入框 + 焦点状态机）：

- 多字段一次填完（条件 / 命中次数 / 日志点），而不是串行弹三次 `vim.ui.input`；
- 默认值从 store 回填，于是"新建"和"编辑"是同一条路（`breakpoint.patch`）；
- 输入框挂 `omnifunc = v:lua.vim.lsp.omnifunc`，写条件时能补全；
- 字段历史属于 UI 状态（白名单允许），提交时 `prompt.push_history` 记一笔；
- `<C-s>` 提交、`<Esc>` 取消、`<Space>` 切勾选（`multi`/`bool` 字段）。

**清空 ≠ 写入 `nil`**：`store:patch(id, patch, unset)` 的第三个参数才是"删掉这个字段"。
JSON 里的 `nil` 和"没提这个 key"是同一件事，靠假值（`""` / `false`）表达又会污染 wire payload，
所以清空必须显式声明，这是 core 侧的接口约定（`breakpoint.patch` 意图的 `unset`）。

## 5.6a 两种排布（panel / split）

同一个 `model` + 同一个 `Tree.lines` 渲染器，两套"窗口数量"策略：

```
require("dap-ui").setup({ layout = "panel" })   -- 默认：一个 buffer，<Tab> 切 section
require("dap-ui").setup({ layout = "split", split = { height = 8 } })
```

split 的形状是固定的三块，不给用户编排：

```
┌──────────────┬─────────────┐
│ 栈            │ 监视 / 断点  │   left: {"stack"}，right: {"watch","breakpoints"}（<Tab> 组内切）
├──────────────┴─────────────┤
│ 输出 / REPL                 │   bottom: {"console"}
└────────────────────────────┘
```

- `dap-ui/panel/split.lua` 只有"算窗口 + 建 buffer + 键位"；数据全来自 `model:view_state(snap)`，
  section 由参数覆盖（`View:render(model, snap, section)`），因此 **不存在第二份状态**。
- `View:attach(winid)` 让视图绑到已切好的窗口（`View:open` 自建窗口那条路是单面板用的）。
- `<Tab>` 从"切全局 section"变成"在我的窗口内切组内 section"；`panel.click(idx)` 在 split 下无效。
- 窄屏/建窗口失败自动退回单面板（`M.open` 里 split 失败就继续走 `view:open()`）。
- 输出独立窗口 `console_window()` 在 split 下退化成"把焦点给底部窗口"，不再开第四个窗口。

## 5.6b 会话 section / 断点分组 / 输出独立窗口（已落地）

- **会话 section**：一行一个会话，第一个是活跃的（`● `），子会话标 `(子会话)`，
  显示 `adapter phase`。理由：多会话时"现在操作的是哪个会话"必须一眼可见，
  而不是从状态行猜。点一行 = `session.focus`。
- **断点按文件分组**：`basename(path)  (n)` 头行 + 断点行（缩进一层）。
  断点少时组头看起来是噪音，但多起来平铺根本找不到；组顺序沿用 store 顺序
  （同文件天然相邻），不额外排序 —— UI 不重新组织数据。
- **输出独立窗口**（`:DapCoreUI console-win [right] [size]` / `ui.console_window()`）：
  同一个 `model.console` 的第二个投影，不持有状态；`q` 关、`c` 清空、`e` REPL。
  宽屏下栈和输出并排，窄屏继续用一个面板切 section。
- **变量分页**：一页 100 个，正好拉满才认为还有下一页（少一个就是到底），
  所以不支持分页的 adapter 不会出现假"加载更多"。追加失败不毁已加载的页。
- **进度**：`snapshot.progress` 直接拼进 winbar（title + 百分比），不单独开窗口。

## 5.7 模块 section

「模块」是**扁平列表**，不是树 —— adapter 给的就是 flat `modules[]`（`id/name/path/version/isUserCode`），
造假层级只会让「这东西从哪加载的」更难回答。

- 两种模式共用一块地方：`mode = "modules"`（`modules` 请求）与 `mode = "sources"`（`loadedSources`），
  键 `s` 切换。理由：这两列表回答的是同一个问题（"这个文件是谁"），并排两个 section 只是浪费宽度。
- **不支持就别问**。DAP 里 `supportsModulesRequest: false` 和"没写这个字段"是同一个意思，
  但请求发出去 adapter 可能永远不回（真 debugpy 就是这样：不声明 `supportsLoadedSourcesRequest`
  且收到 `loadedSources` 后不响应，只能等 30s 超时）。所以 section 先看 capabilities：
  已知不支持就直接渲染一行 `✕ adapter 不支持 …`；capabilities 还是空的（还没收到 initialize 响应）才尝试。
- 数据只在切到该 section 时取，并且用**自己的令牌**作废旧响应 —— 不能复用 `_gen`：
  `_gen` 每次 stopped 都会 +1，模块列表和"停在哪一帧"无关。
- `<CR>` 打开 `path` 到"面板之外、当前焦点所在的窗口"（没有就第一个别的窗口），焦点留在面板；
  已打开同一文件时只移动它的光标。

## 6. 事件 → 渲染

`bus` 事件细粒度，渲染只吃 snapshot。controller 统一置脏 + 合并：

```lua
local dirty = {}
local function mark(domain) dirty[domain] = true; schedule_flush() end
-- 一帧只画一次；domain 之间互不牵连
```

- domain：`signs` / `stopped` / `threads` / `breakpoints` / `output` / `session`
- `session.event.output` 这类流事件直接 append 到 buffer 末尾，**不进 snapshot、不触发重绘**；
- 输出是流，面板是快照，生命周期不同，不要混在一个渲染路径里。
- `session.restarted` 与 `session.state` 走同一个 `session` domain：重绘的是"会话横幅/状态栏"，
  断点不用重画（它们本来就在 store 里，重启后状态会经 `breakpoint.updated` 回来）。

终端是 UI 的活：core 只声明"我能开进程"，长什么样由 UI 决定：

```lua
core.setup({ env = {
  run_in_terminal = function(spec, cb)   -- spec: {kind, cwd, args, env, title}
    local buf = vim.api.nvim_create_buf(false, true)  -- :terminal 到独立 buffer
    vim.fn.jobstart(spec.args, { term = true, cwd = spec.cwd, env = spec.env })
    cb({ processId = vim.fn.jobpid(-1), shellProcessId = vim.fn.jobpid(-1) })
    return true
  end,
} })
```

不提供它时，core 的降级实现是"spawn 但不开窗口"（进程能跑，输出看不见）——
比让 js-debug / dlv 这类依赖 `runInTerminal` 的 adapter 直接失败要好。

`dap-ui.terminal` 就是上面那段的生产版本（`dap-ui.setup()` 默认装上）：

```lua
require("dap-ui").setup({ terminal = { height = 10, auto_close = true, keep_focus = false } })
require("dap-ui").terminal().list()   -- { {job, win, bufnr, title, alive}, ... }
```

三个 nvim 侧的限制值得单独记下来（都踩过）：

- `jobstart(..., { term = true })` 要求当前 buffer **未修改且为空**：新 split 里通常还是源码 buffer，
  必须先 `nvim_win_set_buf(win, nvim_create_buf(false, true))`；
- `jobstart` 的 `env` 只接受「字符串键 + 字符串值」，adapter 给数字/布尔/空表都会 `E475`；
- `auto_close` 时进程一退出就关窗（`bufhidden=wipe`），想读输出就得先关掉自动关闭。

还有一条 core 侧的配套语义：`env.configure()` 是**原地更新**，因为会话创建时就把 env 表存自己身上了。
换新表会让"dap-ui 在 core.setup 之后才装 runInTerminal"对已存在会话不可见，
adapter 那边收到的仍是 `supportsRunInTerminalRequest = false`（debugpy 因此根本不发请求）。

### 6.6 改变量与运行到光标

两个都刻意"不缓存、不乐观看待"：

- 变量行 `e` → 单字段表单 → `variable.set`；成功后**重读同一个容器**（`variables` 带原来的
  reference），不用提交的值做本地更新 —— adapter 可能拒绝（`const`、类型不符）或做类型转换，
  `variable.changed` 里的 `value` 是它回报的那份。
- 运行到光标 `<leader>dR` → `core.run_to_cursor(line, {path})`：DAP 没有临时断点，core 在下发
  完 `setBreakpoints` 的**响应之后**才 `continue`（早一步发出去，adapter 里还没有这个断点，
  程序会直接跑到结束），并且把它标成 `temporary`，任何一次停住后由 core 回收（不落盘、
  不进 session 的断点答复聚合）。

## 7. 不要做

- 通用 widget 框架（把浮窗抽象成可复用组件）—— 第二次需求就会开始扭曲；
- 在 UI 里缓存断点做乐观更新；
- 把 REPL 塞进面板渲染管线；
- 默认塞满 `<leader>d*`。UI 只导出函数（`dap-ui.toggle("breakpoints")`、`dap-ui.set_breakpoint()`），
  按键留给用户/发行版。

## 8. core 侧已知限制

| 限制 | 影响 | 现状 |
| --- | --- | --- |
| ~~同一时间只有一个活跃会话~~ | ~~无法同时调 py + go~~ | 已落地：`snapshot().sessions` 多会话、`session_id` 指定目标、`bp.sessions` 按会话状态 |
| 断点不能只投给某个会话 | 多会话时全量广播 | 断点对象共享，但按会话记录答复；"只给 A 会话"仍属 UI 的会话策略，core 未提供 |
| ~~exception 断点不是 kind~~ | ~~只能走 `session:set_exception_breakpoints`~~ | 已落地：`exception` kind + 组级 `payload` / `batch` |
| ~~断点不落盘~~ | ~~重启 nvim 后断点消失~~ | 已落地：`setup{ breakpoint_file }` / `save_breakpoints` / `load_breakpoints`（只存意图）；按项目自动持久化见 `dap-ext.breakpoint_state.setup()` |
| ~~无 adapter 注册表~~ | ~~调用方每次都要写完整 `spec`~~ | 已落地：`core.register_adapter` + `core.launch(name)` + `${...}` 变量替换 |
| 无反汇编/内存视图 | instruction / data 断点只能靠 API 建 | 属 UI 阶段，core 不需要知道 |
| `startDebugging`（子会话）未实现 | js-debug 的子进程调试不可用 | 反向请求已回失败，adapter 走降级；多会话落地后再接 |

## 9. 落地顺序

1. ~~core：`from_anchor` / `matches` / `toggle_at` / `resolve`~~（已完成）
2. ~~core：`snapshot().sessions` 结构~~（已完成，单会话限制见 §8）
3. ~~`render/` 纯函数 + 快照测试（无 nvim 依赖）~~（已完成：`lua/dap-ui/render.lua` + `tests/spec_ui_render.lua`）
4. ~~signs（extmark sign + 同行合并 + 状态符号）~~（已完成；行漂移对账待做）
5. ~~停住行高亮（stopped → query stack_trace → extmark）~~（已完成；跳转可选）
6. ~~stopped 面板（线程 → 栈帧 → 作用域 → 变量，单窗口 + winbar section）~~（已完成：`lua/dap-ui/panel/{init,model,view,tree}.lua`）
7a. ~~hover 求值（光标词/选区 → evaluate → 浮窗）~~（已完成：`lua/dap-ui/hover.lua`）
7b. ~~行内值（当前帧 Locals 贴到声明行，resume 清空）~~（已完成：`lua/dap-ui/inline.lua`）
7c. ~~输出 section（session.output 分流 + REPL evaluate）~~（已完成：`panel/model.lua` 的 console、`panel/init.lua` 的 `repl/prompt_repl`）
7d. ~~查询入口（异常详情 / 跳转目标 / 补全 / 反汇编 / 读内存 / 数据断点）~~（已完成：`panel/init.lua` 的 `exception_info/goto_targets/completions/disassemble/read_memory/data_breakpoint`，结果落 console section）
7. ~~breakpoints 列表 section（含 condition/hit/log 标记，`<CR>` toggle）~~（已完成）
7d. ~~断点编辑表单（条件 / 命中 / 日志一次填完，历史 + LSP 补全）~~（已完成：`lua/dap-ui/prompt.lua`、`panel/init.lua` 的 `edit_breakpoint`）
7e. ~~异常断点 picker（复用同一表单的多选形态）~~（已完成：`panel/init.lua` 的 `exceptions`、`Tree.exception_fields`）
8. 之后才是线程 / 输出 / REPL / hover / inline values / AI 视图

已完成的部分：`lua/dap-ui/{init,render,signs,stopped}.lua`，边界由 `tests/spec_ui_boundary.lua` 守（UI 只许
require `dap-core` / `dap-core.env` / `dap-core.util`，且不许直接 `session:request`），端到端见
`tests/integration_ui.lua`。

踩过的坑（写进 core 的教训）：DAP 事件来自 socket 回调，处在 Neovim 的 **fast event context**，
里面既不能 `vim.notify` 也不能改 buffer。所以 core 的默认 `env.notify` 会自己 schedule，
UI 的 sign/buffer 操作一律走 `vim.schedule`。

AI 侧：它拿到的是同一份 `snapshot()`，能做的操作正好是 `apply()` 的意图集合。
没有"让 AI 直接改状态"的后门，也不需要有。

## 监视（watch）与键位

- watch 列表归 core（`snapshot().watches`）：UI 只渲染 `name = value` / `✕ err` / `○ name` / `name —`，
  不缓存结果、不在 resume 后自己留着旧值（core 在 `continued`/`exited` 就清）。
- 面板 `监视` section 的键位：`a` 加、`e` 改、`x` 删、`t` 启停、`r` 重求值、`c` 清空。
  "改"是"删旧 + 加新"（core 没有 rename 意图，也不该有：改名字就是换一条表达式）。
- 全局键位在 `dap-ui/keymaps.lua`，**只有调用 `require("dap-ui").keymaps()` 才注册**。
  每个动作都是"读 snapshot → 发意图"，所以测试不需要模拟按键（直接调 `keymaps.actions.*`）。

## 12. 扩展点（第三方 section 与流窗口）

原则：core 提供基础设施，第三方插件做内容。URL 三级接口：

| 想做的事 | 用什么 | 会不会改核心 |
|---|---|---|
| 加一个面板 section（寄存器、内存、外设…） | `dap-ui.register_section(def)` | 否 |
| 把任意文本流（RTT、反汇编）放进窗口 | `dap-ui.open_stream` / `dap-ui.streams.append` | 否 |
| 发任意 DAP 请求（writeMemory、disassemble） | `core.query(name, args, cb)` 透传 | 否 |
| 收 adapter 的私有事件 | `core.on("session.event.<name>", fn)` | 否 |
| 注册新传输方式 | `core.register_transport(kind, factory)` | 否 |
| 注册新断点类型 | `core.register_breakpoint_kind(name, desc)` | 否 |

`register_section(def)` 的 def：
- `name`（必需，唯一）、`title`、`group`（`"left"|"right"|"bottom"`，默认 `right`）
- `rows(st, snap) -> { { id, kind, text, hl?, depth?, node? } }` —— 纯函数，不碰窗口
- `on_select(row, ctx)` / `keys = { lhs = function(row, ctx) end }` —— ctx 里有 `core/model/panel/view`

渲染路径：`panel` 把 section 加进动态 `SECTIONS`（内置 + 注册表），`panel/split` 把它挂进对应
`GROUPS[group]`。面板仍然只认"行"（id/kind/text），不认是谁注册的。

流窗口（`dap-ui/stream.lua`）的约束：
- 追加是**批量**的：`append` 只入队 + 一次 `vim.schedule`，`flush` 用一次
  `nvim_buf_set_lines(buf, -1, -1, false, pending)` 落盘并裁到 `max_lines`（默认 2000）
- 在 socket 回调（fast event context）里调用是安全的：窗口不存在时 `append` 自己转到主循环再开
- 不持会话状态、不做语义解析：给什么文本显示什么文本

`examples/embedded` 是这三条接口的验收示例：假 probe-rs adapter 发 `probe-rs-rtt-data` 事件、
支持 `readMemory`/`writeMemory`，示例插件一行 core 不改就出现了 RTT 窗口和内存 section。

## 5.6b dapview 排布（复刻 nvim-dap-view）

`require("dap-ui").setup({ layout = "dapview", dapview = { ... } })`：

- 形状：一个窗口（默认 `windows = { size = 0.25, position = "below" }`，可 `above/left/right`），
  winbar 为标签页 ` Watches [W]  Scopes [S]  Exceptions [E]  Breakpoints [B]  Threads [T]  REPL [R]  Sessions [K]  Console [C] `
  （`%N@v:lua.require'dap-ui.dapview'._on_click@...%T` 可点击；可选 `controls.enabled` 显示播放/单步/终止按钮）。
- 高亮组 `DapView*` 与 nvim-dap-view 同名语义：`DapViewTab/TabSelected/TabFill/TabSeparator`、
  `DapViewFileName`(→qfFileName)、`DapViewLineNumber`(→qfLineNr)、`DapViewThread`(→Tag)、
  `DapViewThreadStopped`(→Conditional)、`DapViewFrameCurrent`、`DapViewExceptionFilterEnabled/Disabled`、
  `DapViewWatchExpr/WatchError/WatchPending`、`DapViewBoolean/String/Number/Float/Function/Constant`、`DapViewVirtualText`。
- 渲染与 nvim-dap-view 对齐：watches `expr = value`（pending/disabled 用图标）、scopes 树 `\t` 缩进 + `name = value`
  + 折叠图标 `󰅂 / 󰅀`、threads `name ` + `\tframe\tpath:line` + 当前帧行高亮、breakpoints `path:line\tsource`
  + condition/hit/log 作为 eol virt_text、exceptions `enabled/disabled 图标 + label (description)`。
- 键位：section 切换 `W/S/E/B/T/R/K/C`，通用 `]v/[v/[V/]V/g?/q`，其余同 nvim-dap-view 默认
  （watches: `<CR> a e d c i`；scopes: `<CR> s`；breakpoints: `<CR> i d s m`；exceptions: `<CR> s x`；threads: `<CR>`；sessions: `<CR>`）。
- 状态存储仍是 dap-ui 的 `panel/model.lua`（线程/帧/作用域/变量/监视/console/分页/展开），
  所以与 `panel`/`split` 共用同一套 core 投影，切换排布不改 core。REPL section 复用 `dap-ui/repl.lua` 的持久 buffer，
  通过 `repl.open{ win = <主窗口>, no_winbar = true }` 嵌在同一个窗口里显示。
- 测试：`tests/spec_dapview.lua`（winbar 字符串、section 列表、配置合并）；真实 TUI 在 Rust 工程验证过
  winbar 标签、线程树、作用域展开、监视 `a + b = 5`、异常 filter 列表、断点行、会话列表与 console。

### prompt 表单（复刻旧 dap-extensions popup）

`dap-ui.prompt` 每个字段开一个带边框的小输入框（外层一个父浮窗），聚焦字段用
`DapCorePromptBorderActive`（#5FAFFF）边框、其余 `DapCorePromptBorderInactive`（#666666）。
`Tab`/`<S-Tab>` 切字段、`<Up>`/`<Down>` 翻历史、`<C-s>`/普通模式 `<CR>` 提交、`<Esc>`/`q` 取消、
`<Space>` 切换 bool/multi。API：`prompt.open{fields,values,title,on_submit,on_cancel}`，
测试辅助：`prompt.set_field(key, v)` / `prompt.field_value(key)` / `prompt.focus(i)`。

### 可配置项（图标 / 颜色 / 高亮）

- `signs.icons`（状态符号）/ `signs.icons.kinds`（按类型符号）、`signs.priority`。
- `signs.highlights`：逻辑名 → `"#rrggbb"` / `{ fg=... }` / `{ link="Group" }`；
  支持 `verified/pending/rejected/error/unsupported/disabled/count/vtext/line/kind_*`，也可直接写 `DapCore*` 组名。
- `signs.line_highlight`：断点行高亮（`true` 或 `{ enabled, hl, priority }`，通过 extmark `line_hl_group`）。
- `signs.vtext`：行尾条件/命中/日志前缀、截断长度、合并计数格式（`enabled=false` 关闭）。
- `stopped.highlight` / `stopped.hl_group` / `stopped.priority`：停住行高亮颜色与优先级。
- `dapview.icons` / `dapview.highlights`（逻辑名或 `DapView*` 组名）/ `dapview.windows` / `dapview.winbar`。
- 默认高亮都用 `default = true` 定义，`:hi` 先把用户颜色放进去不会被覆盖；setup 里显式传的强制生效。

## 交互原则（尼尔森十大原则落地清单）

所有交互改动的验收标准：逐条对照下表，找不到落点的交互不新增。

| 原则 | 本插件的具体落点 |
| --- | --- |
| 1 系统状态可见性 | 启动即打开面板并把状态写到 winbar（`启动中… / 运行中 / 已暂停 / 已退出（exit code N）/ 已结束 / 启动失败（stage）`）；`snapshot.progress` 显示为 `运行中 · 任务 42%`（`dapview.format_status`）；断点行有 sign + 行尾条件/命中次数；REPL 有 `dap> ` 提示符 |
| 2 系统与真实世界一致 | 统一中文界面用词（监视 / 作用域 / 异常 / 断点 / 线程 / 会话 / 输出），与命令、报错、文档一致；错误里直接用用户熟悉的词（"先让程序停在断点上"） |
| 3 用户控制与自由 | `Esc`/`q` 关闭 prompt/帮助/hover/面板；prompt 可取消；`<C-s>` 提交；终止/重启随时可用；面板关闭不丢断点与状态；`g?` 随时看帮助 |
| 4 一致性与标准 | 所有写操作走 `core.apply`，失败统一 `dap-ui.apply` → `report_error`（WARN + 提示）；同一动作在不同布局用同一语义（`<CR>` 展开/跳转，`a` 添加，`e` 编辑，`d` 删除，`q` 关闭） |
| 5 防错 | 配置在启动前走 schema 校验（必填/类型/枚举）；能力门禁（不支持的请求直接拒绝并解释）；表单回填现值、历史可翻、输入框挂补全；临时断点自动回收 |
| 6 识别而非回忆 | `g?` 帮助从当前 buffer 的真实键位映射生成（`dapview/help.lua`），不会和实际键位漂移；winbar 常驻显示 section 键位 `[W] [S] …`；`:DapCoreUI` 带补全 |
| 7 灵活高效 | F5/F9/F10/F11/F6、`]B`/`[B`、`<leader>d*` 全套可配（`keymaps.apply`）；多会话/多配置 picker；`<F9>` 在面板里也能切 |
| 8 美观简约 | 单一 dapview 窗口 + winbar 标签；prompt 单父窗 + 字段框；hover 浮窗只给表达式/值/类型；空状态给出原因而不是空屏幕 |
| 9 帮助识别诊断恢复 | 错误统一 `[code] 文案` + `error_hint` 下一步建议（路径不存在→cargo build、adapter 未装→checkhealth、超时→wire 日志、Rust 无调试信息→Cargo profile 提示）；`launch` 失败保留面板与 console 输出，不自动关闭面板 |
| 10 帮助与文档 | `g?` 上下文帮助、`:DapCoreUI help`、`:checkhealth dap-core`、`:help dap-core`、README 快速上手与 UI-DESIGN 本表 |
