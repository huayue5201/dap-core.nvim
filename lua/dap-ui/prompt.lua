-- dap-ui/prompt.lua
-- 多字段表单浮窗：一次填完若干字段，而不是串行弹 N 次 input()。
--
-- 学 nvim-dap-extensions 的 popup 的交互契约（多字段 / 默认值回填 / 字段历史 /
-- 输入时挂 LSP 补全），但不搬它那套"多输入框 + 焦点状态机"：
-- 这里一个 float、一个 buffer，字段就是 buffer 的行，标题用 inline virt_text 画。
-- 好处是值就是行内容，提交时不用解析"label: value"这种格式。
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

local state -- { win, buf, fields, rows, on_submit, on_cancel }

local function close()
	if not state then
		return
	end
	local s = state
	state = nil
	if s.win and vim.api.nvim_win_is_valid(s.win) then
		pcall(vim.api.nvim_win_close, s.win, true)
	end
	if s.buf and vim.api.nvim_buf_is_valid(s.buf) then
		pcall(vim.api.nvim_buf_delete, s.buf, { force = true })
	end
end

function M.is_open()
	return state ~= nil
end

--- 测试/调试用：当前表单的 state（buf/win/fields/rows）。
function M.state()
	return state
end

function M.cancel()
	local s = state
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
	local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
	local values = M.collect(s.fields, lines)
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

--- 开关光标所在行的勾选框（bool / option）。
function M.toggle_current()
	if not state then
		return
	end
	local row = vim.api.nvim_win_get_cursor(state.win)[1]
	local buf_line = vim.api.nvim_buf_get_lines(state.buf, row - 1, row, false)[1] or ""
	local f = nil
	for _, r in ipairs(state.rows) do
		if r.line == row then
			f = { row = r, field = state.fields[r.field] }
			break
		end
	end
	if not f then
		return
	end
	if f.field.kind == "bool" then
		vim.api.nvim_buf_set_lines(state.buf, row - 1, row, false, { buf_line == "on" and "off" or "on" })
	elseif f.field.kind == "multi" then
		vim.api.nvim_buf_set_lines(state.buf, row - 1, row, false, {
			buf_line:sub(1, #"✔ ") == "✔ " and "✗ " or "✔ ",
		})
	end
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
	local fields = opts.fields or {}
	local rows = M.layout(fields)
	local lines = M.build_lines(fields, opts.values)

	local buf = vim.api.nvim_create_buf(false, true)
	local width = opts.width or 56
	for _, l in ipairs(lines) do
		width = math.max(width, vim.fn.strdisplaywidth(l) + 12)
	end
	width = math.min(width, math.max(vim.o.columns - 8, 20))
	local height = math.max(1, math.min(#lines, math.max(vim.o.lines - 8, 3)))

	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
		col = math.max(0, math.floor((vim.o.columns - width) / 2)),
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " " .. (opts.title or "dap") .. " ",
		title_pos = "center",
	})

	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	-- 条件表达式能吃到 LSP 补全（借用 dap-extensions popup 的做法）
	vim.bo[buf].omnifunc = "v:lua.vim.lsp.omnifunc"
	local ok, ft = pcall(function()
		return vim.bo.filetype
	end)
	if ok and ft and ft ~= "" then
		pcall(function()
			vim.bo[buf].filetype = ft
		end)
	end

	-- 标签用 inline virt_text：buffer 里只有值，提交时不需要解析 "label: value"
	for _, r in ipairs(rows) do
		local hl = r.kind == "option" and "DapCoreMuted" or "DapCorePromptLabel"
		pcall(vim.api.nvim_buf_set_extmark, buf, vim.api.nvim_create_namespace("dap-ui-prompt"), r.line - 1, 0, {
			virt_text = { { r.label, hl } },
			virt_text_pos = "inline",
		})
	end
	vim.api.nvim_set_hl(0, "DapCorePromptLabel", { link = "Comment", default = true })

	state =
		{ win = win, buf = buf, fields = fields, rows = rows, on_submit = opts.on_submit, on_cancel = opts.on_cancel }

	local function map(mode, lhs, fn, desc)
		vim.keymap.set(mode, lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
	end
	map({ "n", "i" }, "<C-s>", function()
		vim.cmd("stopinsert")
		M.submit()
	end, "dap-ui: 提交")
	map({ "n", "i" }, "<Esc>", function()
		vim.cmd("stopinsert")
		M.cancel()
	end, "dap-ui: 取消")
	map("n", "q", M.cancel, "dap-ui: 取消")
	map("n", "<Space>", M.toggle_current, "dap-ui: 切换勾选")
	map("n", "j", "gj", "dap-ui: 下一行")
	map("n", "k", "gk", "dap-ui: 上一行")

	-- 光标放到第一个可编辑字段末尾
	local first = 1
	for _, r in ipairs(rows) do
		if r.kind == "text" then
			first = r.line
			break
		end
	end
	pcall(vim.api.nvim_win_set_cursor, win, { first, #(lines[first] or "") })
	vim.cmd("startinsert!")
end

M.close = close

return M
