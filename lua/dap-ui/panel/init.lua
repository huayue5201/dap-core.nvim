-- dap-ui/panel/init.lua
-- 面板：一个窗口、若干 section（栈 / 断点），winbar 切 section。
--
-- 生命周期：
--   stopped   → 自动开（opts.auto_open）并聚焦 section=stack，但**不抢当前窗口焦点**
--   继续运行   → 保留窗口，树清空（信息已过期）
--   会话关闭   → 关窗
--
-- 所有状态都在 Model 里（可丢弃的投影），这个文件只做"窗口 + 键位 + 接线"。

local Model = require("dap-ui.panel.model")
local View = require("dap-ui.panel.view")
local util = require("dap-ui.util")
local prompt = require("dap-ui.prompt")
local Tree = require("dap-ui.panel.tree")

local M = {}

local sections = require("dap-ui.panel.sections")

local BASE_SECTIONS = { "stack", "breakpoints", "watch", "sessions", "modules", "console" }
-- 动态列表：内置 section + 第三方注册的（见 dap-ui.register_section）。
-- 存成同一张表（原地改内容），winbar/点击回调里引用的都是这张表。
local SECTIONS = {}
local TITLES = {
	stack = "Stack",
	breakpoints = "Breakpoints",
	watch = "Watches",
	sessions = "Sessions",
	modules = "Modules",
	console = "Console",
}

local function refresh_sections()
	for i = #SECTIONS, 1, -1 do
		SECTIONS[i] = nil
	end
	for _, name in ipairs(BASE_SECTIONS) do
		SECTIONS[#SECTIONS + 1] = name
	end
	for _, def in ipairs(sections.list()) do
		local found = false
		for _, name in ipairs(SECTIONS) do
			if name == def.name then
				found = true
				break
			end
		end
		if not found then
			SECTIONS[#SECTIONS + 1] = def.name
		end
		TITLES[def.name] = def.title
	end
end

refresh_sections()

--- 扩展点：给面板加一个 section（第三方插件用）。
---@param def { name:string, title:string?, group:"left"|"right"|"bottom"?, rows:fun(st:table, snap:table):table[], on_select:fun(row:table, ctx:table)?, keys:table? }
function M.register_section(def)
	local item = sections.register(def)
	refresh_sections()
	require("dap-ui.panel.split").add_section(def.group or "right", def.name)
	return item
end

local model, view
local core_ref
local cfg = {
	width = 60,
	auto_open = true,
	focus_on_stop = false,
	jump_to_frame = true,
}

local section_idx = 1

local output_queue = {}
local output_scheduled = false

local function flush_output()
	output_scheduled = false
	if not model then
		return
	end
	local items = output_queue
	output_queue = {}
	if #items == 0 then
		return
	end
	model:console_append_batch(items)
end

local function ui_core()
	return core_ref or require("dap-core")
end

local function section_index(name)
	for i, n in ipairs(SECTIONS) do
		if n == name then
			return i
		end
	end
	return nil
end

--- 当前排布是不是 split（三块并排）。
M.cfg = cfg

local function is_split()
	return cfg.layout == "split"
end

local function split_mod()
	return require("dap-ui.panel.split")
end

local function current_section()
	return SECTIONS[section_idx]
end

local function redraw()
	-- 先判 fast event：里面连 nvim_win_is_valid 都不许调
	if vim.in_fast_event() then
		util.schedule(redraw)
		return
	end
	if not model or not view:is_open() then
		return
	end
	local ok, snap = pcall(ui_core().snapshot)
	if not ok then
		return
	end
	model:sync_threads(snap)
	view:render(model, snap)
end

--- winbar：当前 section 高亮，其余可点。
function M.click(idx)
	if is_split() then
		-- split 布局里 section 属于各个窗口，没有"全局 section 序号"可点
		return
	end
	section_idx = idx
	model:set_section(current_section())
	redraw()
end

local function build_winbar()
	local parts = {}
	for i, name in ipairs(SECTIONS) do
		local hl = (i == section_idx) and "%#DapCoreWinbarActive#" or "%#DapCoreWinbar#"
		table.insert(parts, string.format("%s%%%d@v:lua.require'dap-ui.panel'.click@ %s @", hl, i, TITLES[name]))
	end
	local phase = ""
	local progress = ""
	local ok, snap = pcall(ui_core().snapshot)
	if ok and snap then
		local s = snap.sessions and snap.sessions[1]
		phase = (s and s.phase) and ("  " .. s.phase) or ""
		-- 进度条只占一行：有 title 就显示 title + 百分比
		for _, p in ipairs(snap.progress or {}) do
			local pct = p.percentage and string.format(" %d%%", math.floor(p.percentage)) or ""
			progress = progress .. "  " .. tostring(p.title or "") .. pct
		end
	end
	return table.concat(parts) .. "%#DapCoreWinbar#" .. phase .. progress .. "%="
end

local function jump_to(row)
	if not (row and row.path and row.node and row.node.line) then
		return
	end
	local winid = view.winid
	for _, w in ipairs(vim.api.nvim_list_wins()) do
		if w ~= winid then
			local buf = vim.api.nvim_win_get_buf(w)
			local name = vim.api.nvim_buf_get_name(buf)
			if name == row.path then
				vim.api.nvim_set_current_win(w)
				pcall(vim.api.nvim_win_set_cursor, w, { row.node.line, 0 })
				return
			end
		end
	end
end

--- 打开模块/源码路径。焦点留在面板（和 jump_to_frame 一致）。
local function open_file(path, line)
	if not path or path == "" then
		return
	end
	local panel_win = view.winid
	local cursor = { line or 1, 0 }
	for _, w in ipairs(vim.api.nvim_list_wins()) do
		if w ~= panel_win and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) == path then
			pcall(vim.api.nvim_win_set_cursor, w, cursor)
			return true
		end
	end
	-- 优先开在"面板之外当前焦点所在窗口"，没有就开在第一个别的窗口
	local target
	local cur = vim.api.nvim_get_current_win()
	if cur ~= panel_win and vim.api.nvim_win_is_valid(cur) then
		target = cur
	end
	if not target then
		for _, w in ipairs(vim.api.nvim_list_wins()) do
			if w ~= panel_win then
				target = w
				break
			end
		end
	end
	if not target then
		return false
	end
	local ok = pcall(vim.api.nvim_win_call, target, function()
		vim.cmd("edit " .. vim.fn.fnameescape(path))
		pcall(vim.api.nvim_win_set_cursor, target, cursor)
	end)
	return ok
end

-- ── 输出独立窗口 ────────────────────────────────────────────────────────────
-- 宽屏下栈和输出挤在一个 buffer 里就得来回切 section。这里给输出单独一个
-- 窗口：它只是同一份 model.console 的另一个投影，不持有任何状态。
local console_win = nil
local console_buf = nil

local function console_lines()
	local Tree = require("dap-ui.panel.tree")
	return Tree.lines({ section = "console", console = model.console or {} })
end

local function console_redraw()
	if vim.in_fast_event() then
		util.schedule(console_redraw)
		return
	end
	if not console_win or not vim.api.nvim_win_is_valid(console_win) then
		return
	end
	local lines = console_lines()
	local texts = {}
	for _, l in ipairs(lines) do
		table.insert(texts, l.text)
	end
	vim.bo[console_buf].modifiable = true
	vim.api.nvim_buf_set_lines(console_buf, 0, -1, false, texts)
	vim.bo[console_buf].modifiable = false
	if vim.api.nvim_win_get_cursor(console_win)[1] > #texts then
		pcall(vim.api.nvim_win_set_cursor, console_win, { #texts, 0 })
	end
end

--- 关掉输出窗口（面板本身不受影响）。
function M.close_console_window()
	if console_win and vim.api.nvim_win_is_valid(console_win) then
		pcall(vim.api.nvim_win_close, console_win, true)
	end
	console_win, console_buf = nil, nil
end

--- 给 output 开一个独立窗口（默认底部 10 行）。再调一次就关掉。
---@param opts { position:"bottom"|"right"?, size:integer? }
function M.open_console_window(opts)
	if vim.in_fast_event() then
		util.schedule(function()
			M.open_console_window(opts)
		end)
		return
	end
	if console_win and vim.api.nvim_win_is_valid(console_win) then
		M.close_console_window()
		return
	end
	opts = opts or {}
	local size = opts.size or cfg.console_size or 10
	local position = opts.position or cfg.console_position or "bottom"
	local cmd = position == "right" and ("botright vertical " .. size .. "new") or ("botright " .. size .. "new")
	vim.cmd(cmd)
	console_win = vim.api.nvim_get_current_win()
	console_buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_win_set_buf(console_win, console_buf)
	vim.bo[console_buf].buftype = "nofile"
	vim.bo[console_buf].bufhidden = "wipe"
	vim.bo[console_buf].swapfile = false
	vim.bo[console_buf].filetype = "dapui-console"
	vim.api.nvim_buf_set_name(console_buf, "dap-ui://console")
	vim.keymap.set("n", "q", M.close_console_window, { buffer = console_buf, desc = "Close output window" })
	vim.keymap.set("n", "c", function()
		model:console_clear()
		console_redraw()
	end, { buffer = console_buf, desc = "Clear output" })
	vim.keymap.set("n", "e", M.prompt_repl, { buffer = console_buf, desc = "REPL" })
	console_redraw()
	return console_win
end

function M.toggle_console_window()
	return M.open_console_window()
end

--- 打开路径到"另一个窗口"（面板之外的第一个窗口）。给模块/源码行用。
function M.open_file(path, line)
	return open_file(path, line)
end

local function row_is_variable(row)
	return row ~= nil and row.kind == "var" and row.node ~= nil and row.node.name ~= nil
end

local function handle_row(row)
	if not row then
		return
	end
	local custom = row.section and sections.get(row.section)
	if custom and custom.on_select then
		custom.on_select(row, { core = ui_core(), model = model, panel = M, view = view })
		return
	end
	if row.kind == "thread" then
		model:select_thread(row.node.id)
	elseif row.kind == "frame" then
		model:select_frame(row.node)
		if cfg.jump_to_frame then
			-- 焦点留在面板：跳转只改"另一个窗口"的光标
			local cur = vim.api.nvim_get_current_win()
			jump_to(row)
			pcall(vim.api.nvim_set_current_win, cur)
		end
	elseif row.kind == "scope" or row.kind == "var" then
		if row.expandable then
			model:toggle(row.id, row.ref)
		end
	elseif row.kind == "session" then
		ui_core().apply({ type = "session.focus", session_id = row.node.id })
		model:sync_threads(ui_core().snapshot())
		model:load_threads()
		model:load_frames()
		redraw()
	elseif row.kind == "more" then
		model:load_more(row.ref)
	elseif row.kind == "file" then
		if row.path then
			open_file(row.path, 1)
		end
	elseif row.kind == "module" or row.kind == "source" then
		if not open_file(row.path, 1) then
			vim.notify("dap-ui: cannot open " .. tostring(row.path), vim.log.levels.WARN)
		end
	elseif row.kind == "breakpoint" then
		ui_core().apply({ type = "breakpoint.toggle", id = row.node.id })
	elseif row.kind == "watch" and row.watch then
		ui_core().apply({ type = "watch.toggle", id = row.watch.id })
	end
end

local function keymaps(bufnr)
	local function map(lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = bufnr, silent = true, nowait = true, desc = desc })
	end
	map("<CR>", function()
		handle_row(view:current_row())
	end, "dap-ui: expand/select")
	map("o", function()
		handle_row(view:current_row())
	end, "dap-ui: expand/select")
	map("<Tab>", function()
		M.next_section(1)
	end, "dap-ui: next section")
	map("<S-Tab>", function()
		M.next_section(-1)
	end, "dap-ui: previous section")
	map("s", function()
		if current_section() == "modules" then
			model:toggle_modules_mode()
		end
	end, "dap-ui: modules / loaded sources")
	map("r", function()
		if current_section() == "watch" then
			ui_core().refresh_watches({}, function()
				redraw()
			end)
		else
			model:refresh_values()
		end
	end, "dap-ui: re-evaluate")
	map("q", function()
		M.close()
	end, "dap-ui: close panel")
	map("R", function()
		redraw()
	end, "dap-ui: redraw")
	map("C", function()
		model:collapse_all()
		redraw()
	end, "dap-ui: collapse all variables")
	map("d", function()
		if current_section() == "stack" then
			M.data_breakpoint(view:current_row())
		end
	end, "dap-ui: set data breakpoint on variable")
	map("e", function()
		local section = current_section()
		if section == "breakpoints" then
			M.edit_current()
		elseif section == "watch" then
			M.edit_watch()
		elseif row_is_variable(view:current_row()) then
			M.edit_variable()
		else
			M.prompt_repl()
		end
	end, "dap-ui: edit breakpoint / watch / variable / REPL")
	map("x", function()
		local section = current_section()
		if section == "breakpoints" then
			M.delete_current()
		elseif section == "watch" then
			M.delete_watch()
		end
	end, "dap-ui: delete breakpoint / watch")
	map("a", function()
		if current_section() == "watch" then
			M.add_watch()
		end
	end, "dap-ui: add watch expression")
	-- 面板里不要占 <Space>（它常常是 leader）：用 t 启停
	map("t", function()
		local row = view:current_row()
		if current_section() == "breakpoints" then
			handle_row(row)
		elseif current_section() == "watch" and row and row.watch then
			M.toggle_watch(row.watch)
		end
	end, "dap-ui: enable/disable breakpoint / watch")
	for _, def in ipairs(sections.list()) do
		if type(def.keys) == "table" then
			for lhs, fn in pairs(def.keys) do
				map(lhs, function()
					if current_section() == def.name then
						fn(view:current_row(), { core = ui_core(), model = model, panel = M, view = view })
					end
				end, "dap-ui: " .. def.title)
			end
		end
	end
	map("c", function()
		local section = current_section()
		if section == "console" then
			model:console_clear()
		elseif section == "watch" then
			M.clear_watches()
		end
	end, "dap-ui: clear console / watches")
end

function M.next_section(delta)
	section_idx = ((section_idx - 1 + (delta or 1)) % #SECTIONS) + 1
	model:set_section(current_section())
	redraw()
end

function M.open()
	if not model then
		return
	end
	if is_split() then
		local sm = split_mod()
		if sm.open(ui_core(), model, cfg.split or {}) then
			return sm.winid("left")
		end
		-- 建窗口失败（极端窄屏）：退回单面板，别让用户什么都没有
	end
	view:open()
	view.winbar = build_winbar
	keymaps(view.bufnr)
	model:set_section(current_section())
	redraw()
	return view.winid
end

function M.close()
	if is_split() then
		split_mod().close()
	end
	if view then
		view:close()
	end
end

function M.toggle()
	if M.is_open() then
		M.close()
	else
		M.open()
	end
end

function M.focus()
	if not M.is_open() then
		M.open()
	end
	if is_split() then
		split_mod().focus("left")
		return
	end
	view:focus()
end

function M.is_open()
	if is_split() then
		return split_mod().is_open()
	end
	return view ~= nil and view:is_open()
end

--- 面板的窗口/缓冲区（测试和外部插件需要按 id 操作，而不是按名字猜）。
function M.winid()
	if is_split() then
		return split_mod().winid("left")
	end
	return view and view:is_open() and view.winid or nil
end

function M.bufnr()
	if is_split() then
		return split_mod().bufnr("left")
	end
	return view and view.bufnr or nil
end

function M.redraw()
	redraw()
end

--- 面板的 model（给 hover/测试用，避免重复查询）。
function M.model()
	return model
end

--- 编辑当前断点的条件/命中次数/日志（一个表单，回填现值）。
---@param bp table?
function M.edit_breakpoint(bp)
	bp = bp
		or (function()
			local row = view and view:current_row()
			return row and row.kind == "breakpoint" and row.node or nil
		end)()
	if not bp then
		vim.notify("dap-ui: cursor is not on a breakpoint row", vim.log.levels.INFO)
		return
	end
	local p = bp.payload or {}
	local fields = {
		{ key = "condition", label = "Condition", default = "" },
		{ key = "hit_condition", label = "Hit count (hitCondition)", default = "" },
		{ key = "log_message", label = "Log message (logMessage)", default = "" },
	}
	prompt._open({
		title = "Edit breakpoint " .. tostring(bp.kind) .. " #" .. tostring(bp.id),
		fields = fields,
		values = {
			condition = p.condition or "",
			hit_condition = p.hit_condition or "",
			log_message = p.log_message or "",
		},
		on_submit = function(values)
			local patch, unset = {}, {}
			for _, key in ipairs({ "condition", "hit_condition", "log_message" }) do
				local v = values[key]
				if v and v ~= "" then
					patch[key] = v
				else
					unset[#unset + 1] = key
				end
			end
			local ok, res =
				pcall(ui_core().apply, { type = "breakpoint.patch", id = bp.id, payload = patch, unset = unset })
			if not ok or (type(res) == "table" and res.error) then
				vim.notify(
					"dap-ui: failed to update breakpoint " .. tostring(ok and res.error.message or res),
					vim.log.levels.WARN
				)
			end
		end,
	})
end

function M.edit_current()
	local row = view and view:current_row()
	M.edit_breakpoint(row and row.kind == "breakpoint" and row.node or nil)
end

function M.delete_current()
	local row = view and view:current_row()
	if not row or row.kind ~= "breakpoint" then
		return
	end
	ui_core().apply({ type = "breakpoint.remove", id = row.node.id })
end

--- 加一个监视表达式（复用同一张单字段表单）。
function M.add_watch(expression)
	if expression then
		ui_core().apply({ type = "watch.add", expression = expression })
		return
	end
	prompt._open({
		title = "Add watch expression",
		fields = { { key = "expression", label = "Expression" } },
		values = { expression = prompt.last_history("watch") or "" },
		on_submit = function(values)
			local expr = values.expression
			if not expr or expr == "" then
				return
			end
			prompt.push_history("watch", expr)
			ui_core().apply({ type = "watch.add", expression = expr })
			M.show_watch()
		end,
	})
end

--- 改变量的值（需要 adapter 支持 setVariable）。改完立刻重读同一个容器，
--- 不做本地乐观更新：adapter 可能拒绝（const、类型不符）或做类型转换。
function M.edit_variable(row)
	row = row or (view and view:current_row())
	if not row_is_variable(row) then
		vim.notify("dap-ui: cursor is not on a variable row", vim.log.levels.INFO)
		return
	end
	local parent_ref = row.parent_ref
	if not parent_ref then
		vim.notify("dap-ui: this variable has no writable container", vim.log.levels.INFO)
		return
	end
	prompt._open({
		title = "Set variable " .. tostring(row.node.name),
		fields = { { key = "value", label = "Value" } },
		values = { value = row.node.value },
		on_submit = function(values)
			local _, err = ui_core().apply({
				type = "variable.set",
				variables_reference = parent_ref,
				name = row.node.name,
				value = values.value,
			})
			if err then
				vim.notify("dap-ui: " .. tostring(err.message or err), vim.log.levels.WARN)
				return
			end
			model:ensure_vars(parent_ref)
		end,
	})
end

function M.set_expression(expression, value)
	local _, err = ui_core().apply({ type = "expression.set", expression = expression, value = value })
	return err
end

function M.run_to_cursor(line, path)
	local _, err = ui_core().run_to_cursor(line or vim.api.nvim_win_get_cursor(0)[1], { path = path })
	return err
end

function M.edit_watch(w)
	local row = view and view:current_row()
	w = w or (row and row.watch) or nil
	if not w then
		vim.notify("dap-ui: cursor is not on a watch row", vim.log.levels.INFO)
		return
	end
	prompt._open({
		title = "Edit watch expression",
		fields = { { key = "expression", label = "Expression" } },
		values = { expression = w.expression },
		on_submit = function(values)
			local expr = values.expression
			if not expr or expr == "" or expr == w.expression then
				return
			end
			-- 没有改表达式这个意图：删掉旧的、加一条新的（结果会重新求值）
			ui_core().apply({ type = "watch.remove", id = w.id })
			ui_core().apply({ type = "watch.add", expression = expr })
		end,
	})
end

function M.delete_watch(w)
	local row = view and view:current_row()
	w = w or (row and row.watch) or nil
	if not w then
		return
	end
	ui_core().apply({ type = "watch.remove", id = w.id })
end

function M.toggle_watch(w)
	if w then
		ui_core().apply({ type = "watch.toggle", id = w.id })
	end
end

function M.clear_watches()
	ui_core().apply({ type = "watch.clear" })
end

function M.show_watch()
	for i, name in ipairs(SECTIONS) do
		if name == "watch" then
			section_idx = i
		end
	end
	model:set_section(current_section())
	if not M.is_open() then
		M.open()
	end
	redraw()
end

--- 异常断点：用同一个表单骨架做多选（filter 来自 snapshot.exception_filters）。
function M.exceptions()
	local snap = ui_core().snapshot()
	local filters = snap.exception_filters or {}
	if #filters == 0 then
		vim.notify("dap-ui: this adapter declares no exception breakpoint filters", vim.log.levels.INFO)
		return
	end
	local existing = {}
	for _, bp in ipairs(snap.breakpoints and snap.breakpoints.list or {}) do
		if bp.kind == "exception" then
			local f = bp.payload and bp.payload.filter
			if f then
				existing[f] = bp.id
			end
		end
	end
	local fields, values = Tree.exception_fields(filters, snap.breakpoints and snap.breakpoints.list or {})
	prompt._open({
		title = "Exception breakpoints",
		fields = fields,
		values = values,
		on_submit = function(values)
			local want = {}
			for _, f in ipairs(values.filters or {}) do
				want[f] = true
			end
			for _, f in ipairs(filters) do
				local id = existing[f.filter]
				if want[f.filter] and not id then
					ui_core().apply({ type = "breakpoint.add_at", anchor = { filter = f.filter } })
				elseif not want[f.filter] and id then
					ui_core().apply({ type = "breakpoint.remove", id = id })
				end
			end
		end,
	})
end

--- 切到输出 section。
local function watch_row(row)
	if row and row.kind == "watch" and row.watch then
		ui_core().apply({ type = "watch.toggle", id = row.watch.id })
	end
end

function M.show_console()
	for i, name in ipairs(SECTIONS) do
		if name == "console" then
			M.click(i)
			return
		end
	end
end

--- REPL：把表达式交给 adapter 的 evaluate（context=repl），结果进输出 section。
--- 只在 stopped 时可用（evaluate 需要一个 frame，没有 frame 时 adapter 会报错）。
---@param expr string?
---@return boolean
function M.repl(expr)
	if not model then
		return false
	end
	expr = (expr or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if expr == "" then
		return false
	end
	if model.section ~= "console" then
		M.show_console()
	end
	pcall(function()
		require("dap-ui.prompt").push_history("repl", expr)
	end)
	model:console_append("> " .. expr, "echo")
	local frame = model.selected_frame
	ui_core().query("evaluate", { expression = expr, frame_id = frame, context = "repl" }, function(err, body)
		if err then
			model:console_append("✕ " .. tostring(err.message or err), "error")
		else
			model:console_append(tostring(body and body.result or "<unavailable>"), "console")
		end
	end)
	return true
end

--- 给变量设数据断点：先问 adapter 要 dataId（"这个变量能不能被监视"），再建 data 类型断点。
function M.data_breakpoint(row)
	if not (row and row.kind == "var" and row.node) then
		return false
	end
	local ref = row.parent_ref or row.ref
	local name = row.node.name
	ui_core().query("data_breakpoint_info", {
		variables_reference = ref,
		name = name,
		frame_id = model.selected_frame,
	}, function(err, body)
		if err then
			vim.notify("dap-ui: " .. tostring(err.message or err), vim.log.levels.WARN)
			return
		end
		if not body or not body.dataId then
			vim.notify(
				"dap-ui: adapter says " .. tostring(name) .. " cannot be used as a data breakpoint",
				vim.log.levels.WARN
			)
			return
		end
		local ok, e = pcall(ui_core().apply, {
			type = "breakpoint.add",
			kind = "data",
			payload = { data_id = body.dataId, access_type = "write", label = body.description or name },
		})
		if not ok then
			vim.notify("dap-ui: " .. tostring(e), vim.log.levels.WARN)
			return
		end
		vim.notify("dap-ui: data breakpoint " .. tostring(body.description or name) .. " added", vim.log.levels.INFO)
		redraw()
	end)
	return true
end

--- 把一次查询的结果倒进 console section（错误也进去，不弹窗）。
-- 查询命令 → 能力字段：adapter 没声明就别发（有些 adapter 收到不认识的请求会直接退出）
local QUERY_CAPABILITY = {
	disassemble = "supportsDisassembleRequest",
	read_memory = "supportsReadMemoryRequest",
	write_memory = "supportsWriteMemoryRequest",
	goto_targets = "supportsGotoTargetsRequest",
	step_in_targets = "supportsStepInTargetsRequest",
	exception_info = "supportsExceptionInfoRequest",
	completions = "supportsCompletionsRequest",
}

local function capability_missing(snap, field)
	if not snap or not snap.capabilities_known then
		return false
	end
	return (snap.capabilities or {})[field] ~= true
end

local function dump(name, args, label)
	local field = QUERY_CAPABILITY[name]
	if field and capability_missing(ui_core().snapshot(), field) then
		M.show_console()
		model:console_append(label .. " ✕ adapter does not support " .. name, "error")
		redraw()
		return
	end
	ui_core().query(name, args, function(err, body)
		M.show_console()
		if err then
			model:console_append(label .. " ✕ " .. tostring(err.message or err), "error")
			return
		end
		model:console_append(label, "echo")
		local text = type(body) == "table" and vim.inspect(body) or tostring(body)
		model:console_append(text, "console")
		redraw()
	end)
end

--- 当前线程的异常详情（supportsExceptionInfoRequest）。
function M.exception_info()
	dump(
		"exception_info",
		{ thread_id = model.selected_thread or (model.stopped and model.stopped.thread_id) },
		"Exception details"
	)
end

--- 当前行的跳转目标（supportsGotoTargetsRequest）。
function M.goto_targets(line)
	local cur = vim.api.nvim_win_get_cursor(0)
	local path = vim.api.nvim_buf_get_name(0)
	dump("goto_targets", { source = { path = path }, line = line or cur[1] }, "Goto targets")
end

--- 表达式补全（supportsCompletionsRequest）。
function M.completions(text)
	dump("completions", {
		text = text or "",
		column = #(text or "") + 1,
		frame_id = model.selected_frame,
		line = vim.api.nvim_win_get_cursor(0)[1],
	}, "Completions")
end

--- 反汇编当前帧（supportsDisassembleRequest）。
function M.disassemble()
	local frame = model:selected_frame_node()
	dump("disassemble", {
		memory_reference = frame and (frame.instructionPointerReference or frame.memoryReference)
			or tostring(model.selected_frame),
		instruction_count = 40,
		resolve_symbols = true,
	}, "Disassembly")
end

--- 读内存（supportsReadMemoryRequest）。
function M.read_memory(reference, offset, count)
	dump("read_memory", {
		memory_reference = reference or tostring(model.selected_frame),
		offset = offset or 0,
		count = count or 64,
	}, "Memory")
end

--- 弹出输入行（`:DapCoreUI repl` / 面板里按 e）。
--- REPL 输入：用断点表单同一个 prompt（有历史、有 LSP 补全），失败才退回 input()。
function M.prompt_repl()
	if vim.in_fast_event() then
		util.schedule(M.prompt_repl)
		return
	end
	local prompt = require("dap-ui.prompt")
	local ok = pcall(prompt.open, {
		title = "REPL",
		fields = { { key = "expression", label = "Expression", kind = "text" } },
		values = { expression = prompt.last_history("repl") or "" },
		on_submit = function(values)
			local expr = values.expression
			if expr and expr ~= "" then
				M.repl(expr)
			end
		end,
	})
	if not ok then
		local got, expr = pcall(vim.fn.input, "dap> ", "", "expression")
		if got then
			M.repl(expr)
		end
	end
end

function M.setup(opts, core)
	opts = opts or {}
	core_ref = core
	for k, v in pairs(opts) do
		cfg[k] = v
	end
	model = Model.new(ui_core())
	view = View.new(cfg)

	model:on_change(function()
		console_redraw()
		if is_split() then
			require("dap-ui.panel.split").redraw()
		end
		redraw()
	end)
	return M
end

--- 会话/断点事件 → 面板。由 dap-ui/init.lua 调用。
---@param event string
---@param payload table?
--- 打开面板并切到模块 section。
function M.show_modules(mode)
	M.open()
	if mode then
		model.modules_mode = mode
	end
	section_idx = section_index("modules") or section_idx
	model:set_section(current_section())
	redraw()
end

--- 当前是"Modules"还是"已加载源码"。
function M.module_mode()
	return model and model.modules_mode or "modules"
end

function M.on_event(event, payload)
	if not model then
		return
	end
	if vim.in_fast_event() then
		vim.schedule(function()
			M.on_event(event, payload)
		end)
		return
	end
	if event == "session.launching" then
		if cfg.auto_open and not M.is_open() then
			M.open()
		end
		redraw()
	elseif event == "session.stopped" then
		model:on_stopped(payload)
		model:sync_threads(ui_core().snapshot())
		if cfg.auto_open and not M.is_open() then
			M.open()
		else
			redraw()
		end
		if cfg.focus_on_stop and M.is_open() and not is_split() then
			view:focus()
		end
	elseif event == "session.continued" or event == "session.exited" then
		model:reset({ keep_thread = true })
		redraw()
	elseif event == "session.started" then
		-- 新会话的模块列表和上一个会话无关
		model:reset_modules()
		redraw()
	elseif event == "session.terminated" or event == "session.closed" then
		model:reset()
		model.modules = nil
		M.close()
	elseif event == "session.thread" or event == "session.state" then
		redraw()
	elseif event == "session.output" then
		-- 批量：一次 tick 内多条 output 只重排一次（RTT 输出几千行/秒时这是生死线）
		output_queue[#output_queue + 1] = {
			text = payload and payload.output,
			kind = payload and payload.category == "stderr" and "error" or "console",
		}
		if not output_scheduled then
			output_scheduled = true
			-- 总是 schedule：同一次回调里的多条 output 才会合并成一次刷新
			vim.schedule(flush_output)
		end
	elseif event == "breakpoint.*" then
		if view:is_open() and current_section() == "breakpoints" then
			redraw()
		end
	end
end

M.SECTIONS = SECTIONS
M.TITLES = TITLES

-- 兼容门面：`dap-ui.setup({ layout = "dapview" })` 时，旧代码（或第三方）仍会
-- `require("dap-ui.panel")` 调 open/focus/model；这里把调用转给 dapview，
-- 否则 panel 自己的 view 是 nil，会报 "attempt to index upvalue 'view'"。
M._delegate = nil
for _, name in ipairs({
	"is_open",
	"open",
	"close",
	"toggle",
	"focus",
	"winid",
	"bufnr",
	"model",
	"rows",
	"section",
	"show",
	"show_console",
	"open_console_window",
	"close_console_window",
	"show_watch",
	"show_modules",
	"on_event",
	"refresh",
	"prompt_repl",
	"repl",
	"exceptions",
	"edit_breakpoint",
	"edit_current",
	"delete_current",
	"add_watch",
	"edit_watch",
	"delete_watch",
	"toggle_watch",
	"clear_watches",
	"edit_variable",
	"set_expression",
	"run_to_cursor",
	"data_breakpoint",
	"exception_info",
	"goto_targets",
	"completions",
	"disassemble",
	"read_memory",
	"open_file",
}) do
	local orig = M[name]
	if type(orig) == "function" then
		M[name] = function(...)
			local d = M._delegate
			if d and type(d[name]) == "function" then
				return d[name](...)
			end
			return orig(...)
		end
	end
end

return M
