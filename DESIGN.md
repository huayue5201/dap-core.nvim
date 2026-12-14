# dap-core.nvim 设计原则

> 目标：一个**不带 UI、不带策略**的 DAP 内核。断点类型可声明式扩展；任何 UI、自动化、
> AI 代理都只能通过 core 的公开契约读写状态。

## 0. 先回答"可能吗"

可能，但有三个前提条件，缺一个就会退化成第二个 nvim-dap：

1. **真值唯一**。core 独占状态，UI/AI 只做投影（projection）。一旦允许 UI 反向写状态
   （比如把 sign 表当数据库），所有抽象都会失效。
2. **接口是数据，不是回调链**。对外只有 `snapshot()` / `apply(intent)` / `on(event)`。
   只要出现 `on_done` 嵌套，扩展方就必须读源码才知道时序。
3. **状态机显式**。合法状态与转移写在表里，非法转移直接报错，而不是靠若干布尔字段
   互相猜测。竞态在结构上被消灭，而不是靠 `dirty` 标记打补丁。

## 1. 分层与依赖方向

```
        UI / AI / 自动化（本仓库不提供）
                    │  只能 ↓
              ┌─────┴─────┐
              │  intent   │  纯函数：校验 + 应用 + 产出 effect
              └─────┬─────┘
   ┌────────────────┴────────────────┐
   │            core                 │
   │  store(真值) · registry(类型)    │
   │  sync(一致性) · state(状态机)    │
   │  capabilities · bus(事件)        │
   │  adapters(传输从哪来)            │
   │  config(变量替换 + 命名配置)     │
   │  log(线日志)                     │
   │  protocol · transport · session  │
   └────────────────┬────────────────┘
                    │  DAP
                debug adapter
```

依赖只能向下。`core` **不得** `require` 任何 UI 模块、不得调用 `nvim_win_*`、
不得 `vim.fn.input()`。外部能力（notify/schedule/定时器）通过 `env` 注入，
以便 headless 测试与未来的非 Neovim 宿主。

## 2. 七条原则

### P1 真值唯一：store 是唯一事实来源
断点不存放在 sign、不存放在 buffer 变量、不存放在 session 的临时表里。
`store` 持有 `{ kind, id, payload, status, enabled, origin }`，UI 的全部显示内容
都由 `snapshot()` 派生。删除 sign 不等于删除断点；UI 崩溃不影响状态。

多会话时"一份"指**同一个断点对象**：每个会话的答复记在 `bp.sessions[session_id]`，
对外聚合到 `bp.status`（verified 优先）。"py 会话里有效、go 会话里无效"因此不需要
两份断点列表来表达 —— 状态是断点的一个维度，不是新的真值。

### P2 类型是声明式描述符，不是代码分支
新增一种断点类型 = 加一个 table（约 30 行），不修改 core 任何文件。
描述符声明：DAP 请求名、位置语义、payload 编解码、需要的 capability、
是否与源码断点合并、持久化字段白名单。

```lua
---@class dap-core.BreakpointKind
---@field position   "source"|"named"|"address"|"none"   -- 位置语义
---@field request    string        -- 例如 "setFunctionBreakpoints"
---@field capability string        -- 例如 "supportsFunctionBreakpoints"
---@field encode     fun(bp):table -- store 中的断点 → DAP 请求元素
---@field decode     fun(el, bp)   -- DAP 响应元素 → 回填 bp.status/id
---@field merge_into_source boolean -- 是否并入 setBreakpoints（如 column）
---@field persist    string[]      -- 持久化字段白名单
---@field from_anchor fun(anchor):table? -- 编辑器位置 → payload（UI 只说"我在哪"）
---@field matches      fun(payload, anchor):boolean -- 反向命中，用于 toggle

-- 组级钩子：请求参数不是"每断点一个元素"时用（exception 断点即此例）
---@field payload      fun(entries, opts):table  -- 覆盖默认的 { breakpoints = {...} }
---@field batch        boolean  -- 响应不逐条对应；成功即视为整组生效
```

**没有组级钩子时，core 里必然出现 `if request == "setExceptionBreakpoints"`。**
`exception` 类型就是对这条设计的回归测试：`setExceptionBreakpoints{filters}` 与
`setBreakpoints{source, breakpoints}` 形状完全不同，但它走的是同一条
store → dirty → sync → 回填 的路径，没有任何分支判断。

有了它，"各种调试器的断点类型"不再是 core 的工作量，而是描述符的工作量。

**这两行 `from_anchor` / `matches` 是断点可扩展性的最后一环。** 缺了它们，UI 必须知道
"source 需要 path+line、instruction 需要地址"，于是 UI 里长出 `if kind == "source"`，
类型扩展性在 UI 层归零。加完之后，UI 的按键永远只有一句：

```lua
core.apply({ type = "breakpoint.toggle_at", anchor = { path = file, line = ln } })
```

锚点（anchor）是跨层的中性词汇：`{ path, line, column, name, address, data_id, bufnr }`。
core 不解释它，描述符自己决定吃不吃；`core.resolve(anchor)` 把候选与既有断点一起交出来。

### P3 状态机显式，请求受状态约束
`suspended` 的 DAP 请求（`stackTrace`、`scopes`、`variables`）只有在 `stopped`
状态下才合法；`setBreakpoints` 只在 `configuring` / `running` / `stopped` 合法。
请求在状态不满足时进入队列或直接失败，不做静默发送。

### P4 一致性由 sync 负责，不由调用方负责
断点变更 → 标记该 kind 为 dirty → 去抖合并 → 整表替换 → 失败回滚到 last-good。
**空表也必须发一次**（否则 adapter 端的断点不会被清掉），这是 nvim-dap 的使用者
经常踩的坑，属于 core 的职责而不是插件作者的职责。

### P5 事件有命名空间与载荷契约
`bus:on("breakpoint.added", fn)`，事件名是点分命名空间，payload 有 schema 说明。
禁止用 `before/after.<DAP command>` 这种字符串缝合点——它把 DAP 线协议暴露成
扩展 ABI，adapter 一改就断。

### P6 能力协商集中且只读
`initialize` 响应一次性解析成 `caps`，所有判断走 `caps:supports(key)`；
描述符只声明自己需要的 capability key，不写 `if caps.supportsX then` 散落各处。

**能力未知 ≠ 不支持。** `initialize` 之前 `caps` 是 unknown，此时描述符照常被
`resolve` 列为候选（本地意图优先），真正不支持的组在 sync 阶段被跳过，并在快照里
以 `pending` 呈现。否则"启动配置里预置的断点"在 UI 上会凭空消失一次。

`exception` 断点没有 `supportsExceptionBreakpointFilters` 这个能力字段（DAP 里不存在），
它的可用性证据是 `exceptionBreakpointFilters` 列表非空 —— 这类"证据不是布尔值"的
情况同样放进描述符的 `available(caps)`，而不是 core 的 if。

### P7 core 不认识"用户"
core 不知道 keymap、不知道浮窗、不知道 REPL、不知道是否有人看着屏幕。
因此 core 可以被 neotest、CI、AI 代理直接使用——它们只发 intent、读 snapshot。

### P8 会话策略：不让调用方等，也不让 adapter 挂

DAP 是"请求-响应 + 事件"的线协议，它没有规定超时，也没有规定谁来实现
`runInTerminal` 这类**反向**请求。这两块正是普通客户端最容易烂掉的地方，core 必须显式处理：

| 问题 | 做法 | 为什么不是"抄 nvim-dap" |
| --- | --- | --- |
| adapter 不回请求 | `Session:request` 自带超时（默认 30s，per-command 可覆盖，0 = 不超时），到点回 `request_timeout` 并把 seq 从 pending 摘除 | 迟到的响应绝不能再触发回调，否则会有"一次请求两次结果"的竞态 |
| adapter 反向请求 | `on_request(fn)` 钩子 + `env.run_in_terminal` 注入点；无人处理时**明确回失败** | 回失败 adapter 会走降级路径；不回答则 adapter 与用户一起卡死 |
| 重启 | `restart()` 默认整轮重启：disconnect → 用同一 spec 重新 spawn → 重跑配置钩子（断点从 store 重放） | 断点是跨会话事实，重启不能要求调用方重设；旧 transport 的回调用"代际"守卫失效 |
| 关闭顺序 | `_shutdown` 幂等 + `once_closed` 钩子；`stop` 先 DAP disconnect/terminate，2s 兜底 | 否则重启时新旧会话的定时器会互相关闭对方 |

这三件事都不产生 UI 语义，因此留在 core；`runInTerminal` 的"终端长什么样"才属于 UI（通过 env 覆盖）。

`restart` 的两种模式语义不同，别混：
- `mode="full"`（默认）：旧 adapter 进程结束，新进程从零协商能力、重放断点。**任何 adapter 都适用。**
- `mode="request"`：发 DAP `restart` 请求。省一次 spawn，但 adapter 可能重发 `initialized`
  并要求重设断点；当前实现不重跑配置阶段，只在 adapter 已知不需要时使用。

## 3. 公开契约（唯一的 ABI）

```lua
local core = require("dap-core")

core.setup({ env = {...} })          -- 注入环境（可选）
core.apply(intent)      -> ok, err   -- 所有写操作的唯一入口
core.snapshot()         -> table     -- 所有读操作的唯一入口（纯数据，可序列化）
core.resolve(anchor)    -> table     -- 位置 → 已有断点 + 可建类型（同步、只读）
core.on(event, fn)      -> handle    -- 订阅，返回可取消的 handle
core.launch(target, overrides) -> ok, err        -- 配置名/下标/表 → 会话
core.configurations()   -> table    -- picker 的数据源（core 不弹窗）
core.register_adapter(def)  -> def, err          -- 注册一种 adapter 描述符（数据）
core.register_transport(name, open)              -- 注册一种传输方式（机制）
core.register_breakpoint_kind(name, descriptor)  -- 断点类型的唯一扩展公开点
```

intent 是纯数据，可被任意来源构造（键位、脚本、AI）：

```lua
core.apply({ type = "breakpoint.add", kind = "function", name = "main" })
core.apply({ type = "breakpoint.toggle_at", anchor = { path = f, line = 12 } })
core.apply({ type = "breakpoint.set_enabled", id = "...", enabled = false })
core.apply({ type = "session.launch", adapter = "debugpy", config = {...} })
core.apply({ type = "session.request", command = "evaluate", arguments = {...} })
```

好处：AI 不需要理解 Neovim，也不需要稳定的内部函数名；只需要会写 intent、
会读 snapshot。UI 亦然。**契约是数据，所以不会随重构断裂。**

## 4. 非目标（明确不做）

- 不做 sign / virtual text / 浮窗 / repl / 断点列表视图（属于 UI 层）
- 不做 keymap 与 command（只提供 intent 名，映射由 UI 层决定）
- 不做 adapter 安装器（不探测 vscode 扩展目录、不查版本）
- core 不读 launch.json 文件（读取在可选层 `lua/dap-ext/launchjson.lua`；core 只做变量替换、命名配置、传输解析）
- core 里不出现具体 adapter 的名字：`debugpy` / `delve` / `lldb` 这些只允许在 `lua/dap-ext/adapters/` 与 `examples/` 里。core 出现的字符串只能是枚举（`"stdio"`、`"launch"`）或能力名。判定规则由 `tests/spec_boundary.lua` 守着
- 不做"自动跳转到停止处"这类用户策略（core 只发 `session.stopped` 事件）
- 不做多会话的"复杂调度"（已支持多个并行会话与按会话投递断点；但不做权限、
  分组、依赖顺序这类调试器编排 —— 那属于 UI 的会话管理）

### P10 持久化只存意图
落盘由描述符的 `persist` 白名单决定（`filter` / `line` / `condition` …），
`verified` / `adapter_id` / `message` 一律不存：它们是 adapter 的答复，重启后必须重新协商。
未知 kind 的条目在载入时被跳过并报告，而不是让整份文件失效。

### P11 字段契约来自 adapter，不来自我们
配置字段的正式定义只有一处：adapter 的 `package.json → contributes.debuggers[].configurationAttributes`。
`lua/dap-core/schema.lua` 只做三件事：注册它、用它校验（`invalid_config`，问题定位到字段）、
用它生成表单字段/默认值。**不维护第二份手写字段表**——手写的那份一定会和 adapter 漂移。

同理，配置文件格式我们不自造：`launch.json`（jsonc）由 `lua/dap-ext/launchjson.lua` 解析，
它属于**可选层**：core 不 require 它，不装也不影响 core。

### P9 配置与 adapter 各自独立于会话

三条不变量：

- **adapter 定义只说"怎么连"**（`transport`），不关心断点、状态机、UI。
  `command`/`args` 只是 `transport` 的简写；`transport` 可以是函数，按配置动态解析。
- **configuration 是数据**，不是代码路径：`${...}` 变量在**解析时**替换，
  缺失就报错（`unresolved_input` / `unknown_variable`），由 UI 补值（`config.set_input`）
  或 AI 追问。绝不静默变成空串 —— 静默失败会把"用户没填"变成"程序参数为空"。
- **日志是旁路**：`log.wire` 在协议层记录原始 JSON 文本，环形缓冲 + 可选落文件。
  它不参与任何状态推进，关闭时零成本。

adapter 的断点反馈（`verified` / 行号修正 / `removed`）经 `store:reconcile` 写回真值：
adapter 是唯一知道"这条断点能不能生效"的人，但**用户意图**（`enabled`）永不被反馈覆盖。

## 5. 演进路线

- **阶段一（本仓库当前）**：状态机 + 断点 store/registry/sync + 最小 session。
  可用性标准：能对一个真实 adapter 完成 initialize → 设四类断点 → configurationDone。
- **阶段二**：UI 层（独立仓库，只依赖 `snapshot`/`apply`/`resolve`/`on`）。
  约束见 `UI-DESIGN.md`：状态白名单、extmark sign、scratch buffer 面板、行漂移对账。
- **阶段三**：AI 层（把 snapshot 喂给模型，把模型输出解析成 intent）。
  因为 ABI 是数据，阶段三不需要改动 core。
