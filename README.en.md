# dap-core.nvim

> [中文](README.md)

A UI-agnostic DAP core: session state machine, breakpoint framework, capability negotiation, adapter configuration, launch.json, watch expressions, and AI projection layer.
The UI lives in a separate repository [`dap-ui.nvim`](../dap-ui.nvim) (provides `:DapCoreUI`, the dapview panel, breakpoint signs, inline values, hover, REPL, disassembly, memory views, etc.).

It exists for one reason: **adding a breakpoint kind or a debug adapter should be a table, not a core change.**

```lua
local dap = require("dap-core")

-- Adapters: plain tables, same shape as nvim-dap
dap.adapters.debugpy = {
  type = "executable",
  command = "python3",
  args = { "-m", "debugpy.adapter" },
}

-- Configurations: implicitly bound by filetype, no bind method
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

-- The only write entry point: an intent (plain data)
dap.apply({
  type = "breakpoint.add",
  kind = "function",
  payload = { name = "mymodule.run", hit_condition = ">3" },
})
```

```
UI / AI / CLI  ──apply(intent)──▶  dap-core  ──whole-group replace──▶  adapter
               ◀──on(event)────   (truth)   ◀──events───────────────
               ◀──snapshot()───
```

## Repository layout

```
lua/dap-core/          Kernel: state machine, sessions, breakpoint framework, capabilities, config, persistence, health
lua/dap-ext/           Optional: adapters_dir loader, launch.json (jsonc), schema, project memory, per-source-file breakpoints, JS private protocol helper
lua/dap-ai/            Optional: projects snapshot/events into compact text and tool schemas (no network calls)
examples/assert-kind/  Third-party breakpoint kind example (zero core changes)
examples/adapters/     Example adapter descriptors
examples/mcp/          MCP server skeleton
tests/                 Unit tests (luajit) + integration tests (headless nvim + real debugpy/delve/codelldb)
```

## Design principles

1. **Single source of truth**: breakpoints/sessions/watches live only in core; UI renders `snapshot()`.
2. **Kinds are declarative descriptors**: a new breakpoint kind is a table; core does not know the list of kinds.
3. **Explicit state machine**: legal transitions live in a table; illegal ones error out.
4. **Consistency is sync's job**: resend whole `setBreakpoints` groups per DAP semantics, so drift/reconnect/multi-session collapse into one problem.
5. **Namespaced events**: `session.*`, `breakpoint.*`, `watch.*`, `config.*`, `core.*`.
6. **Capabilities are negotiated once**: `caps:supports(key)` is the only question; unknown capability ≠ unsupported (local intent is kept, sync skips later).
7. **core knows no "user"**: no input prompts, window jumps, or notifications; external abilities are injected via `env`.

## Installation and minimal setup

Requires Neovim 0.10+; `lua/dap-core` is pure Lua and unit-testable under luajit.

```lua
-- lazy.nvim example (with dap-ui.nvim)
{
  "you/dap-core.nvim",
  dependencies = { "you/dap-ui.nvim" },
  config = function()
    local dap = require("dap-core")

    -- Option 1: plain tables
    dap.adapters.debugpy = { type = "executable", command = "python3", args = { "-m", "debugpy.adapter" } }
    dap.configurations.python = {
      { name = "Python: Current File", type = "debugpy", request = "launch", program = "${file}" },
    }

    -- Option 2: split into dap/<name>.lua files (like lsp/), loaded explicitly
    -- Each file returns { adapters = {...}, configurations = { ft = {...} }, setup = function(dap) end }
    -- require("dap-ext.adapters_dir").load()

    dap.setup({})
  end,
}
```

Common `dap.setup(opts)` fields:

| Option | Description |
| --- | --- |
| `configurations` | Extra array of configurations (merged with `dap.configurations`) |
| `inputs` / `compounds` | launch.json-style inputs / compounds |
| `path_mappings` | Global source path mappings (remote ↔ local); can also be set per adapter/configuration |
| `breakpoint_state` | Per-source-file sharded breakpoint persistence (enabled by default; independent of launch cwd, legacy per-cwd files auto-migrated; `false` disables, or pass `{dir, root, notify}` where `root` scopes the workspace shard for breakpoints without a source; `vim.g.dap_core_no_persist = 1` also disables) |
| `request_timeout` | Request timeout in ms (default 30000; initialize/configurationDone/disconnect/terminate have their own defaults) |
| `log` | `{ level, wire, path }` wire logging (or call `dap.log(opts)`) |
| `env` | Override injected environment (`notify`, `run_in_terminal`, `schedule`, ...) |

## Adapters (plain tables, nvim-dap shaped)

`dap.adapters.<name>` supports:

```lua
-- stdio spawn
{ type = "executable", command = "debugpy-adapter", args = { "--stdio" } }
-- TCP server started externally
{ type = "server", host = "127.0.0.1", port = 5678 }
-- TCP server spawned by core: {port} is a single-brace placeholder (${...} is for config variables)
{ type = "spawn_tcp", command = "dlv", args = { "dap", "--listen=127.0.0.1:{port}" } }
-- Wait for a readiness marker after spawn
{ type = "spawn_tcp", command = "node", args = { "dapDebugServer.js", "{port}" }, ready_pattern = "Debug server listening" }
```

Optional fields: `aliases`, `default_request`, `keep` (fields to pass through untouched, e.g. JS `type` / `__pendingTargetId`), `schema` (launch/attach JSON-Schema-like field specs driving validation/defaults/forms), `prepare(config, ctx)` (called after variable substitution; returns the modified config), `repl_context`. `transport` may also be a function or a table.

String fields that hold a **function** are evaluated when the configuration is resolved (nvim-dap convention):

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

Variable substitution supports `${workspaceFolder}`, `${file}`, `${relativeFile}`, `${fileBasename}`, `${fileBasenameNoExtension}`, `${fileDirname}`, `${fileExtname}`, `${env:NAME}`, `${input:ID}`. `${command:...}` is unsupported and returns `unsupported_variable`.

Validation: if an adapter registers a `schema`, defaults are applied then required/type/enum are checked; failures return `invalid_config` with `problems`. `dap.schema_for(type, request)` / `dap.config_fields(...)` drive form generation.

`examples/adapters/` contains full descriptors (debugpy / delve / codelldb / lldb / netcoredbg / jdtls / js) you can copy into your config directory. The `dap/<name>.lua` loader is optional:

```lua
require("dap-ext.adapters_dir").load()   -- scans runtimepath for dap/*.lua
```

The loader only merges tables; `dap.setup()` syncs them into core. Core ships no adapters.

## Public API

All functions return plain data, JSON-encodable.

| API | Description |
| --- | --- |
| `dap.setup(opts)` | Initialize / rebuild (clears sessions and breakpoints; repeated setup is safe and won't overwrite the breakpoint file) |
| `dap.reconfigure(opts)` | Change options without rebuilding (sessions, breakpoints, listeners kept) |
| `dap.apply(intent)` | The only write entry point; returns a result table or `nil, err` |
| `dap.snapshot()` | The only read entry point (sessions / stopped / breakpoints / watches / configs / kinds / progress / inputs / compounds / filetypes / events) |
| `dap.query(name, args, cb)` | Adapter request round-trip, `cb(err, body, extra)` |
| `dap.on(event, fn, opts)` / `dap.off(handle)` | Subscribe to events |
| `dap.resolve(anchor)` | Resolve an editor anchor into candidate breakpoint kinds |
| `dap.register_breakpoint_kind(name, desc)` | Register a breakpoint kind |
| `dap.session([id])` / `dap.sessions()` / `dap.launch(target, overrides)` | Sessions |
| `dap.stop(reason)` / `dap.restart(opts)` | Stop / restart (full restart by default; in-place `restart` request when supported and `mode = "request"`) |
| `dap.watches()` / `add_watch` / `remove_watch` / `refresh_watches` | Watches |
| `dap.save_watches(path)` / `load_watches(path)` | Persist watches |
| `dap.save_breakpoints(path)` / `load_breakpoints(path)` | Persist breakpoints (only fields whitelisted in each descriptor's `persist`) |
| `dap.run_to_cursor(line, opts)` | Run to cursor with a temporary breakpoint |
| `dap.set_variable(args, cb)` / `dap.set_expression(args, cb)` | Modify variables / expressions |
| `dap.register_adapter(def)` / `dap.register_transport(name, open)` | Low-level registration |
| `dap.configurations_for(filetype)` / `default_configuration(ft)` / `filetypes()` / `compounds()` / `inputs()` | Config readers |
| `dap.log(opts)` | Logging (`core.log().tail(n)`, `clear()`, `wire`) |
| `:checkhealth dap-core` | Health check (adapters, transports, executables) |

### Intents

Legal `type` values for `dap.apply()` (required args via `dap.intents()` / `require("dap-core.intent").REQUIRED`):

- Breakpoints: `breakpoint.add {kind, payload}`, `breakpoint.add_at {anchor, kind?}`, `breakpoint.toggle_at`, `breakpoint.remove {id}`, `breakpoint.patch {id, payload, unset?}`, `breakpoint.set_enabled {id, enabled}`, `breakpoint.toggle {id}`, `breakpoint.clear`, `breakpoint.import {data}`, `breakpoint.data_info {variables_reference, name}`
- Session: `session.start {spec}`, `session.launch {config|name|adapter}`, `session.stop {reason?}`, `session.restart`, `session.focus {session_id}`, `session.request {command, arguments?}`, `session.resume`, `session.pause`, `session.step {kind, target_id?}` (kind is the DAP command name `next/stepIn/stepOut/stepBack/reverseContinue`, reverse ones are capability gated)
- Execution control: `session.run_to_cursor {line}`, `session.goto {line}`
- Variables: `variable.set {variables_reference, name, value}`, `expression.set {expression, value}`
- Watches: `watch.add {expression}`, `watch.remove {id}`, `watch.toggle {id}`, `watch.clear`
- Config: `config.add`, `config.remove`, `config.set_input`, `config.add_input`, `config.add_compound`, `config.schema`, `config.set_filetype`
- Compounds: `session.launch_compound {name}`

Common error codes: `invalid_intent`, `invalid_args`, `invalid_anchor`, `invalid_config`, `invalid_payload`, `not_stopped`, `unsupported` (with `detail.capability`), `unresolved_input` (with `detail.input`), `already_started`, `not_active`, `request_timeout`, `protocol_closed`, `adapter_prepare_failed`.

### Events

`dap.on(event, fn)` (dispatched through `vim.schedule`, never in a socket fast event):

- Session: `session.launching`, `session.started`, `session.running`, `session.stopped {stop}`, `session.continued`, `session.exited {exit_code}`, `session.terminated {restart}`, `session.closed {reason}`, `session.error {stage, err}`, `session.state`, `session.thread`
- Adapter events: `session.event {event, body}` and `session.event.<event>` (e.g. custom `probe-rs-rtt-data`)
- Breakpoints: `breakpoint.added/removed/updated/toggled`, `breakpoint.hit`, `sync.sent/done/failed/flushed`
- Watches: `watch.added/removed/updated/cleared`
- Config: `config.added/removed/input/input_defined/compound/filetype`
- Others: `session.output {category, group, output}`, `session.progress`, `session.capabilities`, `session.child_started`, `variable.changed`, `core.reconfigured`

## Queries (`dap.query`)

Read-only round-trips: `threads`, `stack_trace {thread_id}`, `scopes {frame_id}`, `variables {reference}` (also accepts `variablesReference`; supports `start/count/filter`), `evaluate {expression, frame_id?, context?}`, `modules`, `loaded_sources`, `source`, `disassemble`, `read_memory` (returns `(err, body, {bytes, hex, unreadable_bytes})`), `write_memory`, `breakpoint_locations`, `goto_targets`, `step_in_targets`, `completions`, `exception_info`, `data_breakpoint_info`, `goto`, `restart`.

## Breakpoint kinds

Built-in: `source` (line / condition / hit condition / logpoint), `column` (column breakpoint, `column >= 1`), `function` (name / regex), `data` (data breakpoint, needs `data_id`/`access_type`), `instruction` (address/reference + offset), `exception` (global exception filters, `anchor = { filter = ... }`).

Custom kinds are declarative descriptors:

```lua
require("dap-core").register_breakpoint_kind("assert", {
  label = "Assert breakpoint",
  position = "source",       -- "source" | "none"
  scope = "buffer",          -- "buffer" | "global"
  request = "setBreakpoints",-- or a custom request name
  order = 15,                -- candidate ordering at the same anchor
  persist = { "source", "line", "expression" },
  required = { "source", "line", "expression" },
  from_anchor = function(anchor, ctx) ... end, -- build payload from editor anchor
  encode = function(payload, entry, ctx) ... end, -- payload sent to adapter
  decode = function(payload, bp, ctx) ... end,    -- adapter line -> payload
  available = function(caps) ... end,
  modifiers = { condition = "supportsConditionalBreakpoints", ... },
  payload = function(entries, opts) ... end, -- custom group payload
  batch = false,
})
```

See `examples/assert-kind/` for a full example. Breakpoint persistence saves each descriptor's `persist` whitelisted fields plus a source anchor (line text and neighboring lines) so breakpoints relocate correctly after code edits/insertions; they are restored per source file path on restart (independent of launch cwd; legacy per-cwd files are auto-migrated) (restored location breakpoints start as `pending`, then sync to the adapter). `hit_count` is updated from `hitBreakpointIds`.

Snapshots also carry runtime-only fields: `instances` (locations resolved by the adapter; multiple for same-name function breakpoints) and `last_hit` (adapter id and top-frame location of the current stop, cleared on continue). These are never persisted.

## Watches

Watches live in core (evaluated at the selected frame, survive sessions, readable/writable by AI): `dap.add_watch(expr)`, `dap.watches()`, `dap.refresh_watches(opts, cb)`. They refresh automatically on `session.stopped` and reset results on resume/exit. Evaluation needs a frame: select a frame in the UI, or pass `frame_id` explicitly (`refresh_watches{frame_id=...}`).

## launch.json / inputs / compounds

```lua
local lj = require("dap-ext.launchjson")

-- Parse a launch.json (comments and trailing commas allowed), load configs into core
local report = lj.load(core, "/path/.vscode/launch.json")
-- Walk up to the nearest .vscode/launch.json / launch.json
local report, err, path = lj.load_discovered(core)
-- Compound configuration
require("dap-core").apply({ type = "session.launch_compound", name = "Server + Client" })
```

- Variables: `${workspaceFolder}`, `${file}`, `${relativeFile}`, `${fileBasename}`, `${fileBasenameNoExtension}`, `${fileDirname}`, `${fileExtname}`, `${env:NAME}`, `${input:ID}`.
- Missing `${input:ID}` stays as `unresolved_input`; the UI prompts, writes `config.set_input`, and retries.
- `dap-ext/projects.lua`: remembers the last configuration name per project root.
- `dap-ext/from_package.lua`: generates descriptors from a VS Code extension's `package.json` `contributes.debuggers`.
- `dap-ext/schema.lua`: schema-driven form fields (text/bool/option/list) and value round-tripping.

## AI projection layer (`dap-ai`, optional)

No network calls; projection only:

```lua
local ai = require("dap-ai")
local text = ai.context({ frames = 3, vars = 10 })   -- compact text (200-line budget by default)
local tools = ai.tools.list()                        -- tool descriptions + JSON schema derived from dap.intents()
ai.call("session.step", { kind = "stepOver" })       -- validated and forwarded as an intent
```

`dap-ai` does not depend on dap-ui. `require("dap-ai").setup{...}` registers the `:DapAsk` command (pure Lua helpers, no model calls). Tool names map `session.step` → `session_step`.

## Embedded / private protocol extensions

- Custom DAP events pass through via `dap.on("session.event.<name>", fn)`; core stays clean.
- Private reverse requests / commands use `session:request(command, args, cb)` or `session:on_request(...)`, e.g. `lua/dap-ext/js_debug.lua` (`setExcludedCallers`).
- New transports: `dap.register_transport(name, open)`; the kind owns open/close/error reasons.
- Extra UI sections / stream windows come from `dap-ui.nvim`'s `register_section` / `open_stream` without touching core.

## Logging & health

```lua
require("dap-core.log").configure({ level = "debug", wire = true, path = nil })
local log = require("dap-core").log()
log.tail(50)   -- last 50 entries
```

`:checkhealth dap-core` reports adapter count, transports, and common debugger executables (python3/debugpy/node/go/dlv/rustc, etc.). `→`/`←` entries are DAP wire messages (`wire=true`).

## Troubleshooting (common environment issues)

- **Rust/Go breakpoint hits but Locals show `<error> = no variable information...`**: make sure `Cargo.toml` has `[profile.dev] debug = 2` and `split-debuginfo = "packed"` (recent rustc + macOS ld default to `unpacked`, leaving debug info in `.dSYM`/`.o`; lldb-dap needs packed to read `.dSYM`). Then `cargo build`.
- **macOS `/tmp`, `/var` symlinks**: rustc/go embed real paths in debug info; compare breakpoint/stack paths using real paths (`vim.loop.fs_realpath`). Non-location breakpoints (function/data/instruction/exception) don't depend on source lines.
- **js-debug**: needs Node; `dapDebugServer.js` uses `spawn_tcp` (default `ready_pattern = "Debug server listening"`); `startDebugging` child sessions reuse the parent port; `provisionalBreakpoint`/`Unbound breakpoint` responses are treated as `pending`.
- **Unknown capability ≠ unsupported**: intents are recorded before initialize finishes; when sync discovers the adapter lacks a capability, the breakpoint is marked `unsupported` and a WARN names the missing capability field (in dap-ui).

## Tests

```bash
./scripts/test.sh            # unit (luajit tests/run.lua) + all headless integration tests
./scripts/test.sh unit       # unit only
./scripts/test.sh python     # integration tests whose name contains python
```

Integration tests need `nvim` (0.10+) and real debuggers (debugpy, optionally delve/codelldb/lldb-dap). `scripts/test.sh` passes `--cmd "let g:dap_core_no_persist=1"` so tests don't touch your breakpoint files.

## Docs

- `README.md` — 中文 README
- `doc/dap-core.txt` — Vim help (`:h dap-core`)
- `DESIGN.md` — design principles and architecture constraints
- `../dap-ui.nvim/README.en.md` / `../dap-ui.nvim/doc/dap-ui.txt` — UI plugin
