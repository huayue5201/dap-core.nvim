-- dap-ui/prompt.lua
-- 多字段表单浮窗：一次填完若干字段，而不是串行弹 N 次 input()。
--
-- 复刻 nvim-dap-extensions 的 popup 交互：每个字段一个带边框的小输入框，
-- 聚焦的输入框边框高亮（PopupBorderActive 风格），Tab/S-Tab 切换字段，
-- 输入时 <Up>/<Down> 翻字段历史，普通模式 <CR> 提交、<Esc>/q 取消，
-- 输入时挂 LSP omnifunc 补全，多行字段自动增高（最多 6 行）。
--
-- 纯函数（layout / build_lines / collect）不碰 vim，可在 luajit 里单测。

local util = require("dap-ui.util")

local M = {}

M.HISTORY_MAX = 50
local HISTORY_MAX = M.HISTORY_MAX

--- 每个字段 key 的历史值（UI 自身状态，可丢）。
M.history = {}

function M.push_history(key, value)
	if not key or value == nil or value == "" then
		return
	end
	local h = M.history[key] or {}
	for i, v in ipairs(h) do
		if v == value then
			table.remove(h, i)
			break
		end
	end
	table.insert(h, 1, value)
	while #h > HISTORY_MAX do
		table.remove(h)
	end
	M.history[key] = h
end

function M.last_history(key)
	local h = M.history[key]
	return h and h[1] or nil
end

--- 纯函数：字段 → 行布局。
---@param fields table[] { key, label, kind: "text"|"bool"|"multi"|"option"|"list", default, options }
--- "option"/"list" 都按单行文本处理（值就是那一行；列表用逗号分隔），
--- 这样 launch 表单可以直接用 adapter schema 的字段种类，不用为它们各写一套行类型。
---@return table[] rows { line, label, kind, field, value }
--- 单行文本类（含 option/list）
function M.is_text_kind(kind)
	return kind == "text" or kind == "option" or kind == "list" or kind == nil
end

function M.layout(fields)
	local rows = {}
	local line = 1
	for i, f in ipairs(fields) do
		f.kind = f.kind or "text"
		if f.kind == "multi" then
			for _, opt in ipairs(f.options or {}) do
				rows[#rows + 1] = {
					line = line,
					label = opt.label or tostring(opt.value),
					kind = "option",
					field = i,
					value = opt.value,
				}
				line = line + 1
			end
		else
			rows[#rows + 1] = {
				line = line,
				label = (f.label or f.key) .. (M.is_text_kind(f.kind) and ": " or " "),
				kind = f.kind,
				field = i,
			}
			line = line + 1
		end
	end
	return rows
end

--- 纯函数：初始行内容。
---@param fields table[]
---@param values table? 已存在的值（编辑场景：回填）
---@return string[]
function M.build_lines(fields, values)
	values = values or {}
	local lines = {}
	for _, f in ipairs(fields) do
		local v = values[f.key]
		if v == nil then
			v = f.default
		end
		if f.kind == "multi" then
			local chosen = {}
			for _, item in ipairs(type(v) == "table" and v or {}) do
				chosen[tostring(item)] = true
			end
			for _, opt in ipairs(f.options or {}) do
				table.insert(lines, chosen[tostring(opt.value)] and "✔ " or "✗ ")
			end
		elseif f.kind == "bool" then
			table.insert(lines, v and "on" or "off")
		else
			table.insert(lines, tostring(v or ""))
		end
	end
	if #lines == 0 then
		lines = { "" }
	end
	return lines
end

--- 纯函数：buffer 行 → 值。
---@param fields table[]
---@param lines string[]
---@return table
function M.collect(fields, lines)
	local out = {}
	local idx = 1
	for _, f in ipairs(fields) do
		if f.kind == "multi" then
			local chosen = {}
			for _, opt in ipairs(f.options or {}) do
				local l = lines[idx] or ""
				if l:sub(1, #"✔ ") == "✔ " then
					table.insert(chosen, opt.value)
				end
				idx = idx + 1
			end
			out[f.key] = chosen
		elseif f.kind == "bool" then
			local l = (lines[idx] or ""):gsub("%s+$", "")
			out[f.key] = l == "on" or l == "true" or l == "✔"
			idx = idx + 1
		else
			out[f.key] = lines[idx] or ""
			idx = idx + 1
		end
	end
	return out
end

local state -- { parent, parent_buf, windows = { {win,buf,field,index} }, fields, rows, current, ... }

M.MAX_HEIGHT = 6

--- 聚焦/非聚焦边框的高亮组（与旧插件同色）。
local function define_hl()
	vim.api.nvim_set_hl(0, "DapCorePromptBorderActive", { fg = "#5FAFFF", default = true })
	vim.api.nvim_set_hl(0, "DapCorePromptBorderInactive", { fg = "#666666", default = true })
	vim.api.nvim_set_hl(0, "DapCorePromptLabel", { link = "Comment", default = true })
end

local function border_for(hl)
	return {
		{ "╭", hl },
		{ "─", hl },
		{ "╮", hl },
		{ "│", hl },
		{ "╯", hl },
		{ "─", hl },
		{ "╰", hl },
		{ "│", hl },
	}
end

local function win_valid(win)
	return win and vim.api.nvim_win_is_valid(win)
end

local function buf_valid(buf)
	return buf and vim.api.nvim_buf_is_valid(buf)
end

local function close()
	local s = state
	if not s then
		return
	end
	state = nil
	for _, w in ipairs(s.windows or {}) do
		if win_valid(w.win) then
			pcall(vim.api.nvim_win_close, w.win, true)
		end
		if buf_valid(w.buf) then
			pcall(vim.api.nvim_buf_delete, w.buf, { force = true })
		end
	end
	if win_valid(s.parent) then
		pcall(vim.api.nvim_win_close, s.parent, true)
	end
	if buf_valid(s.parent_buf) then
		pcall(vim.api.nvim_buf_delete, s.parent_buf, { force = true })
	end
	if s.prev_mode == "i" and not s.cancelled then
		pcall(vim.cmd, "startinsert")
	end
end

function M.is_open()
	return state ~= nil
end

--- 测试/调试用：当前表单的 state。
function M.state()
	return state
end

local function current_window()
	if not state then
		return nil
	end
	local cur = vim.api.nvim_get_current_win()
	for _, w in ipairs(state.windows) do
		if w.win == cur then
			return w
		end
	end
	return state.windows[state.current]
end

local function resize_window(w)
	if not state or not win_valid(w.win) then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(w.buf, 0, -1, false)
	local height = math.max(1, math.min(#lines, M.MAX_HEIGHT))
	pcall(vim.api.nvim_win_set_height, w.win, height)
end

local function relayout()
	if not state or not win_valid(state.parent) then
		return
	end
	local y = 1
	for _, w in ipairs(state.windows) do
		if win_valid(w.win) then
			local h = vim.api.nvim_win_get_height(w.win)
			pcall(vim.api.nvim_win_set_config, w.win, {
				relative = "win",
				win = state.parent,
				row = y,
				col = 2,
			})
			y = y + h + 2
		end
	end
	pcall(vim.api.nvim_win_set_config, state.parent, {
		relative = "cursor",
		row = 1,
		col = 1,
		width = state.width + 6,
		height = math.max(3, y + 1),
	})
end

local function update_borders()
	if not state then
		return
	end
	for i, w in ipairs(state.windows) do
		if win_valid(w.win) then
			local hl = (i == state.current) and "DapCorePromptBorderActive" or "DapCorePromptBorderInactive"
			pcall(vim.api.nvim_win_set_config, w.win, { border = border_for(hl) })
		end
	end
end

local function set_cursor_end(w)
	local lines = vim.api.nvim_buf_get_lines(w.buf, 0, -1, false)
	local lnum = math.max(1, #lines)
	local line = lines[lnum] or ""
	pcall(vim.api.nvim_win_set_cursor, w.win, { lnum, #line })
end

local function focus(index, opts)
	if not state then
		return
	end
	if type(index) == "string" then
		for i, w in ipairs(state.windows) do
			if w.field.key == index then
				index = i
				break
			end
		end
	end
	if type(index) ~= "number" or index < 1 or index > #state.windows then
		return
	end
	local w = state.windows[index]
	if not win_valid(w.win) then
		return
	end
	state.current = index
	state.win = w.win
	state.buf = w.buf
	pcall(vim.api.nvim_set_current_win, w.win)
	update_borders()
	set_cursor_end(w)
	local kind = w.field.kind
	if M.is_text_kind(kind) then
		if not (opts and opts.no_insert) then
			pcall(vim.cmd, "startinsert!")
		end
	else
		pcall(vim.cmd, "stopinsert")
	end
end

--- 表单当前字段的值（方便测试/外部脚本）。
function M.field_value(key)
	if not state then
		return nil
	end
	for _, w in ipairs(state.windows) do
		if w.field.key == key then
			local lines = vim.api.nvim_buf_get_lines(w.buf, 0, -1, false)
			return M.collect({ w.field }, lines)[w.field.key]
		end
	end
	return nil
end

--- 设置某个字段的值（多行/表格字段用 build_lines 生成行）。
function M.set_field(key, value)
	if not state then
		return false
	end
	for _, w in ipairs(state.windows) do
		if w.field.key == key then
			local lines = M.build_lines({ w.field }, { [key] = value })
			local prev = state.programmatic
			state.programmatic = true
			pcall(vim.api.nvim_buf_set_lines, w.buf, 0, -1, false, lines)
			state.programmatic = prev
			resize_window(w)
			relayout()
			if state.history_index then
				state.history_index[key] = 0
			end
			return true
		end
	end
	return false
end

local function get_flat_lines()
	local flat = {}
	for _, w in ipairs(state.windows) do
		for _, l in ipairs(vim.api.nvim_buf_get_lines(w.buf, 0, -1, false)) do
			flat[#flat + 1] = l
		end
	end
	return flat
end

function M.cancel()
	local s = state
	if s then
		s.cancelled = true
	end
	close()
	if s and s.on_cancel then
		s.on_cancel()
	end
end

function M.submit()
	if not state then
		return
	end
	local s = state
	local values = M.collect(s.fields, get_flat_lines())
	for _, f in ipairs(s.fields) do
		if M.is_text_kind(f.kind) then
			M.push_history(f.key, values[f.key])
		end
	end
	close()
	if s.on_submit then
		s.on_submit(values)
	end
end

--- 开关光标所在行的勾选框（bool / multi）。
function M.toggle_current()
	if not state then
		return
	end
	local w = current_window()
	if not w then
		return
	end
	local row = vim.api.nvim_win_get_cursor(w.win)[1]
	local line = vim.api.nvim_buf_get_lines(w.buf, row - 1, row, false)[1] or ""
	local kind = w.field.kind
	if kind == "bool" then
		vim.api.nvim_buf_set_lines(w.buf, row - 1, row, false, { line == "on" and "off" or "on" })
	elseif kind == "multi" then
		vim.api.nvim_buf_set_lines(w.buf, row - 1, row, false, {
			line:sub(1, #"✔ ") == "✔ " and "✗ " or "✔ ",
		})
	end
end

local function set_window_lines(w, text)
	local prev = state and state.programmatic
	if state then
		state.programmatic = true
	end
	local lines = vim.split(text or "", "\n", { plain = true })
	if #lines == 0 then
		lines = { "" }
	end
	pcall(vim.api.nvim_buf_set_lines, w.buf, 0, -1, false, lines)
	if state then
		state.programmatic = prev
	end
	resize_window(w)
	relayout()
	set_cursor_end(w)
end

local function navigate_history(direction)
	if not state then
		return
	end
	local w = current_window()
	if not w then
		return
	end
	local key = w.field.key
	local history = M.history[key]
	if not history or #history == 0 then
		return
	end
	local idx = state.history_index[key] or 0
	if idx == 0 then
		state.temp[key] = table.concat(vim.api.nvim_buf_get_lines(w.buf, 0, -1, false), "\n")
	end
	local new_index = idx + direction
	if new_index < 0 then
		new_index = 0
	elseif new_index > #history then
		new_index = #history
	end
	if new_index == 0 then
		set_window_lines(w, state.temp[key] or "")
	else
		set_window_lines(w, history[new_index])
	end
	state.history_index[key] = new_index
end

--- 打开表单。
---@param opts { title:string?, fields:table[], values:table?, on_submit:function, on_cancel:function?, width:integer? }
function M.open(opts)
	util.schedule(function()
		M._open(opts)
	end)
end

function M._open(opts)
	if vim.in_fast_event() then
		util.schedule(function()
			M._open(opts)
		end)
		return
	end
	close()
	define_hl()
	opts = opts or {}
	local fields = opts.fields or {}
	local values = opts.values or {}
	local rows = M.layout(fields)
	local prev_mode = vim.fn.mode()

	-- 宽度：至少放得下标签和初始内容
	local width = opts.width or 0
	for _, f in ipairs(fields) do
		local title = tostring(f.label or f.key):gsub("[:%s]+$", "")
		width = math.max(width, vim.fn.strdisplaywidth(title) + 6)
		for _, l in ipairs(M.build_lines({ f }, values)) do
			width = math.max(width, vim.fn.strdisplaywidth(l) + 4)
		end
	end
	width = math.max(24, math.min(width, math.max(vim.o.columns - 12, 20)))

	local parent_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[parent_buf].buftype = "nofile"
	vim.bo[parent_buf].bufhidden = "wipe"
	vim.bo[parent_buf].swapfile = false
	local parent = vim.api.nvim_open_win(parent_buf, false, {
		relative = "cursor",
		row = 1,
		col = 1,
		width = width + 6,
		height = 12,
		style = "minimal",
		border = "rounded",
		title = " " .. (opts.title or "dap") .. " ",
		title_pos = "center",
	})
	pcall(vim.api.nvim_win_set_config, parent, { focusable = false })

	state = {
		parent = parent,
		parent_buf = parent_buf,
		windows = {},
		fields = fields,
		rows = rows,
		width = width,
		current = 1,
		on_submit = opts.on_submit,
		on_cancel = opts.on_cancel,
		prev_mode = prev_mode,
		history_index = {},
		temp = {},
		programmatic = false,
		cancelled = false,
	}

	local ft = vim.bo.filetype
	for i, f in ipairs(fields) do
		local lines = M.build_lines({ f }, values)
		local buf = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].buftype = "nofile"
		vim.bo[buf].bufhidden = "wipe"
		vim.bo[buf].swapfile = false
		vim.bo[buf].modifiable = true
		-- 条件表达式能吃到 LSP 补全（借用旧 popup 的做法）
		vim.bo[buf].omnifunc = "v:lua.vim.lsp.omnifunc"
		if ft and ft ~= "" then
			pcall(function()
				vim.bo[buf].filetype = ft
			end)
		end

		local title = tostring(f.label or f.key):gsub("[:%s]+$", "")
		local height = math.max(1, math.min(#lines, M.MAX_HEIGHT))
		local win = vim.api.nvim_open_win(buf, false, {
			relative = "win",
			win = parent,
			row = 1,
			col = 2,
			width = width,
			height = height,
			style = "minimal",
			border = border_for(i == 1 and "DapCorePromptBorderActive" or "DapCorePromptBorderInactive"),
			title = " " .. title .. " ",
			title_pos = "center",
		})
		local w = { win = win, buf = buf, field = f, index = i }
		state.windows[i] = w
		state.history_index[f.key] = 0
		state.temp[f.key] = table.concat(lines, "\n")

		local function map(mode, lhs, fn, desc)
			vim.keymap.set(mode, lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
		end

		map({ "n", "i" }, "<Tab>", function()
			local next_i = (state and state.current or i) % #fields + 1
			focus(next_i)
		end, "dap-ui: 下一个字段")
		map({ "n", "i" }, "<S-Tab>", function()
			local prev_i = ((state and state.current or i) - 2) % #fields + 1
			focus(prev_i)
		end, "dap-ui: 上一个字段")

		-- 插入模式上下键翻历史（旧 popup 的行为）
		map("i", "<Up>", function()
			navigate_history(1)
		end, "dap-ui: 上一条历史")
		map("i", "<Down>", function()
			navigate_history(-1)
		end, "dap-ui: 下一条历史")

		map({ "n", "i" }, "<C-s>", function()
			vim.cmd("stopinsert")
			M.submit()
		end, "dap-ui: 提交")
		map("n", "<CR>", M.submit, "dap-ui: 提交")
		map("n", "<Esc>", M.cancel, "dap-ui: 取消")
		map("n", "q", M.cancel, "dap-ui: 取消")
		map("n", "<Space>", M.toggle_current, "dap-ui: 切换勾选")

		vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
			buffer = buf,
			callback = function()
				if not state or state.cancelled then
					return
				end
				if state.programmatic then
					return
				end
				resize_window(w)
				relayout()
				state.history_index[f.key] = 0
			end,
		})
	end

	focus(1)
	relayout()
end

M.close = close
M.focus = focus

return M
