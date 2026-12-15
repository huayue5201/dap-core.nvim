-- dap-ui/init.lua
-- dap-core 的第一个消费者：断点 sign、停住行高亮、状态栏片段。
--
-- 纪律（与 DESIGN.md 的真值唯一一致）：
--   * 这里只读 core.snapshot()、只订阅 core 事件、只调 core.query；
--   * 不 require 任何 dap-core 内部模块（tests/spec_ui_boundary.lua 会检查）；
--   * UI 自己的状态只有"贴过哪些 buffer / 哪个 extmark"，随时可丢、可从 snapshot 重建。

local core = require("dap-core")
local render = require("dap-ui.render")
local signs = require("dap-ui.signs")
local stopped = require("dap-ui.stopped")
local inline = require("dap-ui.inline")
local hover = require("dap-ui.hover")
local util = require("dap-ui.util")

local M = {}

M.render = render
M.signs = signs
M.stopped = stopped
M.inline = inline
M.hover_ = hover
M.prompt = require("dap-ui.prompt")
M.launch_ = require("dap-ui.launch")
M.defaults = require("dap-ui.defaults")
M.views = { disasm = require("dap-ui.views.disasm"), memory = require("dap-ui.views.memory") }

local cfg = {
	core = nil,
	signs = { enabled = true, load_buffers = false },
	stopped = { enabled = true, jump = false },
	inline = { enabled = true, scope = "loc", max = 20, count = 100 },
	hover = { enabled = true, on_cursor_hold = false },
	terminal = { enabled = true, height = 10, auto_close = true, keep_focus = false },
	statusline = true,
	-- 排布：panel（单窗口切 section，默认）| split（栈/监视+断点/输出 三块并排）
	layout = "panel",
	split = { width = nil, height = 8, jump_to_frame = true },
	-- dapview 布局（复刻 nvim-dap-view）：winbar 标签页 + 单窗口
	dapview = nil,
}

local panel = nil
local enabled = false
local handles = {}
local augroup = nil
local pending = false

M.cfg = cfg

local function ui_core()
	return cfg.core or core
end

local function schedule(fn)
	if vim.in_fast_event() then
		vim.schedule(fn)
	else
		fn()
	end
end

--- 面板访问（不存在时返回 nil）。
function M.panel()
	return panel
end

--- 输出独立窗口（宽屏下栈和输出并排）。再调一次关掉。
function M.console_window(opts)
	-- split 布局里底部窗口本来就是输出：把焦点给它，而不是再开一个
	if panel and panel.cfg and panel.cfg.layout == "split" then
		local sm = require("dap-ui.panel.split")
		if sm.is_open() then
			sm.focus("bottom")
			return sm.winid("bottom")
		end
	end
	return panel and panel.open_console_window(opts)
end

function M.close_console_window()
	return panel and panel.close_console_window()
end

--- 面板上的"执行/查询"入口（都走 core.query，结果落到输出 section）。
function M.data_breakpoint(row)
	return panel and panel.data_breakpoint(row)
end

function M.exception_info()
	return panel and panel.exception_info()
end

function M.goto_targets(line)
	return panel and panel.goto_targets(line)
end

function M.completions(text)
	return panel and panel.completions(text)
end

function M.disassemble()
	return panel and panel.disassemble()
end

function M.read_memory(reference, offset, count)
	return panel and panel.read_memory(reference, offset, count)
end

--- 扩展点：给面板注册一个 section（第三方插件用，详见 dap-ui/panel/sections.lua）。
---@param def { name:string, title:string?, group:"left"|"right"|"bottom"?, rows:fun(st:table, snap:table):table[], on_select:fun(row:table, ctx:table)?, keys:table? }
function M.register_section(def)
	return require("dap-ui.panel").register_section(def)
end

--- 命名只读流窗口（RTT / 日志 / 反汇编输出都往这里灌）。
M.streams = require("dap-ui.stream")

function M.open_stream(name, opts)
	return M.streams.open(name, opts)
end

function M.close_stream(name)
	return M.streams.close(name)
end

--- 线日志窗口 / 持久 REPL 缓冲区。
function M.log_window(opts)
	return require("dap-ui.logview").toggle(opts)
end

function M.repl_buffer(opts)
	return require("dap-ui.repl").toggle(opts)
end

function M.launch_last()
	return M.launch_.launch_last()
end

--- 打开面板并看模块列表（mode = "modules" | "sources"）。
function M.show_modules(mode)
	local p = panel
	if not p then
		return nil
	end
	return p.show_modules(mode)
end

--- 重绘（合并同一轮事件里的多次请求）。
function M.refresh()
	if not enabled or pending then
		return
	end
	pending = true
	schedule(function()
		pending = false
		if not enabled then
			return
		end
		if cfg.signs.enabled then
			local ok, snap = pcall(ui_core().snapshot)
			if ok and snap and snap.breakpoints then
				signs.apply(snap.breakpoints.list)
			end
		end
	end)
end

--- 状态栏片段（用户把它塞进 statusline 即可，UI 不接管状态栏）。
function M.status()
	if not cfg.statusline then
		return ""
	end
	local ok, snap = pcall(ui_core().snapshot)
	if not ok or not snap then
		return ""
	end
	return render.status_text(snap)
end

local function subscribe()
	local c = ui_core()
	local function on(name, fn)
		table.insert(handles, c.on(name, fn))
	end

	-- 断点任何变化都重绘 sign：新增/删除/改状态/换行
	on("breakpoint.*", function(payload)
		M.refresh()
		if panel then
			panel.on_event("breakpoint.*", payload)
		end
	end)
	on("session.output", function(payload)
		if panel then
			panel.on_event("session.output", payload)
		end
	end)
	on("watch.*", function(payload)
		if panel then
			panel.on_event("watch.*", payload)
		end
	end)
	on("session.launching", function(payload)
		local spec = payload and payload.spec
		local name = type(spec) == "table" and (spec.name or (spec.arguments and spec.arguments.name)) or nil
		util.schedule(function()
			vim.notify(
				"dap: starting debug session" .. (name and (" · " .. tostring(name)) or "") .. "…",
				vim.log.levels.INFO
			)
		end)
		if panel then
			panel.on_event("session.launching", payload)
		end
	end)
	on("session.running", function(payload)
		util.schedule(function()
			vim.notify("dap: debug session started", vim.log.levels.INFO)
		end)
		if panel then
			panel.on_event("session.started", payload)
		end
	end)
	on("sync.*", function()
		M.refresh()
	end)

	on("session.stopped", function(payload)
		hover.close()
		if cfg.stopped.enabled then
			stopped.on_stopped(c, payload, cfg.stopped)
		end
		if cfg.inline.enabled then
			inline.on_stopped(c, payload, cfg.inline)
		end
		if panel then
			panel.on_event("session.stopped", payload)
		end
	end)
	-- 启动失败 / 协议错误：必须让用户看到，并给出下一步建议，否则像"按了没反应"
	on("session.error", function(payload)
		local err = payload and payload.err
		local msg = type(err) == "table" and (err.message or err.code) or tostring(err or "unknown error")
		local stage = payload and payload.stage or "debug"
		local hint = M.error_hint(msg)
		if payload and type(payload) == "table" then
			payload.hint = hint
		end
		util.schedule(function()
			local text = "dap-ui: failed to start debugging (" .. tostring(stage) .. "）: " .. tostring(msg)
			if hint then
				text = text .. "\n" .. hint
			end
			vim.notify(text, vim.log.levels.ERROR)
		end)
		if panel then
			panel.on_event("session.error", payload)
		end
	end)
	for _, ev in ipairs({
		"session.continued",
		"session.exited",
		"session.terminated",
		"session.closed",
		"session.thread",
		"session.state",
	}) do
		on(ev, function(payload)
			if ev == "session.continued" or ev == "session.exited" then
				stopped.clear()
				inline.clear()
				hover.close()
				if ev == "session.exited" then
					local code = payload and payload.exit_code
					util.schedule(function()
						vim.notify(
							"dap: debuggee exited"
								.. (code ~= nil and ("（exit code " .. tostring(code) .. "）") or ""),
							vim.log.levels.INFO
						)
					end)
				end
			elseif ev == "session.terminated" or ev == "session.closed" then
				stopped.clear()
				inline.clear()
				hover.close()
				M.refresh()
			end
			if panel then
				panel.on_event(ev, payload)
			end
		end)
	end
end

--- 把 intent 错误翻译成可读文案（纯函数，便于测试）。
function M.error_message(err)
	if type(err) ~= "table" then
		return tostring(err)
	end
	local code = err.code
	local msg = tostring(err.message or code or "unknown error")
	if code == "not_stopped" then
		return "not paused; stop the program at a breakpoint first (F5 / <leader>dr, or a breakpoint)"
	end
	if code == "unsupported" then
		local cap = err.detail and err.detail.capability
		return "adapter does not support this capability" .. (cap and ("（" .. tostring(cap) .. "）") or "")
	end
	if code == "invalid_config" then
		local probs = err.detail and err.detail.problems
		if type(probs) == "table" and #probs > 0 then
			local first = probs[1]
			return "configuration validation failed: "
				.. tostring(first.field or "")
				.. " "
				.. tostring(first.message or "")
		end
		return "configuration validation failed (check field types/required fields; edit with :DapCoreUI config)"
	end
	if code == "invalid_payload" or code == "invalid_args" then
		return "invalid arguments: " .. msg
	end
	return msg
end

--- 报错：notify（带下一步提示），并返回 err 供调用方继续处理。
function M.report_error(err)
	if not err then
		return nil
	end
	local msg = M.error_message(err)
	if type(err) == "table" and err.code then
		msg = "[" .. tostring(err.code) .. "] " .. msg
	end
	local hint = M.error_hint(msg)
	if type(err) == "table" then
		hint = hint or M.error_hint(tostring(err.message or ""))
	end
	vim.notify("dap-ui: " .. msg .. (hint and ("\n" .. hint) or ""), vim.log.levels.WARN)
	return err
end

--- 执行 intent；失败时自动报错（原则 9），返回 result, err。
function M.apply(intent)
	local res, err = (cfg.core or core).apply(intent)
	if err then
		M.report_error(err)
	end
	return res, err
end

--- 常见错误 → 下一步建议（纯字符串匹配，方便测试）。
function M.error_hint(msg)
	msg = tostring(msg or ""):lower()
	if msg:find("does not exist", 1, true) or msg:find("no such file or directory", 1, true) then
		if msg:find("target/debug", 1, true) or msg:find("program", 1, true) or msg:find(".dSYM", 1, true) then
			return "Hint: check the program path in the configuration; run cargo build for Rust or build first for C/C++; if the path is wrong, pick the configuration again with :DapCoreUI config."
		end
		return "Hint: a path in the configuration does not exist; check cwd / program; :checkhealth dap-core shows toolchain status."
	end
	if msg:find("not found", 1, true) or msg:find("enoent", 1, true) or msg:find("eacces", 1, true) then
		return "Hint: the adapter or program is not installed/not on PATH; run :checkhealth dap-core or install the debugger."
	end
	if
		msg:find("connection refused", 1, true)
		or msg:find("econnrefused", 1, true)
		or msg:find("tunnel", 1, true)
		or msg:find("timeout", 1, true)
	then
		return "Hint: the adapter did not start or the port/network is wrong; check the wire log with :DapCoreUI log and verify the command and port."
	end
	if msg:find("protocol_closed", 1, true) or msg:find("exited", 1, true) or msg:find("request failed", 1, true) then
		return "Hint: the adapter exited unexpectedly or rejected the request; inspect the wire log with :DapCoreUI log (<leader>dl)."
	end
	if msg:find("unresolved_input", 1, true) then
		return "Hint: a ${input:...} value is missing; restart to get the form, or set a default in launch.json inputs."
	end
	return nil
end

local function autocmds()
	augroup = vim.api.nvim_create_augroup("DapCoreUI", { clear = true })
	-- 打开新文件后把该文件的断点补上（默认不为断点主动 bufload）
	if cfg.hover.on_cursor_hold then
		vim.api.nvim_create_autocmd("CursorHold", {
			group = augroup,
			callback = function()
				M.hover()
			end,
		})
	end
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufWritePost" }, {
		group = augroup,
		callback = function()
			M.refresh()
		end,
	})
end

function M.enable()
	if enabled then
		return true
	end
	enabled = true
	subscribe()
	autocmds()
	M.refresh()
	return true
end

function M.disable()
	if not enabled then
		return true
	end
	enabled = false
	for _, h in ipairs(handles) do
		pcall(h.off)
	end
	handles = {}
	if augroup then
		pcall(vim.api.nvim_del_augroup_by_id, augroup)
		augroup = nil
	end
	signs.clear()
	stopped.clear()
	inline.clear()
	return true
end

function M.toggle()
	if enabled then
		return M.disable()
	end
	return M.enable()
end

---@param opts { core:table?, signs:{enabled:boolean?, load_buffers:boolean?}?, stopped:{enabled:boolean?, jump:boolean?}?, panel:{width:integer?, auto_open:boolean?, focus_on_stop:boolean?, jump_to_frame:boolean?}|false, statusline:boolean?, enable:boolean? }
--- 标准键位（<F5>/<F9>/<F10>/... ），显式调用才生效。
---@param opts table? { mappings = ..., defaults = boolean, prefix = string }
function M.keymaps(opts)
	return require("dap-ui.keymaps").apply(opts)
end

--- 监视表达式：加/删/看（core 持有列表，见 dap-core/watch.lua）。
function M.add_watch(expression)
	return require("dap-core").add_watch(expression)
end

function M.show_watch()
	return panel and panel.show_watch and panel.show_watch() or require("dap-ui.panel").show_watch()
end

--- 面板开关（keymaps 的 toggle_panel 动作走这里，兼容 panel/split/dapview 三种布局）。
function M.toggle_panel()
	if panel then
		panel.toggle()
	else
		require("dap-ui.panel").toggle()
	end
end

--- runInTerminal 的终端窗口（core 只回请求，窗口归 UI）。
function M.terminal()
	return require("dap-ui.terminal")
end

function M.setup(opts)
	opts = opts or {}
	if opts.core then
		cfg.core = opts.core
	end
	if opts.signs then
		for k, v in pairs(opts.signs) do
			cfg.signs[k] = v
		end
	end
	if opts.stopped then
		for k, v in pairs(opts.stopped) do
			if type(v) == "table" and type(cfg.stopped[k]) == "table" then
				cfg.stopped[k] = vim.tbl_deep_extend("force", cfg.stopped[k], v)
			else
				cfg.stopped[k] = v
			end
		end
	end
	if opts.layout ~= nil then
		cfg.layout = opts.layout
	elseif type(opts.dapview) == "table" and opts.dapview.layout ~= nil then
		cfg.layout = opts.dapview.layout
	end
	if type(opts.split) == "table" then
		for k, v in pairs(opts.split) do
			cfg.split[k] = v
		end
	end
	if type(opts.dapview) == "table" then
		cfg.dapview = opts.dapview
	end
	if opts.statusline ~= nil then
		cfg.statusline = opts.statusline
	end
	if opts.inline then
		for k, v in pairs(opts.inline) do
			cfg.inline[k] = v
		end
	end
	if opts.hover then
		for k, v in pairs(opts.hover) do
			cfg.hover[k] = v
		end
	end
	if opts.terminal then
		for k, v in pairs(opts.terminal) do
			cfg.terminal[k] = v
		end
	end
	vim.api.nvim_set_hl(0, "DapCoreUIInline", { link = "Comment", default = true })
	signs.setup(cfg.signs)
	stopped.setup(cfg.stopped)

	-- runInTerminal：装了 UI 终端后 initialize 会声明 supportsRunInTerminalRequest
	local terminal = require("dap-ui.terminal")
	terminal.setup({
		enabled = cfg.terminal.enabled,
		split = "botright " .. tostring(cfg.terminal.height or 10) .. "split",
		auto_close = cfg.terminal.auto_close,
		keep_focus = cfg.terminal.keep_focus,
	})

	if opts.panel ~= false then
		local popts = {}
		for k, v in pairs(type(opts.panel) == "table" and opts.panel or {}) do
			popts[k] = v
		end
		popts.layout = cfg.layout
		popts.split = cfg.split
		local panel_mod = require("dap-ui.panel")
		if cfg.layout == "dapview" then
			local dopts = type(opts.dapview) == "table" and opts.dapview or {}
			panel = require("dap-ui.dapview").setup(dopts, cfg.core or core)
			panel_mod._delegate = panel
		else
			panel_mod._delegate = nil
			panel = panel_mod.setup(popts, cfg.core or core)
		end
	end

	-- 默认启动体验：读 launch.json + 按 filetype 生成语言配置（可关：defaults = false）
	if opts.defaults ~= false and not (type(opts.defaults) == "table" and opts.defaults.enabled == false) then
		require("dap-ui.defaults").setup(type(opts.defaults) == "table" and opts.defaults or {})
	end
	-- 反汇编 / 内存 section（默认注册，可用 views = false 关掉）
	if opts.views ~= false then
		local vo = type(opts.views) == "table" and opts.views or {}
		if vo.disasm ~= false then
			require("dap-ui.views.disasm").setup({ register = true, count = vo.count })
		end
		if vo.memory ~= false then
			require("dap-ui.views.memory").setup({ register = true, count = vo.bytes })
		end
	end
	if opts.enable ~= false then
		M.enable()
	end
	return M
end

--- 求值光标下的表达式（只读：不改变任何 core 状态）。
function M.hover(expression)
	return hover.hover({ core = ui_core(), expression = expression, enabled = cfg.hover.enabled })
end

--- REPL：求值一个表达式并把结果放进面板的输出 section。
function M.repl(expr)
	if panel then
		return panel.repl(expr)
	end
	return false
end

--- 异常断点选择（filter 多选）。
function M.exceptions()
	if panel then
		return panel.exceptions()
	end
	return false
end

--- 编辑给定断点（条件/命中/日志）。
function M.edit_breakpoint(bp)
	if panel then
		return panel.edit_breakpoint(bp)
	end
	return false
end

--- 步进到指定目标（stepInTargets → 选择 → stepIn targetId）。
function M.step_into_target(opts)
	return require("dap-ui.step_target").pick(opts)
end

--- 读项目里的 launch.json（.vscode/launch.json，向上找）；返回注册报告。
function M.load_launch_json(path)
	return M.defaults.load_launch_json(path)
end

--- 反汇编 / 内存视图的刷新入口。
function M.disassemble_refresh(opts)
	return M.views.disasm.refresh(opts)
end

function M.memory_refresh(opts)
	return M.views.memory.refresh(opts)
end

--- 启动配置（选配置 → 启动；缺 ${input:} 会问一次）。
function M.launch(target)
	if target == nil then
		return require("dap-ui.launch").launch_default()
	end
	return require("dap-ui.launch").run(target)
end

--- 选配置 → 编辑字段（保存后可选择立即启动）。
function M.edit_config(config, opts)
	return require("dap-ui.launch").edit(config, opts)
end

--- 选 compound → 启动（:DapCoreUI compound [名字]）。
function M.run_compound(name)
	return require("dap-ui.launch").run_compound(name)
end

function M.pick_compound(opts)
	return require("dap-ui.launch").pick_compound(opts)
end

--- 选配置 → 启动 / 选配置 → 编辑。
function M.pick_config(opts)
	return require("dap-ui.launch").pick_and_run(opts)
end

--- 注册命令，方便手动开关（不在 setup 里自动建，避免和用户命令撞名）。
function M.commands()
	vim.api.nvim_create_user_command("DapCoreUI", function(args)
		local sub = args.args ~= "" and args.args or "toggle"
		if sub == "enable" then
			M.enable()
		elseif sub == "disable" then
			M.disable()
		elseif sub == "toggle" then
			M.toggle()
		elseif sub == "refresh" then
			M.refresh()
		elseif sub == "open" then
			if panel then
				panel.open()
			end
		elseif sub == "close" then
			if panel then
				panel.close()
			end
		elseif sub == "panel" then
			if panel then
				panel.toggle()
			end
		elseif sub == "hover" then
			M.hover()
		elseif sub == "help" then
			if panel and panel.help then
				panel.help()
			else
				vim.notify("dap-ui: see :help dap-core or press g? in the panel", vim.log.levels.INFO)
			end
		elseif sub == "step-target" then
			M.step_into_target()
		elseif sub == "disasm" then
			M.views.disasm.refresh()
		elseif sub == "memory" then
			local addr = args.fargs[2]
			M.views.memory.refresh(addr and { address = addr } or nil)
		elseif sub == "discover" then
			local report, err = M.load_launch_json()
			vim.notify(
				err and ("dap-ui: " .. tostring(err.message))
					or ("dap-ui: registered " .. tostring(report and report.added or 0) .. " configuration(s)")
			)
		elseif sub == "exceptions" then
			M.exceptions()
		elseif sub == "edit" then
			M.edit_breakpoint()
		elseif sub == "launch" then
			local name = args.fargs[2]
			if name then
				M.launch(name)
			else
				M.pick_config()
			end
		elseif sub == "compound" then
			local name = args.fargs[2]
			if name then
				M.run_compound(name)
			else
				M.pick_compound()
			end
		elseif sub == "config" then
			require("dap-ui.launch").pick_and_edit({ run = false })
		elseif sub == "console-win" then
			M.console_window({ position = args.fargs[2], size = tonumber(args.fargs[3]) })
		elseif sub == "exception-info" then
			M.exception_info()
		elseif sub == "goto" then
			M.goto_targets(tonumber(args.fargs[2]))
		elseif sub == "completions" then
			M.completions(args.fargs[2])
		elseif sub == "disasm" then
			M.disassemble()
		elseif sub == "memory" then
			M.read_memory(args.fargs[2], tonumber(args.fargs[3]), tonumber(args.fargs[4]))
		elseif sub == "modules" then
			M.show_modules(args.fargs[2])
		elseif sub == "repl" then
			if panel then
				panel.prompt_repl()
			end
		elseif sub == "repl-buf" then
			M.repl_buffer()
		elseif sub == "log" then
			M.log_window()
		elseif sub == "goto-line" then
			local line = tonumber(args.fargs[2]) or vim.api.nvim_win_get_cursor(0)[1]
			require("dap-core").apply({ type = "session.goto", line = line, path = vim.api.nvim_buf_get_name(0) })
		elseif sub == "launch-last" then
			M.launch_last()
		elseif sub == "stream" then
			local name = args.fargs[2]
			if name then
				M.open_stream(name, { title = "Stream " .. name })
			else
				vim.notify("dap-ui: streams: " .. table.concat(M.streams.list(), ", "), vim.log.levels.INFO)
			end
		else
			vim.notify("dap-ui: unknown subcommand " .. sub, vim.log.levels.WARN)
		end
	end, {
		nargs = "?",
		complete = function()
			return {
				"enable",
				"repl-buf",
				"log",
				"goto-line",
				"launch-last",
				"stream",
				"disable",
				"toggle",
				"refresh",
				"open",
				"close",
				"panel",
				"hover",
				"repl",
				"modules",
				"console-win",
				"exception-info",
				"goto",
				"completions",
				"help",
				"disasm",
				"memory",
				"exceptions",
				"edit",
				"launch",
				"config",
				"compound",
			}
		end,
		desc = "dap-ui: toggle/refresh/open the debug panel",
	})
end

return M
