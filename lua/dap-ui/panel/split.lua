-- dap-ui/panel/split.lua
-- 第二种排布：三块同时可见（左栈 / 右监视+断点 / 底部输出）。
--
-- 和 panel/init.lua 的关系：**同一份 model、同一个 tree 渲染器**，只是窗口数量
-- 不同。所以这里没有第二套"取数据"逻辑 —— 每个视图拿 model:view_state(snap)
-- 再覆盖自己的 section，剩下的全是键位与行动作。
--
-- 为什么不做自由布局：调试时真正要同时看的就是"我在哪 / 现场 / 输出"三块，
-- 布局如果可编排，用户要先学会编排，再学调试。这里只有一种形状，窄屏自动
-- 退回单面板（由 dap-ui 决定，不在这里判断）。

local View = require("dap-ui.panel.view")

local M = {}

--- 每个窗口负责的 section 组（组内用 <Tab> 切）。
M.GROUPS = {
	left = { "stack" },
	right = { "watch", "breakpoints" },
	bottom = { "console" },
}

local TITLES = {
	stack = "Stack",
	watch = "Watches",
	breakpoints = "Breakpoints",
	console = "Console",
}

local function title_of(name)
	local sections = require("dap-ui.panel.sections")
	return sections.title(name) or TITLES[name] or name
end

--- 供 dap-ui.register_section 调用：把 section 挂到某个窗口组里。
function M.add_section(group, name)
	group = group or "right"
	if not M.GROUPS[group] then
		group = "right"
	end
	for _, s in ipairs(M.GROUPS[group]) do
		if s == name then
			return
		end
	end
	table.insert(M.GROUPS[group], name)
end

local state = {
	open = false,
	views = {}, -- name -> View
	sections = {}, -- name -> 当前 section
	core = nil,
	model = nil,
	opts = {},
	listener = nil,
}

local function model()
	return state.model
end

local function opts()
	return state.opts
end

--- 一条 row 的动作（和单面板保持一致，但不依赖它）
local function handle_row(row, self)
	if not row then
		return
	end
	local core = state.core
	local m = model()
	if row.kind == "thread" then
		m:select_thread(row.node.id)
	elseif row.kind == "frame" then
		m:select_frame(row.node)
		if opts().jump_to_frame ~= false and row.path then
			local cur = vim.api.nvim_get_current_win()
			pcall(function()
				require("dap-ui.panel").open_file(row.path, row.node.line)
			end)
			pcall(vim.api.nvim_set_current_win, cur)
		end
	elseif row.kind == "scope" or row.kind == "var" then
		if row.expandable then
			m:toggle(row.id, row.ref)
		end
	elseif row.kind == "session" then
		core.apply({ type = "session.focus", session_id = row.node.id })
		m:sync_threads(core.snapshot())
		m:load_threads()
		m:load_frames()
	elseif row.kind == "more" then
		m:load_more(row.ref)
	elseif row.kind == "file" or row.kind == "module" or row.kind == "source" then
		if row.path then
			pcall(function()
				require("dap-ui.panel").open_file(row.path, 1)
			end)
		end
	elseif row.kind == "breakpoint" then
		core.apply({ type = "breakpoint.toggle", id = row.node.id })
	elseif row.kind == "watch" and row.watch then
		core.apply({ type = "watch.toggle", id = row.watch.id })
	end
end

local function redraw()
	if not state.open then
		return
	end
	if vim.in_fast_event() then
		vim.schedule(redraw)
		return
	end
	local ok, snap = pcall(state.core.snapshot)
	if not ok then
		return
	end
	for name, view in pairs(state.views) do
		view:render(model(), snap, state.sections[name])
	end
end

local function cycle(name, delta)
	local group = M.GROUPS[name]
	if #group <= 1 then
		return
	end
	local cur = state.sections[name]
	local idx = 1
	for i, s in ipairs(group) do
		if s == cur then
			idx = i
			break
		end
	end
	idx = ((idx - 1 + delta) % #group) + 1
	state.sections[name] = group[idx]
	redraw()
end

local function attach_keys(name, view)
	local bufnr = view.bufnr
	local panel = require("dap-ui.panel")
	local function map(lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = bufnr, silent = true, nowait = true, desc = desc })
	end
	local cur = function()
		return view:current_row()
	end
	map("<CR>", function()
		handle_row(cur(), name)
	end, "dap-ui: expand/select")
	map("o", function()
		handle_row(cur(), name)
	end, "dap-ui: expand/select")
	map("<Tab>", function()
		cycle(name, 1)
	end, "dap-ui: next section")
	map("<S-Tab>", function()
		cycle(name, -1)
	end, "dap-ui: previous section")
	map("R", function()
		redraw()
	end, "dap-ui: redraw")
	map("e", function()
		local section = state.sections[name]
		local row = cur()
		if section == "breakpoints" then
			panel.edit_breakpoint(row and row.node)
		elseif section == "watch" then
			panel.edit_watch(row and row.watch)
		elseif section == "stack" then
			panel.edit_variable(row)
		else
			panel.prompt_repl()
		end
	end, "dap-ui: edit")
	map("x", function()
		local section = state.sections[name]
		local row = cur()
		if section == "breakpoints" and row and row.kind == "breakpoint" then
			state.core.apply({ type = "breakpoint.remove", id = row.node.id })
		elseif section == "watch" and row and row.watch then
			panel.delete_watch(row.watch)
		end
	end, "dap-ui: delete")
	map("a", function()
		if state.sections[name] == "watch" then
			panel.add_watch()
		end
	end, "dap-ui: add watch")
	-- 用 t 而不是 <Space>：<Space> 是 leader，面板 buffer 里把它吃掉会让
	-- <leader>dr 之类的键位在焦点落到面板时失效
	map("t", function()
		local row = cur()
		if not row then
			return
		end
		if row.kind == "breakpoint" then
			state.core.apply({ type = "breakpoint.toggle", id = row.node.id })
		elseif row.watch then
			state.core.apply({ type = "watch.toggle", id = row.watch.id })
		end
	end, "dap-ui: enable/disable")
	map("c", function()
		if state.sections[name] == "bottom" then
			model():console_clear()
			redraw()
		end
	end, "dap-ui: clear console")
	map("d", function()
		panel.data_breakpoint(cur())
	end, "dap-ui: data breakpoint")
	map("C", function()
		model():collapse_all()
		redraw()
	end, "dap-ui: collapse all variables")
	map("q", function()
		M.close()
	end, "dap-ui: close panel")
	map("g?", function()
		vim.notify(
			"<CR>/o expand · <Tab> switch section · e edit · x delete · a add watch · t enable/disable\n"
				.. "c clear console · d data breakpoint · C collapse all · R redraw · q close · <C-w> switch window",
			vim.log.levels.INFO
		)
	end, "dap-ui: help")
end

local function winbar(name)
	return function()
		local parts = {}
		for _, s in ipairs(M.GROUPS[name]) do
			if s == state.sections[name] then
				table.insert(parts, "%#DapCoreWinbarActive# " .. title_of(s) .. " %*")
			else
				table.insert(parts, "%#DapCoreWinbar# " .. title_of(s) .. " %*")
			end
		end
		return table.concat(parts)
	end
end

--- 建窗口。opts: { width=右侧宽度, height=底部高度, jump_to_frame }
function M.open(core, m, o)
	o = o or {}
	if state.open then
		return true
	end
	state.core, state.model, state.opts = core, m, o
	local total_w = vim.o.columns
	local right = o.width or math.max(30, math.floor(total_w * 0.3))
	local bottom = o.height or 8

	-- 顺序很重要：先切底部（横跨整宽），再在剩余区域切右侧，最后左侧占锚点窗口。
	local anchor = vim.api.nvim_get_current_win()
	vim.cmd("botright " .. bottom .. "new")
	local bottom_win = vim.api.nvim_get_current_win()

	vim.api.nvim_set_current_win(anchor)
	vim.cmd("botright vertical " .. right .. "new")
	local right_win = vim.api.nvim_get_current_win()

	vim.api.nvim_set_current_win(anchor)
	vim.cmd("topleft vertical " .. math.max(30, math.floor(total_w * 0.3)) .. "new")
	local left_win = vim.api.nvim_get_current_win()

	local wins = { left = left_win, right = right_win, bottom = bottom_win }
	for _, name in ipairs({ "left", "right", "bottom" }) do
		local winid = wins[name]
		local view = View.new({ width = right })
		view:attach(winid)
		view.winbar = winbar(name)
		vim.wo[winid].winfixwidth = (name ~= "bottom")
		vim.wo[winid].winfixheight = (name == "bottom")
		-- 只在左侧窗口里显示 winbar：三块都带标题会挤掉内容行
		if name == "left" then
			vim.wo[winid].winbar = view.winbar()
		else
			vim.wo[winid].winbar = ""
		end
		state.views[name] = view
		state.sections[name] = M.GROUPS[name][1]
		attach_keys(name, view)
	end

	state.open = true
	-- 自动打开面板不能把焦点从源码窗口抢走（否则 <leader> 键全被面板局部映射吃掉）
	if vim.api.nvim_win_is_valid(anchor) then
		vim.api.nvim_set_current_win(anchor)
	end
	if state.listener == nil and m.on_change then
		-- model 的变更只驱动重绘；数据仍在 model 里
		m:on_change(redraw)
	end
	redraw()
	return true
end

function M.close()
	if not state.open then
		return
	end
	for _, view in pairs(state.views) do
		if view.winid and vim.api.nvim_win_is_valid(view.winid) then
			pcall(vim.api.nvim_win_close, view.winid, true)
		end
	end
	state.views = {}
	state.open = false
end

function M.is_open()
	return state.open
		and state.views.left ~= nil
		and state.views.left.winid ~= nil
		and vim.api.nvim_win_is_valid(state.views.left.winid)
end

function M.focus(name)
	local view = state.views[name or "left"]
	if view and view.winid and vim.api.nvim_win_is_valid(view.winid) then
		vim.api.nvim_set_current_win(view.winid)
	end
end

function M.winid(name)
	local view = state.views[name or "left"]
	if view and view.winid and vim.api.nvim_win_is_valid(view.winid) then
		return view.winid
	end
	return nil
end

function M.bufnr(name)
	local view = state.views[name or "left"]
	return view and view.bufnr or nil
end

function M.section(name)
	return state.sections[name]
end

function M.set_section(name, section)
	for _, s in ipairs(M.GROUPS[name] or {}) do
		if s == section then
			state.sections[name] = section
			redraw()
			return true
		end
	end
	return false
end

M.redraw = redraw

return M
