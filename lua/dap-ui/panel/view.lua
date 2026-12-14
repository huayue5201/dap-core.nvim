-- dap-ui/panel/view.lua
-- 面板窗口：一个 scratch buffer + 一个 split，winbar 里放 section 标签。
--
-- 和 nvim-dap 那些"每个 view 一个浮窗"的实现不同：这里只有一个窗口，
-- section 只是 buffer 里的一段内容 + winbar 上的一个标签。
-- 理由：调试时用户看的是同一份上下文（我在哪、我身边是什么），
-- 换窗口只是让视线来回跳。

-- 懒建：这个模块在纯 Lua 测试里也会被 require（只为了拿 View.new 的形状）
local NS
local function ns()
	if not NS then
		NS = vim.api.nvim_create_namespace("dap-ui-panel")
	end
	return NS
end

local M = {}

local View = {}
View.__index = View

local HL = {
	DapCoreThread = { bold = true },
	DapCoreSelected = { link = "Visual" },
	DapCoreFrame = {},
	DapCoreScope = { fg = "#61afef" },
	DapCoreVariableNamed = { fg = "#98c379" },
	DapCoreError = { link = "ErrorMsg" },
	DapCoreMuted = { link = "Comment" },
	DapCoreBreakpointRow = {},
	DapCoreWinbar = { bold = true, bg = "#2c323c" },
	DapCoreWinbarActive = { bold = true, bg = "#3e4452", fg = "#61afef" },
	DapCoreSectionTitle = { fg = "#abb2bf", bold = true },
	DapCoreConsole = {},
	DapCoreEcho = { link = "Comment" },
}

local function define_hl()
	for name, spec in pairs(HL) do
		vim.api.nvim_set_hl(0, name, spec)
	end
end

function M.new(opts)
	opts = opts or {}
	return setmetatable({
		opts = opts,
		bufnr = nil,
		winid = nil,
		width = opts.width or 60,
		cursor_row_id = nil,
		winbar = nil, -- fun(sections, current) -> string，由 panel 注入
	}, View)
end

function View:is_open()
	return self.winid ~= nil and vim.api.nvim_win_is_valid(self.winid) and self.bufnr ~= nil
end

function View:_new_buf()
	define_hl()
	local bufnr = vim.api.nvim_create_buf(false, true)
	vim.bo[bufnr].buftype = "nofile"
	vim.bo[bufnr].bufhidden = "wipe"
	vim.bo[bufnr].swapfile = false
	vim.bo[bufnr].filetype = "dap-ui-panel"
	vim.bo[bufnr].modifiable = false
	return bufnr
end

function View:open()
	if self:is_open() then
		return self.winid, self.bufnr
	end
	if not self.bufnr or not vim.api.nvim_buf_is_valid(self.bufnr) then
		self.bufnr = self:_new_buf()
	end
	local anchor = vim.api.nvim_get_current_win()
	vim.cmd("botright vertical " .. self.width .. "new")
	local winid = vim.api.nvim_get_current_win()
	-- 打开面板不应改变当前焦点窗口（调用方要聚焦会显式调 View:focus）
	if vim.api.nvim_win_is_valid(anchor) and anchor ~= winid then
		vim.api.nvim_set_current_win(anchor)
	end
	vim.api.nvim_win_set_buf(winid, self.bufnr)
	vim.wo[winid].number = false
	vim.wo[winid].relativenumber = false
	vim.wo[winid].signcolumn = "no"
	vim.wo[winid].foldcolumn = "0"
	vim.wo[winid].wrap = false
	vim.wo[winid].cursorline = true
	vim.wo[winid].winfixwidth = true
	self.winid = winid
	return winid, self.bufnr
end

--- 把视图绑到一个已存在的窗口（split 布局用：窗口由布局代码切，视图只负责往里画）。
---@param winid integer
function View:attach(winid)
	if not self.bufnr or not vim.api.nvim_buf_is_valid(self.bufnr) then
		self.bufnr = self:_new_buf()
	end
	vim.api.nvim_win_set_buf(winid, self.bufnr)
	vim.wo[winid].number = false
	vim.wo[winid].relativenumber = false
	vim.wo[winid].signcolumn = "no"
	vim.wo[winid].foldcolumn = "0"
	vim.wo[winid].wrap = false
	vim.wo[winid].cursorline = true
	self.winid = winid
	return winid, self.bufnr
end

function View:close()
	if self.winid and vim.api.nvim_win_is_valid(self.winid) then
		vim.api.nvim_win_close(self.winid, true)
	end
	self.winid = nil
end

function View:focus()
	if not self:is_open() then
		self:open()
	end
	vim.api.nvim_set_current_win(self.winid)
end

function View:toggle()
	if self:is_open() then
		self:close()
	else
		self:open()
	end
end

--- 渲染：lines 由 tree.lines 生成，rows 用来做光标/键位映射。
---@param model table
---@param snap table
function View:render(model, snap, section)
	if not self:is_open() then
		return
	end
	local Tree = require("dap-ui.panel.tree")
	local state = model:view_state(snap)
	-- split 布局下每个视图只看自己那一组 section；不传就沿用 model 的当前 section
	if section then
		state.section = section
	end
	local lines = Tree.lines(state)
	local rows, text = {}, {}
	for i, l in ipairs(lines) do
		rows[i] = l.row
		text[i] = l.text
	end
	if #text == 0 then
		text = { "" }
	end

	-- 记住"当前是哪一行数据"，而不是第几行：树变长变短后光标还跟着走
	local prev_lnum = vim.api.nvim_win_get_cursor(self.winid)[1]
	local prev_row = self.rows and self.rows[prev_lnum]
	local anchor = self.cursor_row_id or (prev_row and prev_row.id)

	local bufnr = self.bufnr
	vim.bo[bufnr].modifiable = true
	vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, text)
	vim.api.nvim_buf_clear_namespace(bufnr, ns(), 0, -1)
	for i, l in ipairs(lines) do
		if l.hl then
			vim.api.nvim_buf_set_extmark(bufnr, ns(), i - 1, 0, {
				end_col = #l.text,
				hl_group = l.hl,
				priority = 20,
			})
		end
	end
	vim.bo[bufnr].modifiable = false

	local target = 1
	if anchor then
		for i, r in ipairs(rows) do
			if r.id == anchor then
				target = i
				break
			end
		end
	end
	if self.winid and vim.api.nvim_win_is_valid(self.winid) then
		pcall(vim.api.nvim_win_set_cursor, self.winid, { target, 0 })
		if self.winbar then
			pcall(function()
				vim.wo[self.winid].winbar = self.winbar()
			end)
		end
	end
	self.rows = rows
	self.cursor_row_id = rows[target] and rows[target].id or nil
end

--- 当前光标所在的 row（键位分发用）。
function View:current_row()
	if not self:is_open() then
		return nil
	end
	local lnum = vim.api.nvim_win_get_cursor(self.winid)[1]
	return self.rows and self.rows[lnum] or nil
end

return M
